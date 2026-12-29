import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cc_convert.dart';
import 'cc_envelope.dart';
import 'cc_errors.dart';
import 'cc_free_catalog.dart';
import 'cc_models.dart';
import 'cc_translators.dart';
import 'cc_upstream.dart';
import 'key_pool.dart';
import 'log_store.dart';

/// 极简并发闸门:Dart 单隔离无信号量原语,用计数器 + FIFO 等待队列实现。
/// 限制同时向上游发起的请求数,超限时排队等待;等待超过 overloadWaitSeconds
/// 仍未准入的请求会被明确拒绝(429),避免连接/FD 无限增长拖垮整个服务。
class RequestGate {
  RequestGate(this.limit);

  int limit;
  int _active = 0;
  final List<Completer<bool>> _waiting = [];

  int get active => _active;
  int get waiting => _waiting.length;

  Future<bool> acquire({Duration wait = const Duration(seconds: 20)}) {
    if (_active < limit) {
      _active++;
      return Future.value(true);
    }
    final c = Completer<bool>();
    _waiting.add(c);
    Timer(wait, () {
      if (!c.isCompleted) {
        _waiting.remove(c);
        c.complete(false);
      }
    });
    return c.future;
  }

  void release() {
    if (_active > 0) _active--;
    while (_active < limit && _waiting.isNotEmpty) {
      final c = _waiting.removeAt(0);
      if (!c.isCompleted) {
        _active++;
        c.complete(true);
        return;
      }
    }
  }
}

/// 串行化同一个 SSE 响应的 write + flush。
///
/// dart:io 的 HttpResponse.flush() 内部用 _isBound 防重入:并发调用会同步抛
/// StateError("StreamSink is bound to a stream")。保活定时器和事件写出都往
/// 同一个响应上写,不串行化就会互相打断——writeOut 把这类错误当成客户端断开
/// (clientGone),提前掐断流,IDE 侧表现为「断流」。
class SerializedSseWriter {
  SerializedSseWriter(this._res);

  final HttpResponse _res;
  Future<void> _chain = Future<void>.value();

  /// 已确认连接不可用(写失败 / 心跳超时)。
  bool clientGone = false;
  String? writeError;

  /// 单次 write + flush 的最长时间。客户端静默断开(进程被杀 / 窗口关闭)时,
  /// 底层 flush 可能永远不完成;没有超时兜底的话,保活与自动审计心跳会一直
  /// 挂在半死连接上,白占上游并发。
  static const Duration flushTimeout = Duration(seconds: 5);

  /// 写入一段 SSE 文本;返回 false 表示连接已不可用。
  Future<bool> write(String text) {
    final task = _chain.then((_) async {
      if (clientGone) return false;
      try {
        _res.write(text);
        await _res.flush().timeout(flushTimeout);
        return true;
      } catch (e) {
        clientGone = true;
        writeError ??= '$e';
        return false;
      }
    });
    _chain = task.then<void>((_) {});
    return task;
  }
}

/// 客户端已断开(心跳写失败):中止当前上游读取,尽快释放并发。
class _ClientGoneAbort implements Exception {
  const _ClientGoneAbort();
}

/// 流内上游错误是否值得「自动续跑重试」:网关/服务端临时故障
/// (500/502/503/504,含流内 `<NNN>` 状态与映射后的 status)。
/// 429 限流不在此列——流内 429 由「免费模型换模型 / 付费模型换 Key」
/// 的专门重发处理(见 resendAfterStream429);其余 4xx 重发大概率复现。
bool isRetryableStreamUpstreamError(Map<String, dynamic>? err) {
  if (err == null) return false;
  bool retryable(dynamic s) =>
      s is int && (s == 500 || s == 502 || s == 503 || s == 504);
  return retryable(err['status']) || retryable(err['reportedStatus']);
}

/// 本地代理服务:对外固定地址 + 固定 API Key,对内轮换 Command Code Key 重试。
/// 对外开放 OpenAI Chat Completions / Anthropic Messages / OpenAI Responses
/// 三个端点(协议转换完整复刻 commandcode-proxy 的 Node 版)。
class ProxyServer {
  ProxyServer({
    required this.host,
    required this.port,
    required this.apiKey,
    required this.pool,
    required this.upstream,
    required this.log,
    required this.device,
    this.modelsProvider,
    int maxConcurrentRequests = 64,
    this.streamIdleTimeout = const Duration(seconds: 30),
    this.streamHardIdleTimeout,
    this.nonStreamIdleTimeout = const Duration(seconds: 90),
    this.preResponseTimeout,
    this.emptySystemPlaceholder = true,
    this.autoContinueStream = false,
    this.cliMode = CcDefaults.cliMode,
    Map<String, String>? virtualModels,
    Map<String, List<String>>? switchOptionsByAlias,
    Map<String, int>? switchActiveByAlias,
    this.onModelSwitched,
  }) : _gate = RequestGate(maxConcurrentRequests.clamp(1, 2000)),
       _maxConcurrentRequests = maxConcurrentRequests.clamp(1, 2000),
       virtualModels = virtualModels ?? <String, String>{},
       switchOptionsByAlias = switchOptionsByAlias ?? <String, List<String>>{},
       switchActiveByAlias = switchActiveByAlias ?? <String, int>{};

  String host;
  int port;

  /// 对客户端暴露的固定 API Key(客户端软件里统一填它)。
  String apiKey;

  final KeyPool pool;
  final CcUpstream upstream;
  final LogStore log;
  final DeviceProfile device;

  /// /v1/models 由外部提供(动态拉取 + 兜底列表)。
  Future<List<CcModel>> Function()? modelsProvider;

  /// 虚拟模型表(别名 → 真实模型),引用传入,界面改动即时生效。
  final Map<String, String> virtualModels;

  /// 各别名的切换候选与当前停靠下标(与 AppConfig 共享引用,
  /// 供 CommandFree 遇到 429 时自动换模型使用)。
  final Map<String, List<String>> switchOptionsByAlias;
  final Map<String, int> switchActiveByAlias;

  /// 自动切换模型后的回调(AppController 用它把新指向持久化 + 刷新界面)。
  void Function(String alias, String from, String to)? onModelSwitched;

  /// 仅该别名启用「上游 429 → 在候选模型间自动切换重试」。
  /// 其他别名 / 真实模型保持原有失败语义。
  static const String commandFreeAlias = 'CommandFree';

  final RequestGate _gate;
  int _overloadRejected = 0;
  int _maxConcurrentRequests = 64;

  int get maxConcurrentRequests => _maxConcurrentRequests;

  set maxConcurrentRequests(int v) {
    _maxConcurrentRequests = v.clamp(1, 2000);
    _gate.limit = _maxConcurrentRequests;
  }

  /// 上游读空闲超时:只计「等下一个 chunk」,每收到一个 chunk 就重置,
  /// 不是整个请求的总时长。
  /// 流式请求下它是「静默告警阈值」:超过只会记日志 + 继续保活等待
  /// (联网搜索 / 长思考期间上游本来就可能几分钟不吐事件);
  /// 非流式请求下仍是直接超时(回 429 + Retry-After)。
  Duration streamIdleTimeout;

  /// 流式请求上游「连续静默」的硬上限:连续这么久一个事件都没有才按假死断开
  /// (429 + Retry-After)。为 null 时按 [streamIdleTimeout] 推导,最低 15 分钟。
  Duration? streamHardIdleTimeout;

  Duration get effectiveStreamHardIdleTimeout {
    final configured = streamHardIdleTimeout;
    if (configured != null && configured > Duration.zero) return configured;
    // 默认按软阈值的 10 倍推导,并限制在 15~60 分钟:
    // 覆盖联网搜索 / 长思考的合法静默,又不至于让真死连接永久占位。
    const minimum = Duration(minutes: 15);
    const maximum = Duration(minutes: 60);
    final scaled = streamIdleTimeout * 10;
    if (scaled < minimum) return minimum;
    if (scaled > maximum) return maximum;
    return scaled;
  }

  Duration nonStreamIdleTimeout;

  /// 流式请求「建连前」阶段(收到请求到拿到上游首个响应头)的总时限兜底:
  /// 超过即中止换 Key/换模型重试,按流内错误/假审批收尾。该阶段 SSE 已建立
  /// 且持续发保活(客户端不会被静默掐断),这里只防 retryInterval 等病态配置
  /// 把请求挂上几个小时。null 或 ≤0 表示不限(仅受 maxAttempts 约束)。
  Duration? preResponseTimeout;

  bool emptySystemPlaceholder;
  bool autoContinueStream;
  String cliMode;

  /// 并发已满时单个请求的排队等待秒数,超过则明确回 429(快速失败)。
  int overloadWaitSeconds = 20;

  /// 请求体上限(100MB,与 Node 版一致):超限回 413。
  static const int maxBodyBytes = 100 * 1024 * 1024;

  HttpServer? _server;
  bool get isRunning => _server != null;
  int get boundPort => _server?.port ?? port;
  final Stopwatch uptime = Stopwatch();

  int totalRequests = 0;
  int successRequests = 0;
  int failedRequests = 0;
  int retriedRequests = 0;
  int streamRequests = 0;
  int keepaliveSent = 0;

  /// CommandFree 因上游 429 自动切换模型的累计次数(记录用,见 stats)。
  int modelSwitches = 0;

  /// 模型记录每日 00:00 重置:定时器 + 上次重置的本地日期
  /// (停机跨天时,下次启动按日期补一次重置)。
  Timer? _modelRecordResetTimer;
  DateTime? _modelRecordResetAt;

  /// free 模型 limits 标记:模型 → 标记有效期(次日 00:00 刷新)。
  /// free 模型的 429 消息含 limit(s) 字样即视为配额用尽:标记后候选切换
  /// 跳过它、别名当前指向它时新请求直接避开;每日 00:00 探测一次,
  /// 仍 limits 则改为每 15 分钟探测一次,直到恢复后移除标记。
  final Map<String, DateTime> limitedFreeModels = {};
  Timer? _freeProbeTimer;

  Future<void> start() async {
    if (_server != null) return;
    await log.startNewSession();
    _server = await HttpServer.bind(host, port, shared: false);
    // 联网搜索会让 IDE 的请求间隔变长:默认 120s 的空闲连接回收太激进,
    // 下一次请求可能正好撞上服务端刚关闭的 keep-alive 连接而表现为断流。
    _server!.idleTimeout = const Duration(minutes: 10);
    uptime.start();
    // 模型记录每天凌晨 12:00(本地 00:00)重置
    _maybeResetModelRecordsForToday();
    _scheduleModelRecordReset();
    log.success('代理服务已启动: http://$host:$boundPort/v1  (固定 Key 已启用)');
    _server!.listen(_handle, onError: (e) => log.error('服务错误: $e'));
  }

  Future<void> stop() async {
    final s = _server;
    if (s == null) return;
    _server = null;
    uptime.stop();
    _modelRecordResetTimer?.cancel();
    _modelRecordResetTimer = null;
    _freeProbeTimer?.cancel();
    _freeProbeTimer = null;
    await s.close(force: true);
    log.info('代理服务已停止');
  }

  /// 重置模型记录(自动切换计数归零);每日 00:00 自动调用。
  void resetModelRecords() {
    _modelRecordResetAt = DateTime.now();
    final had = modelSwitches;
    modelSwitches = 0;
    if (had > 0) {
      log.info('模型记录已重置(每日 00:00):上次累计自动切换 $had 次');
    }
  }

  /// 启动时补重置:上次重置不是今天就先归零,避免停机跨天留下昨日记录。
  void _maybeResetModelRecordsForToday() {
    final now = DateTime.now();
    final last = _modelRecordResetAt;
    if (last != null &&
        last.year == now.year &&
        last.month == now.month &&
        last.day == now.day) {
      return;
    }
    resetModelRecords();
  }

  /// 本地时间下一个 00:00(凌晨 12:00)。
  static DateTime nextMidnight(DateTime from) =>
      DateTime(from.year, from.month, from.day + 1);

  void _scheduleModelRecordReset() {
    _modelRecordResetTimer?.cancel();
    final now = DateTime.now();
    _modelRecordResetTimer = Timer(nextMidnight(now).difference(now), () {
      resetModelRecords();
      // 每日 00:00 探测 limits 标记的 free 模型;仍受限则转每 15 分钟探测
      unawaited(probeLimitedFreeModels());
      _scheduleModelRecordReset();
    });
  }

  // ── free 模型 limits 标记 ─────────────────────────

  bool _isFreeModelLimited(String model) {
    final t = limitedFreeModels[model];
    return t != null && t.isAfter(DateTime.now());
  }

  /// 标记 free 模型为 limits 受限(配额用尽):刷新时间定为次日 00:00。
  /// 仅对 free 模型生效;重复命中只刷新有效期,不重复记日志。
  void _markFreeModelLimited(String model, String reason) {
    if (model.isEmpty || !CcFreeCatalog.isFree(model)) return;
    final was = limitedFreeModels.containsKey(model);
    limitedFreeModels[model] = nextMidnight(DateTime.now());
    if (!was) {
      log.warn('free 模型 limits 受限($reason),已标记:$model,'
          '次日 00:00 探测刷新(仍受限则每 15 分钟探测一次)');
    }
  }

  /// HTTP 429 结果 → free 模型 limits 标记(消息含 limit(s) 才标记)。
  /// limits 是按 Key 的配额:forwardGenerate 内部已换 Key 重试(撞 429 的
  /// Key 都已被冷却标记),池里还有未冷却 Key 时暂不标记模型 —— 避开模型
  /// 前应先换 Key 尝试;只有 Key 池用尽才标记(次日 00:00 刷新)。
  void _markLimitedFreeFromResult(dynamic params, UpstreamResult r) {
    if (r.status != 429 || params is! Map) return;
    if (!isLimitsMessage(errorMessageFromBytes(r.bodyBytes))) return;
    final isFree = CcFreeCatalog.isFree((params['model'] ?? '').toString());
    if (pool.keys.any((k) => !k.isBlockedFor(freeModel: isFree))) return;
    _markFreeModelLimited(
      (params['model'] ?? '').toString(),
      '上游 429 limits,Key 池已用尽',
    );
  }

  /// 手动清除全部 free 模型 limits 标记(界面「重置 429 记录」入口)。
  void clearFreeModelLimits() {
    if (limitedFreeModels.isEmpty) return;
    final n = limitedFreeModels.length;
    limitedFreeModels.clear();
    _freeProbeTimer?.cancel();
    _freeProbeTimer = null;
    log.info('已手动清除 $n 个 free 模型的 limits 标记');
  }

  /// 探测全部 limits 标记的 free 模型:恢复的移除标记;仍有未恢复的
  /// 转每 15 分钟探测一次,直到全部恢复。
  Future<void> probeLimitedFreeModels() async {
    if (limitedFreeModels.isEmpty) return;
    var pending = 0;
    for (final model in limitedFreeModels.keys.toList()) {
      final r = await probeFreeModel(model);
      if (r == true) {
        limitedFreeModels.remove(model);
        log.info('free 模型探测已恢复,移除标记:$model');
      } else {
        pending++;
        // 标记有效期续到次日刷新点:探测间隔期间候选选择/主动避开仍生效
        limitedFreeModels[model] = nextMidnight(DateTime.now());
        log.warn(r == false
            ? 'free 模型探测仍 limits 受限,15 分钟后再试:$model'
            : 'free 模型探测无法判定(网络/其他错误),保留标记:$model');
      }
    }
    _freeProbeTimer?.cancel();
    _freeProbeTimer = null;
    if (pending > 0) {
      _freeProbeTimer = Timer(
        const Duration(minutes: 15),
        () => unawaited(probeLimitedFreeModels()),
      );
    }
  }

  /// 探测单个 free 模型是否恢复:发最小请求,429 不烧 Key 冷却。
  /// 返回 true=已恢复,false=仍 limits 受限,null=无法判定(网络/其他错误)。
  Future<bool?> probeFreeModel(String model) async {
    try {
      final ccBody = buildCcRequest({
        'model': model,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
        'max_tokens': 1,
      }, device: device, cliMode: cliMode);
      final result = await upstream.forwardGenerate(
        ccBody: ccBody,
        sessionId: newUuid(),
        attemptLimit: 1,
        markRateLimitedOn429: false,
      );
      if (result.status == 429) {
        return isLimitsMessage(errorMessageFromBytes(result.bodyBytes))
            ? false
            : null;
      }
      if (!result.ok || result.response == null) return null;
      // free 模型的 limits 也可能在 200 之后以流内 error 事件出现:读完确认
      final lines = result.response!.transform(
        utf8.decoder,
      ).transform(const LineSplitter());
      await for (final line in lines.timeout(const Duration(seconds: 60))) {
        if (line.trim().isEmpty) continue;
        dynamic ev;
        try {
          ev = jsonDecode(line);
        } catch (_) {
          continue;
        }
        if (ev is! Map) continue;
        if (ev['type'] == 'error') {
          return isLimitsMessage(errorMessageOf(ev)) ? false : null;
        }
        if (ev['type'] == 'finish') return true;
      }
      return true; // 流正常结束且未遇到错误
    } on TimeoutException {
      return null;
    } catch (_) {
      return null;
    }
  }

  String get address => 'http://$host:$boundPort/v1';

  Future<void> _handle(HttpRequest req) async {
    totalRequests++;
    final res = req.response;
    _cors(req, res);
    final path = req.uri.path;

    try {
      if (req.method == 'OPTIONS') {
        res.statusCode = 204;
        await res.close();
        return;
      }

      if (path == '/health') {
        await _json(res, 200, {'status': 'ok', 'running': isRunning});
        return;
      }
      if (path == '/' || path == '/info') {
        await _json(res, 200, {
          'name': 'commandcode_server',
          'baseUrl': address,
          'endpoints': [
            'POST /v1/chat/completions',
            'POST /v1/messages',
            'POST /v1/responses',
            'GET /v1/models',
            'GET /local/stats',
            'GET /local/virtual-models',
          ],
          'keysTotal': pool.length,
        });
        return;
      }

      if (!_authorized(req)) {
        await _json(res, 401, {
          'error': {'message': 'invalid api key', 'type': 'auth_error'},
        });
        return;
      }

      if (path == '/local/stats') {
        await _json(res, 200, stats());
        return;
      }
      if (path == '/local/virtual-models') {
        await _json(res, 200, {'virtualModels': virtualModels});
        return;
      }
      if (path == '/v1/models' && req.method == 'GET') {
        final models = await modelsProvider?.call() ?? CcModels.fallback;
        final now = nowUnix();
        await _json(res, 200, {
          'object': 'list',
          'data': models.map((m) => m.toJson(now)).toList(),
        });
        return;
      }

      if (path == '/v1/chat/completions' ||
          path == '/v1/messages' ||
          path == '/v1/responses') {
        if (req.method != 'POST') {
          await _json(res, 404, {
            'error': {'message': 'not found: $path', 'type': 'not_found_error'},
          });
          return;
        }
        final admitted = await _gate.acquire(
          wait: Duration(seconds: overloadWaitSeconds),
        );
        if (!admitted) {
          _overloadRejected++;
          failedRequests++;
          log.warn(
            '并发已满(在途 ${_gate.active}/$maxConcurrentRequests,'
            '排队 ${_gate.waiting}),拒绝: ${req.method} $path',
          );
          await _json(res, 429, {
            'error': {
              'message': 'server busy: too many concurrent upstream requests',
              'type': 'rate_limit_error',
            },
            'retry_after': 5,
          });
          return;
        }
        try {
          if (path == '/v1/chat/completions') {
            await _handleChat(req, res);
          } else if (path == '/v1/messages') {
            await _handleMessages(req, res);
          } else {
            await _handleResponses(req, res);
          }
        } finally {
          _gate.release();
        }
        return;
      }

      await _json(res, 404, {
        'error': {'message': 'not found: $path', 'type': 'not_found_error'},
      });
    } catch (e, st) {
      log.error('处理请求异常 $path: $e\n$st');
      failedRequests++;
      try {
        await _json(res, 500, {
          'error': {'message': '$e', 'type': 'proxy_error'},
        });
      } catch (_) {}
    }
  }

  bool _authorized(HttpRequest req) {
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    if (auth == null) return false;
    const prefix = 'Bearer ';
    if (!auth.startsWith(prefix)) return false;
    return auth.substring(prefix.length).trim() == apiKey;
  }

  // ── 公共转发骨架 ────────────────────────────────

  /// 读取客户端请求体(超限回 413);返回 null 表示已回错误。
  Future<List<int>?> _readBodyChecked(
    HttpRequest req, {
    required Future<void> Function(int, String, String, int?) sendErr,
  }) async {
    try {
      final builder = BytesBuilder(copy: false);
      var total = 0;
      await for (final chunk in req) {
        total += chunk.length;
        if (total > maxBodyBytes) {
          // 排空剩余 body,保持 keep-alive 可复用
          await req.drain<void>();
          await sendErr(
            413,
            'invalid_request_error',
            'Request body too large',
            null,
          );
          return null;
        }
        builder.add(chunk);
      }
      return builder.takeBytes();
    } catch (_) {
      await sendErr(
        400,
        'invalid_request_error',
        'Failed to read request body',
        null,
      );
      return null;
    }
  }

  Future<Map<String, dynamic>?> _parseJson(
    List<int> bytes,
    HttpResponse res, {
    required Future<void> Function(int, String, String, int?) sendErr,
  }) async {
    if (bytes.isEmpty) {
      await sendErr(400, 'invalid_request_error', 'Invalid JSON body', null);
      return null;
    }
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) {
        await sendErr(400, 'invalid_request_error', 'Invalid JSON body', null);
        return null;
      }
      return decoded;
    } catch (_) {
      await sendErr(400, 'invalid_request_error', 'Invalid JSON body', null);
      return null;
    }
  }

  /// 收集客户端 headers(小写化,供 session 派生)。
  Map<String, dynamic> _clientHeaders(HttpRequest req) {
    final out = <String, dynamic>{};
    req.headers.forEach((k, v) => out[k.toLowerCase()] = v.join(','));
    return out;
  }

  /// session id 派生用的 key:本服务的固定 Key(池内 CC Key 按尝试轮换,
  /// 不能用它派生 —— 同一次请求的所有尝试必须共用同一 session)。
  String _sessionDerivationKey() => apiKey;

  ({List<int> bytes, String? alias}) _applyVirtualModel(List<int> body) {
    if (body.isEmpty || virtualModels.isEmpty) {
      return (bytes: body, alias: null);
    }
    try {
      final text = utf8.decode(body);
      if (!text.contains('"model"')) return (bytes: body, alias: null);
      final json = jsonDecode(text);
      if (json is! Map) return (bytes: body, alias: null);
      final model = json['model'];
      if (model is! String) return (bytes: body, alias: null);
      final target = virtualModels[model];
      if (target == null || target.isEmpty || target == model) {
        return (bytes: body, alias: null);
      }
      json['model'] = target;
      return (bytes: utf8.encode(jsonEncode(json)), alias: model);
    } catch (_) {
      return (bytes: body, alias: null);
    }
  }

  /// 客户端是否显式要求 SSE(部分 SDK 不带 Accept 头,以 body 的 stream 字段为准)。
  bool _acceptsSse(HttpRequest req) {
    final accept = req.headers.value(HttpHeaders.acceptHeader) ?? '';
    return accept.contains('text/event-stream');
  }

  // ── 别名 多模型切换 ───────────────────────────────
  //
  // 任一别名只要在配置里登记了 ≥2 个候选模型,上游返回 429 时就会在候选间
  // 依次切换(每个候选最多尝试一次),每次切换把新指向写回 virtualModels /
  // 停靠下标(界面即时可见),并写日志 + 累计 modelSwitches 作为记录;
  // 候选全部 429 或切换次数达到上游重试上限后,把最后一次 429 原样交还调用方
  // (即向下游返回失败)。单目标别名与真实模型不走该逻辑,保持原有失败语义。
  // 仅 CommandFree 别名在模型下架兜底里强制走 free 替换,其余别名的 free 候选
  // 仍按 free 规则兜底;自动切换本身对所有多候选别名生效。

  /// 带别名 429 自动换模型的转发。
  Future<UpstreamResult> _forwardWithModelFallback({
    required String? alias,
    required Map<String, dynamic> ccBody,
    required String sessionId,
    Map<String, String> incomingHeaders = const {},
    /// 透传给 forwardGenerate:客户端已断开 / 建连总时限到点时停止重试。
    bool Function()? shouldAbort,
  }) async {
    final params = ccBody['params'];
    // 别名当前指向已被标记 limits 的 free 模型:直接避开(切到未标记候选),
    // 不再发一次必然 429 的往返。
    if (alias != null && params is Map) {
      final current = (params['model'] ?? '').toString();
      if (_isFreeModelLimited(current)) {
        final candidate = _nextFallbackCandidate(alias, {current});
        if (candidate != null) {
          params['model'] = candidate;
          virtualModels[alias] = candidate;
          modelSwitches++;
          log.warn('$alias 当前模型 $current 已被标记 limits 受限,主动切换到 $candidate');
          onModelSwitched?.call(alias, current, candidate);
        }
      }
    }
    var result = await upstream.forwardGenerate(
      ccBody: ccBody,
      sessionId: sessionId,
      incomingHeaders: incomingHeaders,
      shouldAbort: shouldAbort,
    );
    // free 模型 429 且消息含 limits 字样 → 标记配额受限(次日 00:00 刷新),
    // 与是否可切换候选无关
    _markLimitedFreeFromResult(params, result);
    // 只对登记了 ≥2 个候选的别名生效;429 之外(含成功)保持原样
    if (alias == null || result.status != 429) {
      return result;
    }
    final options = switchOptionsByAlias[alias] ?? const <String>[];
    if (options.length < 2 || params is! Map) {
      // 没有可切换的候选,按原失败返回
      return result;
    }

    final tried = <String>{};
    final current = (params['model'] ?? '').toString();
    if (current.isNotEmpty) tried.add(current);

    var switches = 0;
    // 尝试次数上限:候选数量与上游重试上限取小
    final maxSwitches = options.length < upstream.maxAttempts
        ? options.length
        : upstream.maxAttempts;
    while (result.status == 429 && switches < maxSwitches) {
      if (shouldAbort?.call() ?? false) break;
      final candidate = _nextFallbackCandidate(alias, tried);
      if (candidate == null) break;
      final from = (params['model'] ?? '').toString();
      params['model'] = candidate;
      virtualModels[alias] = candidate;
      tried.add(candidate);
      switches++;
      modelSwitches++;
      log.warn('$alias 上游 429,自动切换模型:$from → $candidate');
      onModelSwitched?.call(alias, from, candidate);
      result = await upstream.forwardGenerate(
        ccBody: ccBody,
        sessionId: sessionId,
        incomingHeaders: incomingHeaders,
        shouldAbort: shouldAbort,
      );
      _markLimitedFreeFromResult(params, result);
    }
    if (result.status == 429) {
      log.error(
        '$alias 候选模型均返回 429(已尝试 ${tried.join(' / ')}),'
        '达到重试上限,向下游返回失败',
      );
    }
    return result;
  }

  /// 从候选列表挑一个尚未尝试、且未被标记 limits 的模型,并推进停靠下标。
  String? _nextFallbackCandidate(String alias, Set<String> tried) {
    final options = switchOptionsByAlias[alias];
    if (options == null || options.isEmpty) return null;
    var start = switchActiveByAlias[alias] ?? 0;
    if (start < 0 || start >= options.length) start = 0;
    for (var step = 1; step <= options.length; step++) {
      final idx = (start + step) % options.length;
      final candidate = options[idx];
      if (candidate.isEmpty || tried.contains(candidate)) continue;
      if (_isFreeModelLimited(candidate)) continue; // limits 标记中的跳过
      switchActiveByAlias[alias] = idx;
      return candidate;
    }
    return null;
  }

  /// 上游 NDJSON 行泵:按行回调(可异步,便于 await 写回客户端)。
  ///
  /// [idle] 是「静默阈值」:超过后调用 [onIdle] 记录日志,请求继续等待 ——
  /// 联网搜索 / 长思考期间上游合法地可能几分钟不吐任何事件。
  /// [hardIdle] 是硬上限:连续静默超过它才抛 TimeoutException,
  /// 防止真正死掉的连接永久占住并发位;[hardIdle] 为 null 时退化为
  /// 旧行为(超过 [idle] 立即抛,供非流式端点使用)。
  Future<void> pumpLines(
    HttpClientResponse res,
    Future<void> Function(String line) onLine, {
    Duration? idle,
    Duration? hardIdle,
    void Function(Duration quiet)? onIdle,
    bool Function()? shouldAbort,
  }) async {
    final lines = res.transform(utf8.decoder).transform(const LineSplitter());
    if (idle == null || idle <= Duration.zero) {
      await for (final line in lines) {
        if (shouldAbort?.call() ?? false) throw const _ClientGoneAbort();
        await onLine(line);
      }
      return;
    }
    final hard = hardIdle != null && hardIdle > idle ? hardIdle : idle;
    if (hard == idle) {
      // 非流式:静默到点即视为假死
      final stream = lines.timeout(
        idle,
        onTimeout: (sink) =>
            sink.addError(TimeoutException('STREAM_IDLE_TIMEOUT')),
      );
      await for (final line in stream) {
        if (shouldAbort?.call() ?? false) throw const _ClientGoneAbort();
        await onLine(line);
      }
      return;
    }

    final done = Completer<void>();
    late final StreamSubscription<String> sub;
    Timer? watchdog;
    var lastActivity = DateTime.now();
    var softNotified = false;

    void fail(Object error, [StackTrace? st]) {
      if (done.isCompleted) return;
      if (st == null) {
        done.completeError(error);
      } else {
        done.completeError(error, st);
      }
    }

    sub = lines.listen(
      (line) async {
        sub.pause();
        lastActivity = DateTime.now();
        softNotified = false;
        try {
          if (shouldAbort?.call() ?? false) throw const _ClientGoneAbort();
          await onLine(line);
        } catch (e, st) {
          fail(e, st);
          await sub.cancel();
          return;
        }
        if (!done.isCompleted) sub.resume();
      },
      onError: (Object e, StackTrace st) => fail(e, st),
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );

    final tickMs = (hard.inMilliseconds ~/ 4).clamp(100, 1000);
    watchdog = Timer.periodic(Duration(milliseconds: tickMs), (_) {
      if (done.isCompleted) return;
      // 客户端已断开:立刻掐掉上游读取,不再空转占用并发。
      if (shouldAbort?.call() ?? false) {
        fail(const _ClientGoneAbort());
        sub.cancel();
        return;
      }
      final quiet = DateTime.now().difference(lastActivity);
      if (quiet >= hard) {
        // 真正的假死:断开上游,由调用方按可重试错误收尾
        fail(TimeoutException('STREAM_IDLE_TIMEOUT'));
        sub.cancel();
        return;
      }
      if (!softNotified && quiet >= idle) {
        softNotified = true;
        onIdle?.call(quiet);
      }
    });

    try {
      await done.future;
    } finally {
      watchdog.cancel();
      await sub.cancel();
    }
  }

  static String bodyText(List<int>? bytes) =>
      bytes == null ? '' : utf8.decode(bytes, allowMalformed: true);

  // ── SSE 公共 ────────────────────────────────────

  Future<void> _beginSse(HttpResponse res) async {
    res.statusCode = 200;
    res.headers.contentType = ContentType(
      'text',
      'event-stream',
      charset: 'utf-8',
    );
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    res.headers.set('X-Accel-Buffering', 'no');
    res.bufferOutput = false; // 关闭输出缓冲,SSE 事件逐条到达
    try {
      await res.flush().timeout(SerializedSseWriter.flushTimeout);
    } catch (_) {
      // 客户端已断开(flush 挂住 / 连接失效):继续往下走,
      // 由后续写失败与心跳确认尽早收尾并释放并发。
    }
  }

  Timer? _startKeepalive(
    Future<bool> Function(String) write,
    String comment, {
    void Function()? onTick,
  }) {
    // 2s 一次:部分客户端(如 Trae 自定义模型)按「最近一次收到数据」计
    // 首字/读空闲超时,5s 的间隔会先撞上它的 ~3s 阈值而表现为断流。
    // 保活必须走和事件相同的串行写队列,否则并发 flush 会抛
    // StateError("StreamSink is bound to a stream") 把流打断。
    return Timer.periodic(const Duration(seconds: 2), (t) async {
      keepaliveSent++;
      final ok = await write(comment);
      if (!ok) {
        t.cancel();
        return;
      }
      onTick?.call();
    });
  }

  static Future<void> _closeQuietly(HttpResponse res) async {
    try {
      await res.close().timeout(SerializedSseWriter.flushTimeout);
    } catch (_) {}
  }

  Future<void> _json(HttpResponse res, int status, Object body) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncodeSafe(body));
    await res.close();
  }

  static String jsonEncodeSafe(Object body) {
    try {
      return const JsonEncoder.withIndent('  ').convert(body);
    } catch (_) {
      return '{"error":"encode failed"}';
    }
  }

  /// 上游错误 → 下游(映射 CC 状态码,透传完整错误体:code / retry_after)。
  static Future<void> _sendUpstreamError(
    UpstreamResult result,
    Future<void> Function(int status, Map<String, dynamic> body) sendBody,
  ) async {
    final mapped = mapCcError(result.status, bodyText(result.bodyBytes));
    await sendBody(mapped.status, mapped.body);
  }

  // ── POST /v1/chat/completions ────────────────────

  /// 用户在假审批里选「已完成」后的下一轮:历史里出现过我们的假审批提问
  /// (任务状态 / 是否已完成),且最后一条 tool 消息内容含「已完成」。
  /// 「未完成,请继续」里也含「完成」二字,必须排除,避免把继续当成结束。
  static bool _isTaskDoneReply(
    Map<String, dynamic> openaiReq,
    String? askTool,
  ) {
    if (askTool == null || askTool.isEmpty) return false;
    final messages = openaiReq['messages'];
    if (messages is! List || messages.isEmpty) return false;
    var sawAsk = false;
    for (final m in messages) {
      if (m is! Map) continue;
      if (m['role'] == 'assistant' && m['tool_calls'] is List) {
        for (final tc in m['tool_calls'] as List) {
          if (tc is! Map) continue;
          final fn = tc['function'];
          final name = fn is Map ? (fn['name'] ?? '').toString() : '';
          final args = fn is Map ? (fn['arguments'] ?? '').toString() : '';
          if (name == askTool &&
              (args.contains('任务状态') || args.contains('是否已完成'))) {
            sawAsk = true;
            break;
          }
        }
      }
      if (sawAsk) break;
    }
    if (!sawAsk) return false;
    final last = messages.last;
    if (last is! Map || last['role'] != 'tool') return false;
    final content = (last['content'] ?? '').toString();
    if (content.contains('未完成')) return false;
    return content.contains('已完成');
  }

  /// 自动续流第 [round] 轮综合审计:问上游「任务是否真的全部完成」。
  /// 返回 true = 已完成,false = 未完成,null = 无法判定(上游失败 / 结论不明)。
  /// [clientGone] 为真时立即中止本轮审计(客户端已断开,不再占用上游并发)。
  Future<bool?> _auditTaskDone({
    required Map<String, dynamic> openaiReq,
    required List<dynamic> messages,
    required String turnText,
    required Map<String, String> headers,
    required String sessionId,
    required int round,
    bool Function()? clientGone,
  }) async {
    if (clientGone?.call() ?? false) throw const _ClientGoneAbort();
    final text = turnText.trim();

    List<dynamic> buildMsgs({required bool backfill}) {
      final msgs = List<dynamic>.from(messages);
      if (text.isNotEmpty) {
        msgs.add({'role': 'assistant', 'content': text});
      }
      msgs.add({
        'role': 'user',
        'content':
            '请对当前任务做第 $round/3 轮综合审计:对照最初的需求、'
            '已经完成的全部操作与工具结果,判断任务是否真的全部完成。\n'
            '只输出一行结论,格式必须是「结论:已完成」或「结论:未完成」;'
            '未完成时在结论后另起一行写明还缺哪些工作。不要调用任何工具。',
      });
      return backfill ? backfillAssistantReasoning(msgs) : msgs;
    }

    // 审计请求自身可能被打回「历史缺 reasoning_content」:审计追加的 assistant
    // 消息不带思考内容,thinking 模型要求历史里每条 assistant 消息都带 reasoning。
    // 命中后补齐占位重发一次(只重发一次,再失败按「无法判定」处理)。
    var backfill = false;
    for (var attempt = 0; attempt < 2; attempt++) {
      final auditReq = Map<String, dynamic>.from(openaiReq);
      auditReq['messages'] = buildMsgs(backfill: backfill);
      final ccBody = buildCcRequest(
        auditReq,
        device: device,
        cliMode: cliMode,
        emptySystemPlaceholder: emptySystemPlaceholder,
      );
      UpstreamResult result;
      try {
        result = await upstream.forwardGenerate(
          ccBody: ccBody,
          sessionId: sessionId,
          incomingHeaders: headers,
        );
      } catch (e) {
        log.warn('自动续流审计第 $round/3 轮请求失败: $e');
        return null;
      }
      if (result.attempts > 1) retriedRequests++;
      if (!result.ok || result.response == null) {
        log.warn('自动续流审计第 $round/3 轮上游返回 ${result.status}');
        return null;
      }
      final buf = StringBuffer();
      // 审计回合本身也可能被上游打回(典型:免费模型服务不可用,200 后流内报错)。
      // 这种情况要单独记日志,不能和「审计答非所问」混在一起。
      String? streamError;
      Map<String, dynamic>? streamErrBody;
      try {
        await pumpLines(
          result.response!,
          (line) async {
            final trimmed = line.trim();
            if (trimmed.isEmpty) return;
            Map<String, dynamic> event;
            try {
              final decoded = jsonDecode(trimmed);
              if (decoded is! Map<String, dynamic>) return;
              event = decoded;
            } catch (_) {
              return;
            }
            if (event['type'] == 'error') {
              final mapped = mapCcEventError(event);
              final err = mapped.body['error'];
              streamError =
                  '${mapped.status} ${err is Map ? err['message'] : ''}'.trim();
              streamErrBody = mapped.body;
              return;
            }
            if (event['type'] != 'text-delta') return;
            if (buf.length >= 2000) return;
            buf.write((event['text'] ?? '').toString());
          },
          idle: streamIdleTimeout,
          hardIdle: effectiveStreamHardIdleTimeout,
          shouldAbort: clientGone,
        );
      } on _ClientGoneAbort {
        log.info('自动续流审计第 $round/3 轮读取中止:客户端已断开');
        rethrow;
      } catch (e) {
        log.warn('自动续流审计第 $round/3 轮读取失败: $e');
      }
      if (clientGone?.call() ?? false) throw const _ClientGoneAbort();

      if (streamErrBody != null &&
          !backfill &&
          isMissingReasoningContentError(streamErrBody)) {
        log.warn(
          '自动续流审计第 $round/3 轮被上游要求回传 reasoning_content,'
          '补齐后重发',
        );
        backfill = true;
        continue;
      }

      final verdict = buf.toString();
      log.info(
        '自动续流审计第 $round/3 轮结论: '
        '"${verdict.length > 160 ? '${verdict.substring(0, 160)}…' : verdict}"',
      );
      // 先判「未完成」:像「未完成,请继续」这类回答里也含「完成」二字。
      if (verdict.contains('未完成')) return false;
      if (verdict.contains('已完成')) return true;
      if (streamError != null) {
        log.warn('自动续流审计第 $round/3 轮上游流内错误: $streamError');
      }
      return null;
    }
    return null;
  }

  /// 「已完成」终结(流式):直接给 IDE 一个 stop 收尾,不跑上游。
  Future<void> _emitTaskDoneStream(
    HttpResponse res,
    String model,
    String completionId,
    int created,
  ) async {
    streamRequests++;
    final writer = SerializedSseWriter(res);
    try {
      await _beginSse(res);
      await writer.write(
        OpenAiSseTranslator.makeChunk(
          completionId,
          created,
          model,
          {'role': 'assistant', 'content': '任务已完成。'},
          null,
          null,
        ),
      );
      await writer.write(
        OpenAiSseTranslator.makeChunk(
          completionId,
          created,
          model,
          {},
          'stop',
          null,
        ),
      );
      await writer.write('data: [DONE]\n\n');
    } finally {
      await _closeQuietly(res);
    }
  }

  /// 「已完成」终结(非流式):直接回 stop,不跑上游。
  Future<void> _emitTaskDoneJson(
    HttpResponse res,
    String model,
    String completionId,
    int created,
  ) async {
    await _json(res, 200, {
      'id': completionId,
      'object': 'chat.completion',
      'created': created,
      'model': model,
      'choices': [
        {
          'index': 0,
          'message': {'role': 'assistant', 'content': '任务已完成。'},
          'finish_reason': 'stop',
        },
      ],
      'usage': {
        'prompt_tokens': 0,
        'completion_tokens': 0,
        'total_tokens': 0,
        'prompt_tokens_details': {'cached_tokens': 0},
      },
    });
  }

  Future<void> _handleChat(HttpRequest req, HttpResponse res) async {
    final bytes = await _readBodyChecked(
      req,
      sendErr: (s, t, m, r) async {
        await _json(res, s, {
          'error': {'message': m, 'type': t},
        });
      },
    );
    if (bytes == null) return;
    final rewrite = _applyVirtualModel(bytes);
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k.toLowerCase()] = v.join(',');
    });

    final openaiReq = await _parseJson(
      rewrite.bytes,
      res,
      sendErr: (s, t, m, r) async {
        await _json(res, s, {
          'error': {'message': m, 'type': t},
        });
      },
    );
    if (openaiReq == null) return;

    // 必须在完整解析 body 后判定:大 system prompt / 工具定义会让 "stream"
    // 字段出现在几万字节之后,按前 4KB 正则探测会误判成非流式,
    // 导致客户端收到 JSON 而非 SSE(表现为模型请求失败 / 反复重试)。
    final isStream = _acceptsSse(req) || openaiReq['stream'] == true;

    final ccBody = buildCcRequest(
      openaiReq,
      device: device,
      cliMode: cliMode,
      emptySystemPlaceholder: emptySystemPlaceholder,
    );
    final promptCacheKey = openaiReq['prompt_cache_key'];
    final sessionId = getSessionId(
      incomingHeaders: _clientHeaders(req),
      apiKey: _sessionDerivationKey(),
      promptCacheKey: promptCacheKey is String ? promptCacheKey : null,
      ccBody: ccBody,
    );
    final model =
        (openaiReq['model'] is String &&
            (openaiReq['model'] as String).isNotEmpty)
        ? openaiReq['model'] as String
        : CcDefaults.defaultModel;
    final completionId = 'chatcmpl-${newUuid().substring(0, 12)}';
    final created = nowUnix();

    final msgCount = openaiReq['messages'] is List
        ? (openaiReq['messages'] as List).length
        : 0;
    final toolCount = openaiReq['tools'] is List
        ? (openaiReq['tools'] as List).length
        : 0;
    // 中断兜底用:找到客户端的「提问」工具(如 Trae 的 AskUserQuestion),
    // 流确实要断时可以伪造一次工具调用,把「任务是否已完成」问给用户。
    String? askTool;
    final rawTools = openaiReq['tools'];
    if (rawTools is List) {
      for (final t in rawTools) {
        if (t is! Map) continue;
        final fn = t['function'];
        if (fn is! Map) continue;
        final name = fn['name']?.toString() ?? '';
        final lower = name.toLowerCase();
        if (lower == 'askuserquestion' ||
            lower.contains('ask_user') ||
            lower == 'askuser') {
          askTool = name;
          break;
        }
      }
    }
    // 用户在假审批里选「已完成」:IDE 下一轮会把 tool 结果回传回来。
    // 此时不再跑上游,直接给一个 stop 终结,让 IDE 侧任务正常结束;
    // 否则代理这边断了、IDE 还在等上游,两边对不上。
    // 识别口径:历史里出现过我们的假审批提问(任务是否已完成),
    // 且最后一条 tool 消息内容含「已完成」。
    final taskDoneByUser = _isTaskDoneReply(openaiReq, askTool);
    if (taskDoneByUser) {
      log.info('[DEBUG] chat id=$completionId 用户已确认任务完成,直接终结');
      if (isStream) {
        await _emitTaskDoneStream(res, model, completionId, created);
      } else {
        await _emitTaskDoneJson(res, model, completionId, created);
      }
      successRequests++;
      return;
    }
    log.info(
      '[DEBUG] chat id=$completionId 收到 model=$model '
      '${rewrite.alias != null ? 'alias=${rewrite.alias} ' : ''}'
      'stream=$isStream messages=$msgCount tools=$toolCount '
      'max_tokens=${openaiReq['max_tokens'] ?? '-'} '
      'reasoning_effort=${openaiReq['reasoning_effort'] ?? '-'} '
      'body=${rewrite.bytes.length}B '
      'keys=${openaiReq.keys.join(',')}',
    );

    // 重试 / 重发 / 审计闭包都不依赖上游结果,先构建;上游拉取流式放在
    // _chatStream 内(SSE 建立并持续保活之后)进行——上游慢 / 连续超时的
    // 重试阶段客户端仍能收到字节,不会被静默掐断(Trae 4054 的根因)。
    // agent 回环(最后一条是工具结果)下,上游长上下文时偶发只输出
    // 一句「下一步计划」就以 finish=stop 收尾、不带 tool-call;IDE 收到
    // 正常 stop 会直接结束任务。这里准备一次自动续跑,由 _chatStream
    // 按回合结果决定是否触发。
    Future<UpstreamResult?> Function()? continueGenerate;
    final messages = openaiReq['messages'];
    final lastRole =
        messages is List && messages.isNotEmpty && messages.last is Map
        ? (messages.last as Map)['role']?.toString()
        : null;
    // 上游部分 provider(thinking 模型)要求:请求历史里**每条** assistant 消息
    // 都带回 reasoning_content,否则整轮 400
    // (Missing required parameter: 'messages[N].reasoning_content')。
    // 客户端(IDE)回传历史时通常不带思考内容 → 命中该错误后用占位补齐并重发。
    // strictReasoning 一旦置位,本轮后续请求(审计/续跑/循环重提)也一并补齐。
    var strictReasoning = false;
    List<dynamic> withReasoning(List<dynamic> msgs) =>
        strictReasoning ? backfillAssistantReasoning(msgs) : msgs;
    // 续跑闭包对所有带工具的流式回合可用:既服务旧的「纯叙述自动续跑」
    // (其额外触发条件 lastRole==tool/autoContinueStream 在 _chatStream 内保留,
    //  避免普通提问的短叙述被自动续跑),也服务部分结束(length/pause_turn)与
    //  流内 504/超时/断连后的自动续跑重试。
    if (isStream && toolCount > 0) {
      continueGenerate = () async {
        final retryReq = Map<String, dynamic>.from(openaiReq);
        retryReq['messages'] = withReasoning(
          List<dynamic>.from(messages as List)..add({
            'role': 'user',
            'content': '请继续执行:直接调用所需工具完成剩余操作,不要只输出计划或过渡语。',
          }),
        );
        final retryCc = buildCcRequest(
          retryReq,
          device: device,
          cliMode: cliMode,
          emptySystemPlaceholder: emptySystemPlaceholder,
        );
        final retry = await upstream.forwardGenerate(
          ccBody: retryCc,
          sessionId: sessionId,
          incomingHeaders: headers,
        );
        if (retry.attempts > 1) retriedRequests++;
        return retry;
      };
    }

    // 循环打断重提:流式下恒准备一次。模型陷入复读 / 同工具连调时,
    // _chatStream 会在心跳不断的情况下掐掉当前上游,用这段提示重问一次。
    Future<UpstreamResult?> Function(String detail, String excerpt)? loopRetry;
    if (isStream && messages is List) {
      loopRetry = (detail, excerpt) async {
        final retryReq = Map<String, dynamic>.from(openaiReq);
        final safeExcerpt = excerpt.length > 300
            ? excerpt.substring(excerpt.length - 300)
            : excerpt;
        retryReq['messages'] = withReasoning(
          List<dynamic>.from(messages)..add({
            'role': 'user',
            'content':
                '检测到你刚才的回复陷入了重复循环($detail),'
                '重复片段摘录如下:\n$safeExcerpt\n'
                '请立即停止重复:不要复述已输出内容,换一种方式直接继续完成任务,'
                '需要调工具就直接调工具。',
          }),
        );
        final retryCc = buildCcRequest(
          retryReq,
          device: device,
          cliMode: cliMode,
          emptySystemPlaceholder: emptySystemPlaceholder,
        );
        final retry = await upstream.forwardGenerate(
          ccBody: retryCc,
          sessionId: sessionId,
          incomingHeaders: headers,
        );
        if (retry.attempts > 1) retriedRequests++;
        return retry;
      };
    }

    // 补齐 reasoning_content 后重发本轮请求(只在命中该校验错误时触发)。
    Future<UpstreamResult?> Function()? reasoningRepair;
    if (messages is List) {
      reasoningRepair = () async {
        strictReasoning = true;
        final repairedReq = Map<String, dynamic>.from(openaiReq);
        repairedReq['messages'] = backfillAssistantReasoning(messages);
        final repairedCc = buildCcRequest(
          repairedReq,
          device: device,
          cliMode: cliMode,
          emptySystemPlaceholder: emptySystemPlaceholder,
        );
        // 保留首次尝试可能已切换的模型(CommandFree 命中 429 时会换模型)。
        final origParams = ccBody['params'];
        final repairedParams = repairedCc['params'];
        if (origParams is Map && repairedParams is Map) {
          final origModel = origParams['model'];
          if (origModel != null) repairedParams['model'] = origModel;
        }
        final repaired = await _forwardWithModelFallback(
          alias: rewrite.alias,
          ccBody: repairedCc,
          sessionId: sessionId,
          incomingHeaders: headers,
        );
        if (repaired.attempts > 1) retriedRequests++;
        return repaired;
      };
    }

    // 流内 429(配额用尽/限流)兜底重发。limits 是**按 Key 的配额**:免费
    // 模型遇到带 limits 字样的 429 时,先给当前 Key 附带冷却标记(长周期
    // 窗口:普通 5h / weekly 7d / month 30d),再换池里其它未冷却 Key 重试
    // 同一模型;Key 池用尽才标记模型(次日 00:00 刷新)并切到没试过的候选
    // 模型。免费模型的普通 429(无 limits 字样)仍优先换模型;付费模型直接
    // 换 Key。闭包维护已试模型集合,无可再切换时返回 null,由 _chatStream
    // 的循环降级到报错/假审批路径。
    final tried429Models = <String>{};
    Future<UpstreamResult?> Function(
      KeyInfoLike currentKey,
      String? errorMessage,
    )?
    resendAfterStream429;
    if (isStream) {
      resendAfterStream429 = (currentKey, errorMessage) async {
        final params = ccBody['params'];
        final alias = rewrite.alias;
        final currentModel = params is Map
            ? (params['model'] ?? '').toString()
            : '';
        if (currentModel.isNotEmpty) tried429Models.add(currentModel);
        final isFree =
            currentModel.isNotEmpty && CcFreeCatalog.isFree(currentModel);
        final isLimits = isLimitsMessage(errorMessage);

        // 免费模型 + limits 429:避开模型前先换 Key 尝试 —— 当前 Key 按
        // Key 附带冷却标记;池里还有其它未冷却 Key 就重试同一模型;
        // Key 池用尽才标记模型(次日 00:00 刷新)。
        var keyMarkedForLimits = false;
        if (isFree && isLimits && currentKey is KeyInfo) {
          keyMarkedForLimits = true;
          pool.markRateLimited(
            currentKey,
            retryAfter: ccRateLimitCooldown(message: errorMessage),
            scope: keyBlockScopeFor(freeModel: isFree),
          );
          if (pool.keys.any(
            (k) => k != currentKey && !k.isBlockedFor(freeModel: isFree),
          )) {
            log.warn(
              '流内 429 limits:Key ${currentKey.masked} 已附带冷却标记,'
              '换 Key 重试 $currentModel',
            );
            final retry = await upstream.forwardGenerate(
              ccBody: ccBody,
              sessionId: sessionId,
              incomingHeaders: headers,
            );
            if (retry.attempts > 1) retriedRequests++;
            return retry;
          }
          _markFreeModelLimited(
            currentModel,
            '流内 429 limits,Key 池已用尽',
          );
        } else if (isLimits) {
          // 付费模型的流内 limits:仅标记 free 模型(内部对非 free 是 no-op)
          _markFreeModelLimited(currentModel, '流内 429 limits');
        }

        // 免费模型:换模型(复用别名的候选表与停靠下标逻辑;limits 429 时
        // 只有 Key 池用尽才会走到这里)
        if (alias != null && params is Map && isFree) {
          final candidate = _nextFallbackCandidate(alias, tried429Models);
          if (candidate != null) {
            params['model'] = candidate;
            virtualModels[alias] = candidate;
            tried429Models.add(candidate);
            modelSwitches++;
            log.warn('$alias 流内 429,自动切换模型:$currentModel → $candidate');
            onModelSwitched?.call(alias, currentModel, candidate);
            final switched = await upstream.forwardGenerate(
              ccBody: ccBody,
              sessionId: sessionId,
              incomingHeaders: headers,
            );
            if (switched.attempts > 1) retriedRequests++;
            return switched;
          }
        }

        // 付费模型(或免费候选已试完):换 Key。先按 HTTP 429 的语义把当前
        // Key 标记限流冷却(上面 limits 分支已标记过的不重复计数);池里
        // 还有其它未冷却 Key 才切换重发,单 Key / 全部冷却 → 返回 null
        // 交降级路径。
        if (currentKey is KeyInfo && !keyMarkedForLimits) {
          pool.markRateLimited(
            currentKey,
            retryAfter: ccRateLimitCooldown(message: errorMessage),
            scope: keyBlockScopeFor(freeModel: isFree),
          );
        }
        if (pool.keys.any(
          (k) => k != currentKey && !k.isBlockedFor(freeModel: isFree),
        )) {
          log.warn('流内 429:Key ${currentKey.masked} 限流冷却,换 Key 重发');
          final retry = await upstream.forwardGenerate(
            ccBody: ccBody,
            sessionId: sessionId,
            incomingHeaders: headers,
          );
          if (retry.attempts > 1) retriedRequests++;
          return retry;
        }
        log.warn('流内 429:无其它未冷却 Key 可切换(Key 池用尽)');
        return null;
      };
    }

    // 自动续流:收尾不再弹假审批,改为连问 3 轮综合审计;
    // 任一轮判未完成就直接续跑,三轮都判已完成才静默收尾。
    // clientGone 由 _chatStream 注入:心跳确认客户端已断开时立即中止审计。
    Future<bool?> Function(
      String turnText,
      int round,
      bool Function()? clientGone,
    )?
    auditTask;
    if (isStream && autoContinueStream && toolCount > 0) {
      auditTask = (turnText, round, clientGone) => _auditTaskDone(
        openaiReq: openaiReq,
        messages: withReasoning(messages is List ? messages : const []),
        turnText: turnText,
        headers: headers,
        sessionId: sessionId,
        round: round,
        clientGone: clientGone,
      );
    }

    if (isStream) {
      await _chatStream(
        res,
        (shouldAbort) => _forwardWithModelFallback(
          alias: rewrite.alias,
          ccBody: ccBody,
          sessionId: sessionId,
          incomingHeaders: headers,
          shouldAbort: shouldAbort,
        ),
        model,
        completionId,
        created,
        preResponseTimeout: preResponseTimeout,
        continueGenerate: continueGenerate,
        loopRetry: loopRetry,
        askTool: askTool,
        auditTask: auditTask,
        lastRole: lastRole,
        reasoningRepair: reasoningRepair,
        resendAfterStream429: resendAfterStream429,
      );
    } else {
      final result = await _forwardWithModelFallback(
        alias: rewrite.alias,
        ccBody: ccBody,
        sessionId: sessionId,
        incomingHeaders: headers,
      );
      if (result.attempts > 1) retriedRequests++;
      if (!result.ok) {
        log.error(
          'POST /v1/chat/completions -> ${result.status} '
          '(attempts=${result.attempts}, key=${result.key.masked})',
        );
        await _sendUpstreamError(result, (s, body) async {
          await _json(res, s, body);
        });
        return;
      }
      log.info(
        'POST /v1/chat/completions -> 200 (key=${result.key.masked}, '
        'attempts=${result.attempts}, stream=false)',
      );
      await _chatNonStream(
        res,
        result,
        model,
        completionId,
        created,
        reasoningRepair: reasoningRepair,
      );
    }
  }

  Future<void> _chatStream(
    HttpResponse res,
    Future<UpstreamResult> Function(bool Function() shouldAbort)
    fetchUpstream,
    String model,
    String completionId,
    int created, {
    Duration? preResponseTimeout,
    Future<UpstreamResult?> Function()? continueGenerate,
    Future<UpstreamResult?> Function(String detail, String excerpt)? loopRetry,
    Future<UpstreamResult?> Function()? reasoningRepair,
    Future<UpstreamResult?> Function(
      KeyInfoLike currentKey,
      String? errorMessage,
    )?
    resendAfterStream429,
    String? askTool,
    String? lastRole,
    Future<bool?> Function(
      String turnText,
      int round,
      bool Function()? clientGone,
    )?
    auditTask,
  }) async {
    streamRequests++;
    var translator = OpenAiSseTranslator(model, completionId, created);
    final startedAt = DateTime.now();
    final typeHistogram = <String, int>{};
    var lineCount = 0;
    var keepalives = 0;
    String? firstType;
    int? firstMs;
    var endReason = 'unknown';
    final writer = SerializedSseWriter(res);
    Timer? keepalive;
    // 被扣住的 finish=stop 块(见 pumpLines 回调),用于改写成假审批。
    List<String>? heldFinishEvents;
    // continueOnce 以「零输出」失败(上游没报错、也没写出任何内容,典型:
    // 长思考烧满 max_tokens 以 finish=length 收尾)时置位。这种失败客户端
    // 没收到任何内容,重发一次仍有机会换出正常输出;其它失败(客户端断开/
    // 超时/网络/上游报错/已有部分输出)保持 false,不重试以免重复内容。
    var contZeroOutputFail = false;

    Future<void> writeOut(String s) async {
      await writer.write(s);
    }

    bool isClientGone() => writer.clientGone;

    // 自动审计 / 续跑期间客户端可能已经断开(IDE 取消或关闭窗口)。
    // 主动补一条保活并确认写入成功:失败说明连接已不可用,后续必须
    // 立刻停止审计与续跑,不能客户端已走、代理还占着上游并发空转。
    Future<bool> confirmClientAlive() async {
      if (writer.clientGone) return false;
      final ok = await writer.write(': keepalive\n\n');
      if (ok) keepalives++;
      return ok;
    }

    // 自动续流预算:一次请求最多续跑 2 轮,避免审计与续跑互相套娃。
    var autoContinues = 0;
    const maxAutoContinues = 2;

    // 一轮续跑:把上游后续输出并入同一个助手消息。
    // 返回 null 表示续跑不可用/失败(调用方交回原路径收尾);
    // closed=true 表示续跑回合带工具调用,finish 块已原样写出,只需补 [DONE];
    // 否则返回扣留的 finish 块(只叙述的收尾),留给审计决定继续还是收尾。
    Future<({String text, List<String>? heldFinish, bool closed})?>
    continueOnce() async {
      contZeroOutputFail = false;
      final generator = continueGenerate;
      if (generator == null) return null;
      if (writer.clientGone) return null;
      UpstreamResult? retry;
      try {
        retry = await generator();
      } catch (e) {
        log.warn('自动续流续跑请求失败: $e');
        return null;
      }
      if (retry == null || !retry.ok || retry.response == null) {
        log.warn('自动续流续跑上游返回 ${retry?.status},无法续跑');
        return null;
      }
      final cont = OpenAiSseTranslator(model, completionId, created);
      List<String>? contHeld;
      try {
        await pumpLines(
          retry.response!,
          (line) async {
            if (line.trim().isEmpty) return;
            final events = cont.parseLine(line);
            if (events == null || events.isEmpty) return;
            // 只叙述、零工具调用、finish=stop:先扣住,等审计判定后再决定写法。
            if (line.contains('"type":"finish"') && cont.isHoldableFinish) {
              contHeld = events;
              return;
            }
            await writeOut(events.join());
          },
          idle: streamIdleTimeout,
          hardIdle: effectiveStreamHardIdleTimeout,
          shouldAbort: isClientGone,
          onIdle: (quiet) => log.info(
            '自动续流续跑上游静默 ${quiet.inSeconds}s,继续保活等待 (/v1/chat/completions)',
          ),
        );
      } on _ClientGoneAbort {
        log.info('自动续流续跑中止:客户端已断开');
        return null;
      } on TimeoutException catch (e) {
        log.warn('自动续流续跑读取超时: $e');
        return null;
      } catch (e) {
        // 续跑回合的网络中断 / 循环 LoopBreak 等都按「续跑失败」处理,
        // 返回 null 交调用方降级到审计/假审批,不把异常抛进外层 catch 造成重复收尾。
        log.warn('自动续流续跑读取失败: $e');
        return null;
      }
      if (writer.clientGone) return null;
      if (cont.upstreamError != null ||
          cont.incompleteDetail() != null ||
          !cont.hasOutput) {
        log.warn(
          '自动续流续跑未产出可用结果(finish=${cont.debugFinishReason} '
          'hasOutput=${cont.hasOutput} upstreamError=${cont.upstreamError} '
          'outputTokens=${cont.outputTokens})',
        );
        // 零输出且上游没报错(典型:长思考烧满输出配额以 length 收尾):
        // 客户端没收到任何内容,标记可重试,由调用方决定是否再续一轮。
        contZeroOutputFail = cont.upstreamError == null && !cont.hasOutput;
        return null;
      }
      translator = cont;
      return (
        text: cont.auditText,
        heldFinish: contHeld,
        closed: cont.toolCallCount > 0,
      );
    }

    // 自动续流统一收尾:连问 3 轮综合审计。
    // 任一轮判未完成即停止审计、直接续跑;三轮都判已完成才静默收尾。
    // 每轮先心跳确认客户端还在:已断开则立刻放弃审计,释放并发。
    // 返回非空 endReason 表示已收尾;null 表示客户端已断开或续跑不可用。
    Future<String?> autoAuditFinish({
      required String turnText,
      List<String>? finishEvents,
    }) async {
      final audit = auditTask;
      if (audit == null) return null;
      var text = turnText;
      var held = finishEvents;
      while (true) {
        var done = true;
        // 是否至少有一轮给出明确结论。三轮全「无法判定」时不能盲目当成已完成,
        // 否则上游服务故障被伪装成一个空的正常收尾。
        var judged = false;
        for (var round = 1; round <= 3; round++) {
          if (!await confirmClientAlive()) {
            log.info('自动续流审计第 $round/3 轮前心跳失败:客户端已断开,停止审计');
            return null;
          }
          bool? verdict;
          try {
            verdict = await audit(text, round, isClientGone);
          } on _ClientGoneAbort {
            log.info('自动续流审计第 $round/3 轮中止:客户端已断开');
            return null;
          } catch (e) {
            log.warn('自动续流审计第 $round/3 轮异常: $e');
            verdict = null;
          }
          if (verdict == false) {
            log.warn('自动续流审计第 $round/3 轮判定未完成,停止审计并直接续跑');
            done = false;
            break;
          }
          if (verdict == null) {
            log.warn('自动续流审计第 $round/3 轮未给出明确结论,按已完成处理');
          } else {
            judged = true;
            log.info('自动续流审计第 $round/3 轮判定已完成');
          }
        }
        if (done) {
          // 三轮都「无法判定」且本回合没有任何可用输出(典型:上游服务不可用,
          // 审计请求同样被打回):这不是「已完成」,合成一个空 stop 会让客户端
          // 把服务故障当成正常收尾。交回调用方降级到假审批/报错路径。
          if (!judged && held == null && text.trim().isEmpty) {
            log.warn('自动续流审计全部无法判定且本回合无输出,不再按已完成收尾');
            return null;
          }
          // 静默收尾:有扣留的 finish 块就原样写回(保留 usage),否则补一个 stop。
          if (held != null) {
            await writeOut(held.join());
          } else {
            await writeOut(
              OpenAiSseTranslator.makeChunk(
                completionId,
                created,
                model,
                {},
                'stop',
                null,
              ),
            );
          }
          await writeOut(translator.doneEvent);
          return 'audit-done';
        }
        if (continueGenerate == null || autoContinues >= maxAutoContinues) {
          log.warn('审计判定未完成,但续跑不可用(已续跑 $autoContinues 次),按原路径收尾');
          return null;
        }
        if (!await confirmClientAlive()) {
          log.info('自动续流续跑前心跳失败:客户端已断开,停止续跑');
          return null;
        }
        autoContinues++;
        final cont = await continueOnce();
        if (cont == null) return null;
        if (cont.closed) {
          await writeOut(translator.doneEvent);
          return 'auto-continue';
        }
        text = cont.text;
        held = cont.heldFinish;
      }
    }

    // 流确实要被中断时,不再直接断流:客户端声明了提问工具就伪造一次
    // AskUserQuestion 工具调用,把「任务是否已完成」问给用户,让这一回合
    // 以正常的 tool-call 收尾——用户回答后还能继续对话。
    Future<bool> emitAsk({
      required String question,
      required List<String> tailEvents,
      required String logText,
    }) async {
      if (askTool == null) return false;
      final args = {
        'questions': [
          {
            'question': question,
            'header': '任务状态',
            'options': [
              {'label': '已完成', 'description': '结束当前任务'},
              {'label': '未完成,请继续', 'description': '继续执行剩余操作'},
            ],
            'multiSelect': false,
          },
        ],
      };
      final id = 'call_${DateTime.now().millisecondsSinceEpoch}_ask';
      await writeOut(
        OpenAiSseTranslator.makeChunk(
          completionId,
          created,
          model,
          {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'index': translator.toolCallCount,
                'id': id,
                'type': 'function',
                'function': {'name': askTool, 'arguments': jsonEncode(args)},
              },
            ],
          },
          null,
          null,
        ),
      );
      if (!writer.clientGone) {
        // 正常结束被改写成 tool-call 回合:保留原 finish 块里的 usage,
        // 只把 finish_reason 从 stop 换成 tool_calls。
        if (tailEvents.isEmpty) {
          await writeOut(
            OpenAiSseTranslator.makeChunk(
              completionId,
              created,
              model,
              {},
              'tool_calls',
              null,
            ),
          );
        } else {
          await writeOut(
            tailEvents.join().replaceAll(
              RegExp(
                r'"finish_reason":"(?:stop|length|pause_turn|content_filter)"',
              ),
              '"finish_reason":"tool_calls"',
            ),
          );
        }
        await writeOut(translator.doneEvent);
      }
      log.warn('$logText,已下发 $askTool 假审批询问任务是否完成');
      return !writer.clientGone;
    }

    Future<bool> emitInterruptAsk(String reason) async {
      // 本回合没有任何输出就中断(典型:上游服务暂不可用,流内直接报错):
      // 没有内容可审计,再问 3 轮多半同样被打回,只会拖慢收尾。直接走
      // 假审批/报错路径,把故障如实反馈给 IDE。
      final nothingToAudit = !translator.hasOutput && heldFinishEvents == null;
      // 自动续流:中断也走审计——审计判未完成时还能靠续跑把这一回合救回来。
      if (auditTask != null && !nothingToAudit) {
        if (!await confirmClientAlive()) {
          log.info('流中断($reason):客户端已断开,不再审计');
          return true;
        }
        final handled = await autoAuditFinish(turnText: translator.auditText);
        if (writer.clientGone) return true;
        if (handled != null) {
          log.warn('流中断($reason),自动续流已收尾($handled)');
          return true;
        }
        // 审计与续跑都救不回来:还有提问工具就降级假审批,把「任务是否已
        // 完成/是否继续」交给用户决定,而不是直接抛错把任务打死(无提问
        // 工具时 emitAsk 返回 false,调用方保持原报错行为)。扣留的 finish
        // 块作为 tail 传下去,finish_reason 会被改写成 tool_calls 并保留 usage。
        log.warn('流中断($reason),自动续流未能收尾,降级为假审批/报错');
        return emitAsk(
          question: '模型连接中断($reason)。当前任务是否已完成?',
          tailEvents: heldFinishEvents ?? const [],
          logText: '流中断($reason)',
        );
      }
      if (auditTask != null) {
        log.warn('流中断($reason):本回合零输出,无内容可审计,直接降级为假审批/报错');
      }
      return emitAsk(
        question: '模型连接中断($reason)。当前任务是否已完成?',
        tailEvents: const [],
        logText: '流中断($reason)',
      );
    }

    // 模型正常收尾(finish=stop、无工具调用)时,不直接让 IDE 结束任务,
    // 而是转成一次「是否已完成」的确认,避免模型提前判定任务完成。
    // 自动续流开启时不再问用户,改由三轮综合审计决定续跑还是收尾。
    Future<bool> emitFinishAsk(List<String> finishEvents) async {
      if (auditTask != null) {
        if (!await confirmClientAlive()) {
          log.info('模型结束回合/客户端已断开,不再审计');
          return true;
        }
        final handled = await autoAuditFinish(
          turnText: translator.auditText,
          finishEvents: finishEvents,
        );
        if (handled != null) return true;
        if (writer.clientGone) return true;
        // 审计判未完成但续跑不可用:扣住的 finish 块必须写回,
        // 否则客户端只收到 [DONE] 会因缺少 finish_reason 判定流中断。
        await writeOut(finishEvents.join());
        await writeOut(translator.doneEvent);
        log.warn('自动续流未能续跑,按原样 stop 收尾');
        return !writer.clientGone;
      }
      return emitAsk(
        question: '模型已结束本轮回复。当前任务是否已完成?',
        tailEvents: finishEvents,
        logText: '模型结束回复',
      );
    }

    /// 把续跑/扣留的 finish 交给审计或假审批收尾;无法询问(无提问工具)时
    /// 兜底把 finish 块原样写回 + [DONE],避免客户端只收到流中断。
    /// 返回 false 仅表示客户端已断开(无需再写)。
    Future<bool> finishWithHeld(List<String> held) async {
      if (await emitFinishAsk(held)) return true;
      if (writer.clientGone) return false;
      await writeOut(held.join());
      await writeOut(translator.doneEvent);
      return true;
    }

    /// 自动续跑重试:部分结束(length/pause_turn)或可重试流失败(504/超时/断连/
    /// 无 finish/空输出)后,在审计/假审批/报错之前先用 continueGenerate 无缝
    /// 续跑,把后续输出并入同一助手消息,最多 maxAutoContinues 次。
    /// 返回 null = 续跑不可用/失败/客户端已走(调用方走原有降级路径);
    /// closed=true 表示续跑回合带工具调用收尾、[DONE] 已写;
    /// 否则 held 为续跑回合扣住的 finish 块,交 finishWithHeld 审计/假审批。
    Future<({bool closed, List<String>? held})?> tryAutoResume({
      required String why,
    }) async {
      if (continueGenerate == null || writer.clientGone) return null;
      if (autoContinues >= maxAutoContinues) {
        log.warn('自动续跑($why)跳过:已达续跑预算 $maxAutoContinues');
        return null;
      }
      if (!await confirmClientAlive()) {
        log.info('自动续跑($why)前心跳失败:客户端已断开');
        return null;
      }
      while (autoContinues < maxAutoContinues) {
        autoContinues++;
        log.warn('自动续跑($why):第 $autoContinues/$maxAutoContinues 次续跑重试');
        final cont = await continueOnce();
        if (cont == null) {
          // 零输出收尾(典型:长思考烧满输出配额以 length 收尾)且还有预算:
          // 客户端没收到任何内容,重发一次仍有机会换出正常输出;其它失败
          // 或预算用尽才降级到审批/报错路径。
          if (contZeroOutputFail && autoContinues < maxAutoContinues) {
            log.warn(
              '自动续跑($why):续跑零输出收尾,预算内再续一次'
              '(已续 $autoContinues/$maxAutoContinues)',
            );
            continue;
          }
          log.warn('自动续跑($why)未产出可用结果,降级到审批/报错路径');
          return null;
        }
        if (writer.clientGone) return null;
        if (cont.closed) {
          await writeOut(translator.doneEvent);
          return (closed: true, held: null);
        }
        final held = cont.heldFinish;
        // 续跑又以部分结束(length/pause_turn)收尾且还有预算:再续一次;
        // 纯叙述 stop 或预算用尽的 partial 交审计/假审批,不无限续。
        if (held != null &&
            translator.isPartialEnd &&
            autoContinues < maxAutoContinues) {
          continue;
        }
        if (held != null) {
          return (closed: false, held: held);
        }
        // 无工具调用也没扣住 finish(非常规 finish 已原样写出):补 [DONE] 收尾。
        await writeOut(translator.doneEvent);
        return (closed: true, held: null);
      }
      return null;
    }

    try {
      // 立即建立 SSE 并先发一条保活注释行——先于上游拉取:上游重试阶段与
      // 联网搜索 / 长思考的首字静默期都可达几分钟,这些静默必须让客户端
      // 持续收到字节,否则 IDE 会按首字节/读空闲超时掐断连接(即「断流」/
      // 自定义模型请求失败 4054)。
      await _beginSse(res);
      // 注释行只是字节,部分客户端(严格 SSE 客户端/自研 agent)会跳过注释,
      // 仍按「首个 data 事件」计时。这里立刻发一个合法的空 delta 数据块,
      // 保证首字静默期开始前已有可解析的 data 事件。
      await writeOut(
        OpenAiSseTranslator.makeChunk(
          completionId,
          created,
          model,
          {'role': 'assistant', 'content': ''},
          null,
          null,
        ),
      );
      await writeOut(': keepalive\n\n');
      keepalive = _startKeepalive(
        writer.write,
        ': keepalive\n\n',
        onTick: () => keepalives++,
      );

      // 拉取上游(含换 Key / 换模型重试)。SSE 已建立且保活在打,上游慢或
      // 连续超时的整个重试阶段客户端都在持续收到字节,不会被静默掐断。
      // shouldAbort:客户端已断开(保活写失败)或建连总时限到点即停止重试。
      final timeout = preResponseTimeout;
      final deadlineAt = timeout != null && timeout > Duration.zero
          ? DateTime.now().add(timeout)
          : null;
      final result = await fetchUpstream(() {
        if (writer.clientGone) return true;
        return deadlineAt != null && DateTime.now().isAfter(deadlineAt);
      });
      if (result.attempts > 1) retriedRequests++;
      if (!result.ok) {
        // 建连前失败:SSE 已建立,无法再回 HTTP 状态码,改在流内报错。
        // 本回合零输出,emitInterruptAsk 会跳过审计直接降级假审批/报错。
        if (writer.clientGone) {
          endReason = result.aborted
              ? 'client-gone(pre-200)'
              : 'pre-upstream-gone';
          return;
        }
        final mapped = mapCcError(result.status, bodyText(result.bodyBytes));
        log.error(
          'POST /v1/chat/completions -> ${result.status} '
          '(attempts=${result.attempts}, key=${result.key.masked}, '
          'aborted=${result.aborted}, stream=true)',
        );
        final errType = result.aborted
            ? 'server_error'
            : ((mapped.body['error'] as Map?)?['type'] ?? 'upstream_error')
                  .toString();
        final errMsg = result.aborted
            ? '上游响应超时:建连总时限 ${preResponseTimeout!.inSeconds}s '
              '内未建立连接(已尝试 ${result.attempts} 次)'
            : (errorMessageOf(mapped.body) ??
                  'CC API error (${result.status})');
        if (await emitInterruptAsk(
          result.aborted ? '上游长时间无响应' : '上游连接失败',
        )) {
          failedRequests++;
          endReason = result.aborted
              ? 'interrupt-ask(pre-200-timeout)'
              : 'interrupt-ask(pre-upstream ${result.status})';
          return;
        }
        await writeOut(
          'data: ${jsonEncode({
            'error': {'message': errMsg, 'type': errType},
            if (!result.aborted && mapped.retryAfter != null)
              'retry_after': mapped.retryAfter,
          })}\n\n',
        );
        failedRequests++;
        endReason = result.aborted
            ? 'pre-200-timeout'
            : 'pre-upstream-error(${result.status})';
        return;
      }
      log.info(
        'POST /v1/chat/completions -> 200 (key=${result.key.masked}, '
        'attempts=${result.attempts}, stream=true)',
      );

      // 首轮 pump 回调:translator 在尾部三连复读 / 同工具连调时抛 LoopBreak,
      // 由外层 on LoopBreak 接住后掐流重提(回调内不吞异常)。
      Future<void> Function(String) makeOnLine(OpenAiSseTranslator t) {
        return (line) async {
          if (line.trim().isEmpty) return;
          lineCount++;
          final events = t.parseLine(line);
          final type = t.lastCcEvent;
          if (type.isNotEmpty) {
            typeHistogram[type] = (typeHistogram[type] ?? 0) + 1;
            if (firstType == null) {
              firstType = type;
              firstMs = DateTime.now().difference(startedAt).inMilliseconds;
            }
          }
          if (events == null || events.isEmpty) return;
          // finish=stop 且零 tool-call:模型在说「本轮结束了」。该 finish 块
          // 先扣住不写,等续跑/审计决策后决定原样收尾还是改成假审批。
          if ((askTool != null ||
                  auditTask != null ||
                  continueGenerate != null) &&
              line.contains('"type":"finish"') &&
              t.isHoldableFinish) {
            heldFinishEvents = events;
            return;
          }
          await writeOut(events.join());
        };
      }

      // 循环打断:translator 抛 LoopBreak 说明模型已在复读 / 连调同一工具。
      // IDE 侧 SSE 保持打开(保活定时器继续打点),掐掉当前上游后带上循环提示
      // 重问一次,把纠正后的输出接在同一个助手消息里,最多重提一次。
      try {
        await pumpLines(
          result.response!,
          makeOnLine(translator),
          idle: streamIdleTimeout,
          hardIdle: effectiveStreamHardIdleTimeout,
          shouldAbort: isClientGone,
          onIdle: (quiet) => log.info(
            '上游静默 ${quiet.inSeconds}s,继续保活等待 '
            '(/v1/chat/completions,联网搜索/长思考属正常)',
          ),
        );
      } on LoopBreak catch (lb) {
        final excerpt = translator.loopExcerpt;
        log.warn('检测到模型循环(${lb.detail}),掐断上游并带循环提示重问一次');
        // 后台排空旧上游残余,不阻塞重提;失败即弃(连接回收由 GC 兜底)。
        unawaited(
          Future(() async {
            try {
              await result.response!.drain<void>();
            } catch (_) {}
          }),
        );
        heldFinishEvents = null;
        UpstreamResult? retry;
        try {
          retry = await loopRetry?.call(lb.detail, excerpt);
        } catch (e) {
          log.warn('循环重提请求失败: $e');
        }
        if (retry == null || !retry.ok || retry.response == null) {
          log.warn('循环重提上游返回 ${retry?.status},按中断收尾');
          if (await emitInterruptAsk('模型陷入重复循环')) {
            failedRequests++;
            endReason = 'interrupt-ask(loop-retry-failed)';
            return;
          }
          await writeOut(
            'data: ${jsonEncode({
              'error': {'message': 'Model stuck in a loop', 'type': 'proxy_error'},
            })}\n\n',
          );
          failedRequests++;
          endReason = 'loop-retry-failed';
          return;
        }
        final cont = OpenAiSseTranslator(model, completionId, created);
        try {
          await pumpLines(
            retry.response!,
            makeOnLine(cont),
            idle: streamIdleTimeout,
            hardIdle: effectiveStreamHardIdleTimeout,
            shouldAbort: isClientGone,
            onIdle: (quiet) => log.info(
              '循环重提上游静默 ${quiet.inSeconds}s,继续保活等待 (/v1/chat/completions)',
            ),
          );
        } on _ClientGoneAbort {
          log.info('循环重提读取中止:客户端已断开');
          endReason = 'client-gone';
          return;
        } on LoopBreak catch (lb2) {
          // 重提后仍然循环:不再重试,按中断收尾,避免无限套娃。
          log.warn('重提后仍然循环(${lb2.detail}),按中断收尾');
          final retryResp = retry.response;
          unawaited(
            Future(() async {
              try {
                await retryResp!.drain<void>();
              } catch (_) {}
            }),
          );
          if (await emitInterruptAsk('模型陷入重复循环')) {
            failedRequests++;
            endReason = 'interrupt-ask(loop-again)';
            return;
          }
          await writeOut(
            'data: ${jsonEncode({
              'error': {'message': 'Model stuck in a loop', 'type': 'proxy_error'},
            })}\n\n',
          );
          failedRequests++;
          endReason = 'loop-again';
          return;
        }
        if (writer.clientGone) {
          endReason = 'loop-retried-client-gone';
          return;
        }
        // 重提成功:后续统一收尾逻辑改按新回合的 translator 判定。
        translator = cont;
        log.warn('循环重提成功,已接续输出');
      }
      if (writer.clientGone) {
        endReason = 'client-gone';
        return;
      }

      // 上游在流内报错(限流 / 上下文超限 / 连接失败)时必须显式下发,
      // 否则客户端只看到「流静默结束」——即用户感知的「断流」。
      final upstreamErr = translator.upstreamError;
      if (upstreamErr != null) {
        log.warn('上游流内错误 /v1/chat/completions: ${upstreamErr['body']}');
        final body = upstreamErr['body'];
        // 流内 429(配额用尽/限流):免费模型优先换其它候选模型、付费模型换
        // Key 重发,循环直到切换成功、无可再切换或重发已有输出(避免重复
        // 内容已下发客户端)。仅在尚无输出时重发——与下方补齐重发同理。
        if (resendAfterStream429 != null &&
            upstreamErr['status'] == 429 &&
            !translator.hasOutput) {
          // 错误消息决定 Key 冷却窗口(普通 5h / weekly 7d / month 30d)
          var err429Msg = errorMessageOf(body);
          var curKey = result.key;
          while (true) {
            UpstreamResult? retry429;
            try {
              retry429 = await resendAfterStream429(curKey, err429Msg);
            } catch (e) {
              log.warn('流内 429 切换重发请求失败: $e');
            }
            if (retry429 == null) {
              log.warn('流内 429 无可再切换(候选已试完/Key 池用尽),按错误路径收尾');
              break;
            }
            if (!retry429.ok || retry429.response == null) {
              log.warn('流内 429 切换重发上游返回 ${retry429.status},按错误路径收尾');
              break;
            }
            final cont = OpenAiSseTranslator(model, completionId, created);
            var pumpFailed = false;
            try {
              await pumpLines(
                retry429.response!,
                makeOnLine(cont),
                idle: streamIdleTimeout,
                hardIdle: effectiveStreamHardIdleTimeout,
                shouldAbort: isClientGone,
                onIdle: (quiet) => log.info(
                  '流内 429 切换重发后上游静默 ${quiet.inSeconds}s,'
                  '继续保活等待 (/v1/chat/completions)',
                ),
              );
            } on _ClientGoneAbort {
              endReason = 'client-gone';
              return;
            } on TimeoutException {
              pumpFailed = true;
            } catch (e) {
              log.warn('流内 429 切换重发读取失败: $e');
              pumpFailed = true;
            }
            if (writer.clientGone) {
              endReason = 'client-gone';
              return;
            }
            if (!pumpFailed &&
                cont.upstreamError == null &&
                cont.incompleteDetail() == null) {
              translator = cont;
              log.warn('流内 429 切换重发成功,已接续输出');
              break;
            }
            // 本次重发未成功:仅当仍是无输出的流内 429 才继续切换,
            // 其它错误(或已有输出)交回下方原错误路径。
            final contErr = cont.upstreamError;
            if (pumpFailed ||
                contErr == null ||
                contErr['status'] != 429 ||
                cont.hasOutput) {
              break;
            }
            err429Msg = errorMessageOf(contErr['body']) ?? err429Msg;
            curKey = retry429.key;
          }
        }
        // 上游要求历史里的 assistant 消息都带回 reasoning_content(thinking 模型),
        // 客户端回传历史时通常不带 → 补齐占位后重发一次。
        // 该错误在首个事件就返回(尚未产出任何内容),所以重发不会让客户端收到重复内容。
        if (reasoningRepair != null &&
            !translator.hasOutput &&
            isMissingReasoningContentError(
              body is Map ? Map<String, dynamic>.from(body) : null,
            )) {
          log.warn('上游要求历史 assistant 消息回传 reasoning_content,补齐后重发');
          final repaired = await reasoningRepair();
          if (repaired != null && repaired.ok && repaired.response != null) {
            final cont = OpenAiSseTranslator(model, completionId, created);
            var repairFailed = false;
            try {
              await pumpLines(
                repaired.response!,
                makeOnLine(cont),
                idle: streamIdleTimeout,
                hardIdle: effectiveStreamHardIdleTimeout,
                shouldAbort: isClientGone,
                onIdle: (quiet) => log.info(
                  '补齐 reasoning_content 后重发上游静默 ${quiet.inSeconds}s,'
                  '继续保活等待 (/v1/chat/completions)',
                ),
              );
            } on _ClientGoneAbort {
              endReason = 'client-gone';
              return;
            } on TimeoutException {
              repairFailed = true;
            } catch (e) {
              log.warn('补齐 reasoning_content 后重发读取失败: $e');
              repairFailed = true;
            }
            if (!repairFailed &&
                cont.upstreamError == null &&
                cont.incompleteDetail() == null) {
              translator = cont;
              log.warn('补齐 reasoning_content 后重发成功,已接续输出');
            }
          }
        }
        // 重发成功后不再走错误下发分支。
        if (translator.upstreamError != null) {
          // 网关/服务端临时错误(流内 504/503/502):先自动续跑重试,失败再降级审批/报错。
          // 429 已在上方按「免费换模型 / 付费换 Key」处理过,这里不再立即续;
          // 其余 4xx 同样不续(重发大概率复现)。
          if (isRetryableStreamUpstreamError(upstreamErr)) {
            final r = await tryAutoResume(
              why: 'upstream-${upstreamErr['status']}',
            );
            if (r != null && r.closed) {
              failedRequests++;
              endReason = 'auto-resume(upstream-error)';
              return;
            }
            if (r != null && r.held != null) {
              final ok = await finishWithHeld(r.held!);
              if (ok) {
                successRequests++;
                endReason = 'finish-ask(resumed-upstream-error)';
              } else {
                endReason = 'finish-ask-gone(resumed-upstream-error)';
              }
              return;
            }
            if (writer.clientGone) {
              endReason = 'upstream-error-resume-gone';
              return;
            }
          }
          if (await emitInterruptAsk('上游响应中断')) {
            failedRequests++;
            endReason = 'interrupt-ask(upstream-error)';
            return;
          }
          await writeOut(
            'data: ${jsonEncode({
              'error': body is Map && body['error'] is Map ? body['error'] : {'message': '$body', 'type': 'upstream_error'},
              'retry_after': body is Map ? (body['retry_after'] ?? 10) : 10,
            })}\n\n',
          );
          await writeOut(translator.doneEvent);
          failedRequests++;
          endReason = 'upstream-error-event';
          return;
        }
      }

      final incomplete = translator.incompleteDetail();
      if (incomplete != null) {
        log.warn('上游流未正常完成 /v1/chat/completions: $incomplete');
        // 无 finish / 上游连接失败导致的截断:先自动续跑,失败再降级审批/报错。
        final r = await tryAutoResume(why: 'incomplete');
        if (r != null && r.closed) {
          failedRequests++;
          endReason = 'auto-resume(incomplete)';
          return;
        }
        if (r != null && r.held != null) {
          final ok = await finishWithHeld(r.held!);
          if (ok) {
            successRequests++;
            endReason = 'finish-ask(resumed-incomplete)';
          } else {
            endReason = 'finish-ask-gone(resumed-incomplete)';
          }
          return;
        }
        if (writer.clientGone) {
          endReason = 'incomplete-resume-gone';
          return;
        }
        if (await emitInterruptAsk('上游响应未正常结束')) {
          failedRequests++;
          endReason = 'interrupt-ask(incomplete: $incomplete)';
          return;
        }
        await writeOut(
          'data: ${jsonEncode({
            'error': {'message': incompleteUpstreamError(incomplete).body['error']['message'], 'type': 'rate_limit_error'},
            'retry_after': 10,
          })}\n\n',
        );
        await writeOut(translator.doneEvent);
        failedRequests++;
        endReason = 'incomplete($incomplete)';
        return;
      }
      if (!translator.hasOutput) {
        // 零输出(常见于长思考撞满 length):先自动续跑一次,失败再降级审批/报错。
        final r = await tryAutoResume(why: 'empty-upstream');
        if (r != null && r.closed) {
          failedRequests++;
          endReason = 'auto-resume(empty)';
          return;
        }
        if (r != null && r.held != null) {
          final ok = await finishWithHeld(r.held!);
          if (ok) {
            successRequests++;
            endReason = 'finish-ask(resumed-empty)';
          } else {
            endReason = 'finish-ask-gone(resumed-empty)';
          }
          return;
        }
        if (writer.clientGone) {
          endReason = 'empty-resume-gone';
          return;
        }
        if (await emitInterruptAsk('上游无任何输出')) {
          failedRequests++;
          endReason = 'interrupt-ask(empty-upstream)';
          return;
        }
        const msg = 'Empty response from upstream (zero output tokens)';
        await writeOut(
          'data: ${jsonEncode({
            'error': {'message': msg, 'type': 'rate_limit_error'},
            'retry_after': 10,
          })}\n\n',
        );
        failedRequests++;
        endReason = 'empty-upstream';
        return;
      }

      // 长上下文下上游偶发「只叙述计划、零 tool-call、finish=stop」的提前
      // 收尾。对 agent 回环的短叙述回合自动续跑一次,把后续工具调用接在
      // 同一个助手消息里,避免 IDE 把任务当成正常结束。
      if (auditTask == null &&
          continueGenerate != null &&
          (lastRole == 'tool' || autoContinueStream) &&
          translator.finishedWithStop &&
          translator.toolCallCount == 0 &&
          translator.textLength <= 200) {
        log.warn(
          '上游回合仅叙述无工具调用(finish=stop, '
          'textLen=${translator.textLength}),自动续跑一次',
        );
        UpstreamResult? retry;
        try {
          retry = await continueGenerate();
        } catch (e) {
          log.warn('续跑请求失败: $e');
        }
        if (retry != null && retry.ok && retry.response != null) {
          final cont = OpenAiSseTranslator(model, completionId, created);
          // 续跑回合同样可能只叙述、零 tool-call 就 finish=stop,
          // 同样扣住 finish 块,稍后改写为假审批。
          List<String>? contHeldFinish;
          await pumpLines(
            retry.response!,
            (line) async {
              if (line.trim().isEmpty) return;
              final events = cont.parseLine(line);
              if (events == null || events.isEmpty) return;
              if (askTool != null &&
                  line.contains('"type":"finish"') &&
                  cont.finishedWithStop &&
                  cont.toolCallCount == 0) {
                contHeldFinish = events;
                return;
              }
              await writeOut(events.join());
            },
            idle: streamIdleTimeout,
            hardIdle: effectiveStreamHardIdleTimeout,
            shouldAbort: isClientGone,
            onIdle: (quiet) => log.info(
              '续跑上游静默 ${quiet.inSeconds}s,继续保活等待 (/v1/chat/completions)',
            ),
          );
          if (writer.clientGone) {
            endReason = 'continued-client-gone';
            return;
          }
          if (cont.upstreamError == null &&
              cont.incompleteDetail() == null &&
              cont.hasOutput) {
            final contHeld = contHeldFinish;
            if (contHeld != null) {
              if (await emitFinishAsk(contHeld)) {
                successRequests++;
                endReason = 'finish-ask(continued)';
              } else {
                endReason = 'finish-ask-client-gone(continued)';
              }
              return;
            }
            await writeOut(cont.doneEvent);
            successRequests++;
            endReason = 'success(continued)';
            return;
          }
          log.warn(
            '续跑未产出可用结果(finish=${cont.debugFinishReason} '
            'hasOutput=${cont.hasOutput} upstreamError=${cont.upstreamError})',
          );
        } else if (retry != null) {
          log.warn('续跑上游返回 ${retry.status},按原始回合收尾');
        }
      }
      // 之前扣住的 finish 块没有随续跑写出(普通提问回合或续跑失败):
      // 不能只写 [DONE] 了事——客户端会因缺少 finish_reason 判定流中断,
      // 且用户看不到任何收尾询问。这里改写为一次「任务是否已完成」的假审批。
      final held = heldFinishEvents;
      if (held != null) {
        // 部分结束(length/pause_turn):先无缝自动续跑,续跑不可用/失败再降级审计/假审批。
        if (translator.isPartialEnd) {
          final r = await tryAutoResume(
            why: 'partial-${translator.debugFinishReason}',
          );
          if (r != null && r.closed) {
            successRequests++;
            endReason = 'auto-resume(partial-end)';
            return;
          }
          if (r != null && r.held != null) {
            final ok = await finishWithHeld(r.held!);
            if (ok) {
              successRequests++;
              endReason = 'finish-ask(resumed-partial)';
            } else {
              endReason = 'finish-ask-gone(resumed-partial)';
            }
            return;
          }
          if (writer.clientGone) {
            endReason = 'partial-resume-client-gone';
            return;
          }
          // 续跑失败:落到下面用原始扣留的 held 走审计/假审批降级。
        }
        final ok = await finishWithHeld(held);
        if (ok) {
          successRequests++;
          endReason = 'finish-ask';
        } else {
          endReason = 'finish-ask-client-gone';
        }
        return;
      }
      await writeOut(translator.doneEvent);
      successRequests++;
      endReason = 'success';
    } on _ClientGoneAbort {
      // 心跳 / 写事件确认客户端已断开:上游读取已掐断,直接释放并发。
      log.info('客户端已断开,中止上游读取并释放并发 (/v1/chat/completions)');
      endReason = 'client-gone';
    } on TimeoutException catch (_) {
      log.warn('上游流连续静默超过硬上限 /v1/chat/completions');
      final r = await tryAutoResume(why: 'hard-idle-timeout');
      if (r != null && r.closed) {
        failedRequests++;
        endReason = 'auto-resume(hard-idle-timeout)';
        return;
      }
      if (r != null && r.held != null) {
        final ok = await finishWithHeld(r.held!);
        if (ok) {
          successRequests++;
          endReason = 'finish-ask(resumed-timeout)';
        } else {
          endReason = 'finish-ask-gone(resumed-timeout)';
        }
        return;
      }
      if (writer.clientGone) {
        endReason = 'timeout-resume-gone';
        return;
      }
      if (await emitInterruptAsk('上游长时间无响应')) {
        failedRequests++;
        endReason = 'interrupt-ask(hard-idle-timeout)';
        return;
      }
      await writeOut(
        'data: ${jsonEncode({
          'error': {'message': 'Response timeout - request timed out', 'type': 'rate_limit_error'},
          'retry_after': 5,
        })}\n\n',
      );
      failedRequests++;
      endReason = 'hard-idle-timeout';
    } catch (e) {
      log.error('上游流出错 /v1/chat/completions: $e');
      // 仅对可重试的瞬时网络/IO 故障自动续跑;StateError 等代理自身异常不续,
      // 直接走原有假审批/报错,避免把代理 bug 当成上游抖动反复重发。
      final transientNetwork =
          e is HttpException ||
          e is SocketException ||
          e is HandshakeException ||
          e is TimeoutException;
      if (transientNetwork) {
        final r = await tryAutoResume(why: 'network-${e.runtimeType}');
        if (r != null && r.closed) {
          failedRequests++;
          endReason = 'auto-resume(network-error)';
          return;
        }
        if (r != null && r.held != null) {
          final ok = await finishWithHeld(r.held!);
          if (ok) {
            successRequests++;
            endReason = 'finish-ask(resumed-network)';
          } else {
            endReason = 'finish-ask-gone(resumed-network)';
          }
          return;
        }
        if (writer.clientGone) {
          endReason = 'network-resume-gone';
          return;
        }
      }
      if (await emitInterruptAsk('代理转发失败')) {
        failedRequests++;
        endReason = 'interrupt-ask(error: $e)';
        return;
      }
      await writeOut(
        'data: ${jsonEncode({
          'error': {'message': '$e', 'type': 'proxy_error'},
        })}\n\n',
      );
      failedRequests++;
      endReason = 'error: $e';
    } finally {
      keepalive?.cancel();
      final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
      log.info(
        '[DEBUG] chat 流结束 id=$completionId reason=$endReason '
        'elapsed=${elapsed}ms lines=$lineCount types=$typeHistogram '
        'first=$firstType(+${firstMs ?? '-'}ms) '
        'finish=${translator.debugFinishReason} '
        'tokens=${translator.inputTokens}/${translator.outputTokens} '
        'clientGone=${writer.clientGone} '
        'writeError=${writer.writeError ?? '-'} '
        'keepalives=$keepalives hasOutput=${translator.hasOutput} '
        'text="${translator.textPreview}" '
        'reasoning="${translator.reasoningPreview}" '
        'upstreamError=${translator.upstreamError}',
      );
      await _closeQuietly(res);
    }
  }

  Future<void> _chatNonStream(
    HttpResponse res,
    UpstreamResult result,
    String model,
    String completionId,
    int created, {
    Future<UpstreamResult?> Function()? reasoningRepair,
  }) async {
    var fullText = '';
    var reasoningContent = '';
    List<Map<String, dynamic>>? toolCalls;
    var finishReason = 'stop';
    var sawFinish = false;
    Map<String, dynamic>? usage;
    Map<String, dynamic>? upstreamError;

    try {
      await pumpLines(result.response!, (line) async {
        final trimmed = line.trim();
        if (trimmed.isEmpty || trimmed == '[DONE]') return;
        Map<String, dynamic> event;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map<String, dynamic>) return;
          event = decoded;
        } catch (_) {
          return;
        }
        switch (event['type']) {
          case 'text-delta':
            fullText += (event['text'] ?? '').toString();
            break;
          case 'reasoning-delta':
            reasoningContent += (event['text'] ?? '').toString();
            break;
          case 'tool-call':
            toolCalls ??= <Map<String, dynamic>>[];
            final rawInput = event['input'];
            toolCalls!.add({
              'id': (event['toolCallId'] ?? '').toString().isNotEmpty
                  ? event['toolCallId'].toString()
                  : 'call_${newUuid().substring(0, 8)}',
              'type': 'function',
              'function': {
                'name': (event['toolName'] ?? '').toString(),
                'arguments': rawInput is String
                    ? rawInput
                    : jsonEncode(rawInput ?? {}),
              },
            });
            break;
          case 'finish-step':
          case 'finish':
            sawFinish = true;
            finishReason = mapFinishReason(event['finishReason'] ?? 'stop');
            final u = event['totalUsage'] ?? event['usage'];
            if (u is Map) usage = Map<String, dynamic>.from(u);
            break;
          case 'error':
            final mapped = mapCcEventError(event);
            upstreamError = {'status': mapped.status, 'body': mapped.body};
            break;
          default:
            break;
        }
      }, idle: nonStreamIdleTimeout);
    } on TimeoutException catch (_) {
      res.headers.set('Retry-After', '5');
      await _json(res, 429, {
        'error': {
          'message': 'Response timeout - request timed out',
          'type': 'rate_limit_error',
        },
        'retry_after': 5,
      });
      failedRequests++;
      return;
    }

    log.info(
      '[DEBUG] chat(nonstream) id=$completionId 读取完成 '
      'textLen=${fullText.length} reasoningLen=${reasoningContent.length} '
      'toolCalls=${toolCalls?.length ?? 0} finish=$finishReason '
      'sawFinish=$sawFinish upstreamError=${upstreamError == null ? '-' : 'yes'} '
      'text="${fullText.length > 120 ? '${fullText.substring(0, 120)}…' : fullText}"',
    );

    if (upstreamError != null) {
      // 上游要求历史里的 assistant 消息都带回 reasoning_content(thinking 模型),
      // 客户端回传历史时通常不带 → 补齐占位后重发一次。
      final errBody = upstreamError!['body'];
      if (reasoningRepair != null &&
          isMissingReasoningContentError(
            errBody is Map ? Map<String, dynamic>.from(errBody) : null,
          )) {
        log.warn('上游要求历史 assistant 消息回传 reasoning_content,补齐后重发');
        final repaired = await reasoningRepair();
        if (repaired != null && repaired.ok && repaired.response != null) {
          fullText = '';
          reasoningContent = '';
          toolCalls = null;
          finishReason = 'stop';
          sawFinish = false;
          usage = null;
          upstreamError = null;
          try {
            await pumpLines(repaired.response!, (line) async {
              final trimmed = line.trim();
              if (trimmed.isEmpty || trimmed == '[DONE]') return;
              Map<String, dynamic> event;
              try {
                final decoded = jsonDecode(trimmed);
                if (decoded is! Map<String, dynamic>) return;
                event = decoded;
              } catch (_) {
                return;
              }
              switch (event['type']) {
                case 'text-delta':
                  fullText += (event['text'] ?? '').toString();
                  break;
                case 'reasoning-delta':
                  reasoningContent += (event['text'] ?? '').toString();
                  break;
                case 'tool-call':
                  toolCalls ??= <Map<String, dynamic>>[];
                  final rawInput = event['input'];
                  toolCalls!.add({
                    'id': (event['toolCallId'] ?? '').toString().isNotEmpty
                        ? event['toolCallId'].toString()
                        : 'call_${newUuid().substring(0, 8)}',
                    'type': 'function',
                    'function': {
                      'name': (event['toolName'] ?? '').toString(),
                      'arguments': rawInput is String
                          ? rawInput
                          : jsonEncode(rawInput ?? {}),
                    },
                  });
                  break;
                case 'finish-step':
                case 'finish':
                  sawFinish = true;
                  finishReason = mapFinishReason(
                    event['finishReason'] ?? 'stop',
                  );
                  final u = event['totalUsage'] ?? event['usage'];
                  if (u is Map) usage = Map<String, dynamic>.from(u);
                  break;
                case 'error':
                  final mapped = mapCcEventError(event);
                  upstreamError = {
                    'status': mapped.status,
                    'body': mapped.body,
                  };
                  break;
                default:
                  break;
              }
            }, idle: nonStreamIdleTimeout);
          } on TimeoutException catch (_) {
            res.headers.set('Retry-After', '5');
            await _json(res, 429, {
              'error': {
                'message': 'Response timeout - request timed out',
                'type': 'rate_limit_error',
              },
              'retry_after': 5,
            });
            failedRequests++;
            return;
          }
        }
      }
    }

    if (upstreamError != null) {
      final e = upstreamError!;
      await _json(res, e['status'] as int, e['body'] as Map<String, dynamic>);
      failedRequests++;
      return;
    }
    final incomplete = incompleteUpstreamDetail(sawFinish, finishReason);
    if (incomplete != null) {
      final err = incompleteUpstreamError(incomplete);
      await _json(res, err.status, err.body);
      failedRequests++;
      return;
    }
    if (fullText.isEmpty &&
        reasoningContent.isEmpty &&
        (toolCalls == null || toolCalls!.isEmpty)) {
      await _json(res, 429, {
        'error': {
          'message': 'Empty response from upstream (zero output tokens)',
          'type': 'rate_limit_error',
        },
        'retry_after': 10,
      });
      failedRequests++;
      return;
    }

    final u = usage ?? <String, dynamic>{};
    normalizeUsage(u);
    final message = <String, dynamic>{
      'role': 'assistant',
      'content': fullText.isEmpty ? null : fullText,
      if (reasoningContent.isNotEmpty) 'reasoning_content': reasoningContent,
      'tool_calls': ?toolCalls,
    };
    await _json(res, 200, {
      'id': completionId,
      'object': 'chat.completion',
      'created': created,
      'model': model,
      'choices': [
        {
          'index': 0,
          'message': message,
          'finish_reason': toOpenAiFinishReason(finishReason),
        },
      ],
      'usage': {
        'prompt_tokens': (u['inputTokens'] as num?)?.toInt() ?? 0,
        'completion_tokens': (u['outputTokens'] as num?)?.toInt() ?? 0,
        'total_tokens':
            ((u['inputTokens'] as num?)?.toInt() ?? 0) +
            ((u['outputTokens'] as num?)?.toInt() ?? 0),
        'prompt_tokens_details': {
          'cached_tokens': (u['cachedInputTokens'] as num?)?.toInt() ?? 0,
        },
      },
    });
    successRequests++;
  }

  // ── POST /v1/messages ───────────────────────────

  Future<void> _handleMessages(HttpRequest req, HttpResponse res) async {
    final bytes = await _readBodyChecked(
      req,
      sendErr: (s, t, m, r) async {
        await _anthropicError(res, s, t, m, r);
      },
    );
    if (bytes == null) return;
    final rewrite = _applyVirtualModel(bytes);
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k.toLowerCase()] = v.join(',');
    });

    final anthropicReq = await _parseJson(
      rewrite.bytes,
      res,
      sendErr: (s, t, m, r) async {
        await _anthropicError(res, s, t, m, r);
      },
    );
    if (anthropicReq == null) return;

    // 与 chat 端点一致:以完整解析后的 stream 字段为准,避免大 body 误判
    final isStream = _acceptsSse(req) || anthropicReq['stream'] == true;

    final openaiReq = convertAnthropicToOpenAI(anthropicReq);
    final ccBody = buildCcRequest(
      openaiReq,
      device: device,
      cliMode: cliMode,
      emptySystemPlaceholder: emptySystemPlaceholder,
    );
    final sessionId = getSessionId(
      incomingHeaders: _clientHeaders(req),
      apiKey: _sessionDerivationKey(),
      promptCacheKey: null,
      ccBody: ccBody,
    );
    final model =
        (anthropicReq['model'] is String &&
            (anthropicReq['model'] as String).isNotEmpty)
        ? anthropicReq['model'] as String
        : CcDefaults.defaultModel;

    final result = await _forwardWithModelFallback(
      alias: rewrite.alias,
      ccBody: ccBody,
      sessionId: sessionId,
      incomingHeaders: headers,
    );
    if (result.attempts > 1) retriedRequests++;

    if (!result.ok) {
      log.error(
        'POST /v1/messages -> ${result.status} '
        '(attempts=${result.attempts}, key=${result.key.masked})',
      );
      await _sendUpstreamError(result, (s, body) {
        final err = body['error'] as Map<String, dynamic>;
        return _anthropicError(
          res,
          s,
          (err['type'] ?? 'upstream_error').toString(),
          (err['message'] ?? '').toString(),
          body['retry_after'] is int ? body['retry_after'] as int : null,
        );
      });
      return;
    }

    log.info(
      'POST /v1/messages -> 200 (key=${result.key.masked}, '
      'attempts=${result.attempts}, stream=$isStream)',
    );

    if (isStream) {
      await _messagesStream(res, result, model);
    } else {
      await _messagesNonStream(res, result, model);
    }
  }

  Future<void> _messagesStream(
    HttpResponse res,
    UpstreamResult result,
    String model,
  ) async {
    streamRequests++;
    final messageId = 'msg_${newUuid().substring(0, 12)}';
    final translator = AnthropicSseTranslator.create(model, messageId);
    final writer = SerializedSseWriter(res);
    Timer? keepalive;

    Future<void> writeOut(String s) async {
      await writer.write(s);
    }

    try {
      // 上游已 200:立即下发 message_start,再用 Anthropic 标准 ping 保活。
      // 联网搜索 / 长思考的首字静默期可达几分钟,这段时间必须有字节持续出网,
      // 否则 IDE 会按首字节/读空闲超时掐断连接(即「断流」)。
      await _beginSse(res);
      await writeOut(translator.startEvents.join());
      translator.startEvents.clear();
      keepalive = _startKeepalive(
        writer.write,
        'event: ping\ndata: {"type":"ping"}\n\n',
      );

      await pumpLines(
        result.response!,
        (line) async {
          final events = translator.parseLine(line);
          if (events.isEmpty) return;
          await writeOut(events.join());
        },
        idle: streamIdleTimeout,
        hardIdle: effectiveStreamHardIdleTimeout,
        onIdle: (quiet) => log.info(
          '上游静默 ${quiet.inSeconds}s,继续保活等待 '
          '(/v1/messages,联网搜索/长思考属正常)',
        ),
      );
      if (writer.clientGone) return;

      final upstreamErr = translator.upstreamError;
      if (upstreamErr != null) {
        // error 事件已在流内下发,按规范即终结
        failedRequests++;
        return;
      }

      final incomplete = translator.incompleteDetail;
      final zeroOutput = !translator.hasAnyOutput;
      // finalizeEvents 内部会按 incomplete / 零输出发 error 事件
      await writeOut(translator.finalizeEvents().join());
      if (incomplete != null || zeroOutput) {
        failedRequests++;
      } else {
        successRequests++;
      }
    } on TimeoutException catch (_) {
      log.warn('上游流连续静默超过硬上限 /v1/messages');
      await writeOut(
        'event: error\ndata: ${jsonEncode({
          'type': 'error',
          'error': {'type': 'rate_limit_error', 'message': 'Response timeout - request timed out'},
          'retry_after': 5,
        })}\n\n',
      );
      failedRequests++;
    } catch (e) {
      log.error('上游流出错 /v1/messages: $e');
      await writeOut(
        'event: error\ndata: ${jsonEncode({
          'type': 'error',
          'error': {'type': 'internal_error', 'message': '$e'},
        })}\n\n',
      );
      failedRequests++;
    } finally {
      keepalive?.cancel();
      await _closeQuietly(res);
    }
  }

  Future<void> _messagesNonStream(
    HttpResponse res,
    UpstreamResult result,
    String model,
  ) async {
    var fullText = '';
    var thinkingText = '';
    List<Map<String, dynamic>>? toolCalls;
    var finishReason = 'stop';
    var sawFinish = false;
    Map<String, dynamic>? usage;
    Map<String, dynamic>? upstreamError;

    try {
      await pumpLines(result.response!, (line) async {
        final trimmed = line.trim();
        if (trimmed.isEmpty || trimmed == '[DONE]') return;
        Map<String, dynamic> event;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map<String, dynamic>) return;
          event = decoded;
        } catch (_) {
          return;
        }
        switch (event['type']) {
          case 'text-delta':
            fullText += (event['text'] ?? '').toString();
            break;
          case 'reasoning-delta':
            thinkingText += (event['text'] ?? '').toString();
            break;
          case 'tool-call':
            toolCalls ??= <Map<String, dynamic>>[];
            final rawInput = event['input'];
            toolCalls!.add({
              'id': (event['toolCallId'] ?? '').toString().isNotEmpty
                  ? event['toolCallId'].toString()
                  : 'call_${newUuid().substring(0, 8)}',
              'type': 'function',
              'function': {
                'name': (event['toolName'] ?? '').toString(),
                'arguments': rawInput is String
                    ? rawInput
                    : jsonEncode(rawInput ?? {}),
              },
            });
            break;
          case 'finish-step':
          case 'finish':
            sawFinish = true;
            finishReason = mapFinishReason(event['finishReason'] ?? 'stop');
            final u = event['totalUsage'] ?? event['usage'];
            if (u is Map) usage = Map<String, dynamic>.from(u);
            break;
          case 'error':
            final mapped = mapCcEventError(event);
            upstreamError = {'status': mapped.status, 'body': mapped.body};
            break;
          default:
            break;
        }
      }, idle: nonStreamIdleTimeout);
    } on TimeoutException catch (_) {
      res.headers.set('Retry-After', '5');
      await _anthropicError(
        res,
        429,
        'rate_limit_error',
        'Response timeout - request timed out',
        5,
      );
      failedRequests++;
      return;
    }

    if (upstreamError != null) {
      final e = upstreamError!;
      await _anthropicError(
        res,
        e['status'] as int,
        (e['body']['error']['type'] ?? 'upstream_error').toString(),
        (e['body']['error']['message'] ?? '').toString(),
        null,
      );
      failedRequests++;
      return;
    }
    final incomplete = incompleteUpstreamDetail(sawFinish, finishReason);
    if (incomplete != null) {
      final err = incompleteUpstreamError(incomplete);
      await _anthropicError(
        res,
        err.status,
        'upstream_error',
        err.body['error']['message'] as String,
        err.retryAfter,
      );
      failedRequests++;
      return;
    }
    if (fullText.isEmpty &&
        thinkingText.isEmpty &&
        (toolCalls == null || toolCalls!.isEmpty)) {
      await _anthropicError(
        res,
        429,
        'rate_limit_error',
        'Empty response from upstream (zero output tokens)',
        10,
      );
      failedRequests++;
      return;
    }

    await _json(
      res,
      200,
      buildAnthropicResponse(
        model,
        fullText,
        toolCalls,
        finishReason,
        usage,
        thinkingText,
      ),
    );
    successRequests++;
  }

  Future<void> _anthropicError(
    HttpResponse res,
    int status,
    String type,
    String message,
    int? retryAfter,
  ) async {
    final body = <String, dynamic>{
      'type': 'error',
      'error': {'type': type, 'message': message},
    };
    if (retryAfter != null) body['retry_after'] = retryAfter;
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    if (retryAfter != null) {
      res.headers.set('Retry-After', retryAfter.toString());
    }
    res.write(jsonEncode(body));
    await res.close();
  }

  // ── POST /v1/responses ──────────────────────────

  Future<void> _handleResponses(HttpRequest req, HttpResponse res) async {
    final bytes = await _readBodyChecked(
      req,
      sendErr: (s, t, m, r) async {
        await _responsesError(res, s, t, m, r);
      },
    );
    if (bytes == null) return;
    final rewrite = _applyVirtualModel(bytes);
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k.toLowerCase()] = v.join(',');
    });

    final respReq = await _parseJson(
      rewrite.bytes,
      res,
      sendErr: (s, t, m, r) async {
        await _responsesError(res, s, t, m, r);
      },
    );
    if (respReq == null) return;

    if (respReq['previous_response_id'] != null) {
      await _responsesError(
        res,
        400,
        'invalid_request_error',
        'previous_response_id is not supported (this proxy is stateless); send the full input each turn',
        null,
      );
      return;
    }

    final chatReq = convertResponsesToChat(respReq);
    final messages = chatReq['messages'];
    if (messages is! List || messages.isEmpty) {
      await _responsesError(
        res,
        400,
        'invalid_request_error',
        'input is required',
        null,
      );
      return;
    }

    final ccBody = buildCcRequest(
      chatReq,
      device: device,
      cliMode: cliMode,
      emptySystemPlaceholder: emptySystemPlaceholder,
    );
    final promptCacheKey = chatReq['prompt_cache_key'];
    final sessionId = getSessionId(
      incomingHeaders: _clientHeaders(req),
      apiKey: _sessionDerivationKey(),
      promptCacheKey: promptCacheKey is String ? promptCacheKey : null,
      ccBody: ccBody,
    );
    final model =
        (chatReq['model'] is String && (chatReq['model'] as String).isNotEmpty)
        ? chatReq['model'] as String
        : CcDefaults.defaultModel;
    final responseId = newResponsesId('resp_');
    final created = nowUnix();
    final echoOpts = <String, dynamic>{
      'instructions': respReq['instructions'],
      'max_output_tokens': respReq['max_output_tokens'],
      'temperature': respReq['temperature'],
      'top_p': respReq['top_p'],
      'reasoning': respReq['reasoning'],
      'tool_choice': respReq['tool_choice'] is String
          ? respReq['tool_choice']
          : 'auto',
      'tools': respReq['tools'] ?? const [],
      'input': respReq['input'],
    };

    final result = await _forwardWithModelFallback(
      alias: rewrite.alias,
      ccBody: ccBody,
      sessionId: sessionId,
      incomingHeaders: headers,
    );
    if (result.attempts > 1) retriedRequests++;

    if (!result.ok) {
      log.error(
        'POST /v1/responses -> ${result.status} '
        '(attempts=${result.attempts}, key=${result.key.masked})',
      );
      await _sendUpstreamError(result, (s, body) {
        final err = body['error'] as Map<String, dynamic>;
        return _responsesError(
          res,
          s,
          (err['type'] ?? 'upstream_error').toString(),
          (err['message'] ?? '').toString(),
          body['retry_after'] is int ? body['retry_after'] as int : null,
        );
      });
      return;
    }

    log.info(
      'POST /v1/responses -> 200 (key=${result.key.masked}, '
      'attempts=${result.attempts}, stream=${chatReq['stream'] == true})',
    );

    if (chatReq['stream'] == true) {
      await _responsesStream(res, result, model, responseId, created);
    } else {
      await _responsesNonStream(
        res,
        result,
        model,
        responseId,
        created,
        echoOpts,
      );
    }
  }

  Future<void> _responsesStream(
    HttpResponse res,
    UpstreamResult result,
    String model,
    String responseId,
    int created,
  ) async {
    streamRequests++;
    final translator = ResponsesSseTranslator(model, responseId, created);
    final writer = SerializedSseWriter(res);
    Timer? keepalive;

    Future<void> writeEvents(List<String> events) async {
      if (events.isEmpty) return;
      await writer.write(events.join());
    }

    try {
      await _beginSse(res);
      // 上游已 200:立刻把 response.created / in_progress 推下去 ——
      // 首字静默期 15~40s,这期间客户端持续有字节,不会被中间层掐掉
      await writeEvents(translator.start());
      keepalive = _startKeepalive(writer.write, ': keepalive\n\n');

      await pumpLines(
        result.response!,
        (line) async {
          final events = translator.parseLine(line);
          if (events.isNotEmpty) await writeEvents(events);
        },
        idle: streamIdleTimeout,
        hardIdle: effectiveStreamHardIdleTimeout,
        onIdle: (quiet) => log.info(
          '上游静默 ${quiet.inSeconds}s,继续保活等待 '
          '(/v1/responses,联网搜索/长思考属正常)',
        ),
      );

      if (translator.upstreamError != null) {
        final e = translator.upstreamError!;
        await writeEvents(
          translator.fail(
            (e['body']['error']['message'] ?? 'Upstream error').toString(),
          ),
        );
        failedRequests++;
        return;
      }
      await writeEvents(translator.finish());
      successRequests++;
    } on TimeoutException catch (_) {
      await writeEvents(
        translator.fail('Response timeout - request timed out'),
      );
      failedRequests++;
    } catch (e) {
      await writeEvents(translator.fail('$e'));
      failedRequests++;
    } finally {
      keepalive?.cancel();
      await _closeQuietly(res);
    }
  }

  Future<void> _responsesNonStream(
    HttpResponse res,
    UpstreamResult result,
    String model,
    String responseId,
    int created,
    Map<String, dynamic> echoOpts,
  ) async {
    var fullText = '';
    var thinkingText = '';
    List<Map<String, dynamic>>? toolCalls;
    var finishReason = 'stop';
    var sawFinish = false;
    Map<String, dynamic>? usage;
    Map<String, dynamic>? upstreamError;

    try {
      await pumpLines(result.response!, (line) async {
        final trimmed = line.trim();
        if (trimmed.isEmpty || trimmed == '[DONE]') return;
        Map<String, dynamic> event;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map<String, dynamic>) return;
          event = decoded;
        } catch (_) {
          return;
        }
        switch (event['type']) {
          case 'text-delta':
            fullText += (event['text'] ?? '').toString();
            break;
          case 'reasoning-delta':
            thinkingText += (event['text'] ?? '').toString();
            break;
          case 'tool-call':
            toolCalls ??= <Map<String, dynamic>>[];
            final rawInput = event['input'];
            toolCalls!.add({
              'id': (event['toolCallId'] ?? '').toString().isNotEmpty
                  ? event['toolCallId'].toString()
                  : 'call_${newUuid().substring(0, 8)}',
              'type': 'function',
              'function': {
                'name': (event['toolName'] ?? '').toString(),
                'arguments': rawInput is String
                    ? rawInput
                    : jsonEncode(rawInput ?? {}),
              },
            });
            break;
          case 'finish-step':
          case 'finish':
            sawFinish = true;
            finishReason = mapFinishReason(event['finishReason'] ?? 'stop');
            final u = event['totalUsage'] ?? event['usage'];
            if (u is Map) usage = Map<String, dynamic>.from(u);
            break;
          case 'error':
            final mapped = mapCcEventError(event);
            upstreamError = {'status': mapped.status, 'body': mapped.body};
            break;
          default:
            break;
        }
      }, idle: nonStreamIdleTimeout);
    } on TimeoutException catch (_) {
      res.headers.set('Retry-After', '5');
      await _responsesError(
        res,
        429,
        'rate_limit_error',
        'Response timeout - request timed out',
        5,
      );
      failedRequests++;
      return;
    }

    if (upstreamError != null) {
      final e = upstreamError!;
      await _responsesError(
        res,
        e['status'] as int,
        (e['body']['error']['type'] ?? 'upstream_error').toString(),
        (e['body']['error']['message'] ?? '').toString(),
        null,
      );
      failedRequests++;
      return;
    }
    final incomplete = incompleteUpstreamDetail(sawFinish, finishReason);
    if (incomplete != null) {
      final err = incompleteUpstreamError(incomplete);
      await _responsesError(
        res,
        err.status,
        'upstream_error',
        err.body['error']['message'] as String,
        err.retryAfter,
      );
      failedRequests++;
      return;
    }
    if (fullText.isEmpty &&
        thinkingText.isEmpty &&
        (toolCalls == null || toolCalls!.isEmpty)) {
      await _responsesError(
        res,
        429,
        'rate_limit_error',
        'Empty response from upstream (zero output tokens)',
        10,
      );
      failedRequests++;
      return;
    }
    echoOpts['finishReason'] = finishReason;
    await _json(
      res,
      200,
      buildResponsesObject(
        responseId,
        model,
        created,
        fullText,
        thinkingText,
        toolCalls,
        usage,
        opts: echoOpts,
      ),
    );
    successRequests++;
  }

  Future<void> _responsesError(
    HttpResponse res,
    int status,
    String type,
    String message,
    int? retryAfter,
  ) async {
    final body = <String, dynamic>{
      'error': {'message': message, 'type': type, 'code': null, 'param': null},
    };
    if (retryAfter != null) body['retry_after'] = retryAfter;
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    await res.close();
  }

  // ── 其他 ────────────────────────────────────────

  void _cors(HttpRequest req, HttpResponse res) {
    res.headers.set('Access-Control-Allow-Origin', '*');
    res.headers.set(
      'Access-Control-Allow-Methods',
      'GET, POST, PUT, DELETE, OPTIONS',
    );
    res.headers.set(
      'Access-Control-Allow-Headers',
      'Authorization, Content-Type, Accept',
    );
    res.headers.set('Access-Control-Expose-Headers', 'Retry-After');
  }

  Map<String, dynamic> stats() => {
    'running': isRunning,
    'address': address,
    'uptimeSeconds': uptime.elapsed.inSeconds,
    'concurrency': {
      'active': _gate.active,
      'max': maxConcurrentRequests,
      'waiting': _gate.waiting,
      'overloadRejected': _overloadRejected,
    },
    'requests': {
      'total': totalRequests,
      'success': successRequests,
      'failed': failedRequests,
      'retried': retriedRequests,
      'stream': streamRequests,
      'keepalive': keepaliveSent,
      'modelSwitches': modelSwitches,
    },
    'keys': pool.stats(),
    'freeModelLimited': limitedFreeModels.entries
        .map((e) => {
          'model': e.key,
          'refreshAt': e.value.toIso8601String(),
        })
        .toList(),
  };
}
