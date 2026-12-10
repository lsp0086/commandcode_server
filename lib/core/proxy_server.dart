import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cc_convert.dart';
import 'cc_envelope.dart';
import 'cc_errors.dart';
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
    this.emptySystemPlaceholder = true,
    this.cliMode = CcDefaults.cliMode,
    Map<String, String>? virtualModels,
  }) : _gate = RequestGate(maxConcurrentRequests.clamp(1, 2000)),
       _maxConcurrentRequests = maxConcurrentRequests.clamp(1, 2000),
       virtualModels = virtualModels ?? <String, String>{};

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

  bool emptySystemPlaceholder;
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

  Future<void> start() async {
    if (_server != null) return;
    _server = await HttpServer.bind(host, port, shared: false);
    // 联网搜索会让 IDE 的请求间隔变长:默认 120s 的空闲连接回收太激进,
    // 下一次请求可能正好撞上服务端刚关闭的 keep-alive 连接而表现为断流。
    _server!.idleTimeout = const Duration(minutes: 10);
    uptime.start();
    log.success('代理服务已启动: http://$host:$boundPort/v1  (固定 Key 已启用)');
    _server!.listen(_handle, onError: (e) => log.error('服务错误: $e'));
  }

  Future<void> stop() async {
    final s = _server;
    if (s == null) return;
    _server = null;
    uptime.stop();
    await s.close(force: true);
    log.info('代理服务已停止');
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
          log.warn('并发已满(在途 ${_gate.active}/$maxConcurrentRequests,'
              '排队 ${_gate.waiting}),拒绝: ${req.method} $path');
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
          await sendErr(413, 'invalid_request_error', 'Request body too large', null);
          return null;
        }
        builder.add(chunk);
      }
      return builder.takeBytes();
    } catch (_) {
      await sendErr(400, 'invalid_request_error', 'Failed to read request body', null);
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
    if (body.isEmpty || virtualModels.isEmpty) return (bytes: body, alias: null);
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
  }) async {
    final lines = res.transform(utf8.decoder).transform(const LineSplitter());
    if (idle == null || idle <= Duration.zero) {
      await for (final line in lines) {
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
    res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    res.headers.set('X-Accel-Buffering', 'no');
    res.bufferOutput = false; // 关闭输出缓冲,SSE 事件逐条到达
    await res.flush();
  }

  Timer? _startKeepalive(HttpResponse res, String comment, {void Function()? onTick}) {
    // 2s 一次:部分客户端(如 Trae 自定义模型)按「最近一次收到数据」计
    // 首字/读空闲超时,5s 的间隔会先撞上它的 ~3s 阈值而表现为断流。
    return Timer.periodic(const Duration(seconds: 2), (t) {
      try {
        keepaliveSent++;
        res.write(comment);
        res.flush().catchError((_) {
          t.cancel();
        });
        onTick?.call();
      } catch (_) {
        t.cancel();
      }
    });
  }

  static Future<void> _closeQuietly(HttpResponse res) async {
    try {
      await res.close();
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

  Future<void> _handleChat(HttpRequest req, HttpResponse res) async {
    final bytes = await _readBodyChecked(req, sendErr: (s, t, m, r) async {
      await _json(res, s, {
        'error': {'message': m, 'type': t},
      });
    });
    if (bytes == null) return;
    final rewrite = _applyVirtualModel(bytes);
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k.toLowerCase()] = v.join(',');
    });

    final openaiReq = await _parseJson(rewrite.bytes, res, sendErr: (s, t, m, r) async {
      await _json(res, s, {
        'error': {'message': m, 'type': t},
      });
    });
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
    final model = (openaiReq['model'] is String && (openaiReq['model'] as String).isNotEmpty)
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
    log.info('[DEBUG] chat id=$completionId 收到 model=$model '
        '${rewrite.alias != null ? 'alias=${rewrite.alias} ' : ''}'
        'stream=$isStream messages=$msgCount tools=$toolCount '
        'max_tokens=${openaiReq['max_tokens'] ?? '-'} '
        'reasoning_effort=${openaiReq['reasoning_effort'] ?? '-'} '
        'body=${rewrite.bytes.length}B '
        'keys=${openaiReq.keys.join(',')}');

    final result = await upstream.forwardGenerate(
      ccBody: ccBody,
      sessionId: sessionId,
      incomingHeaders: headers,
    );
    if (result.attempts > 1) retriedRequests++;

    if (!result.ok) {
      log.error('POST /v1/chat/completions -> ${result.status} '
          '(attempts=${result.attempts}, key=${result.key.masked})');
      await _sendUpstreamError(result, (s, body) async {
        await _json(res, s, body);
      });
      return;
    }

    log.info('POST /v1/chat/completions -> 200 (key=${result.key.masked}, '
        'attempts=${result.attempts}, stream=$isStream)');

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
    if (isStream && toolCount > 0 && lastRole == 'tool') {
      continueGenerate = () async {
        final retryReq = Map<String, dynamic>.from(openaiReq);
        retryReq['messages'] = List<dynamic>.from(messages as List)
          ..add({
            'role': 'user',
            'content': '请继续执行:直接调用所需工具完成剩余操作,不要只输出计划或过渡语。',
          });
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

    if (isStream) {
      await _chatStream(
        res,
        result,
        model,
        completionId,
        created,
        continueGenerate: continueGenerate,
      );
    } else {
      await _chatNonStream(res, result, model, completionId, created);
    }
  }

  Future<void> _chatStream(
    HttpResponse res,
    UpstreamResult result,
    String model,
    String completionId,
    int created, {
    Future<UpstreamResult?> Function()? continueGenerate,
  }) async {
    streamRequests++;
    final translator = OpenAiSseTranslator(model, completionId, created);
    final startedAt = DateTime.now();
    final typeHistogram = <String, int>{};
    var lineCount = 0;
    var keepalives = 0;
    String? firstType;
    int? firstMs;
    String? writeError;
    var endReason = 'unknown';
    var clientGone = false;
    Timer? keepalive;

    Future<void> writeOut(String s) async {
      if (clientGone) return;
      try {
        res.write(s);
        await res.flush();
      } catch (e) {
        clientGone = true;
        writeError ??= '$e';
      }
    }

    try {
      // 上游已 200:立即建立 SSE 并先发一条保活注释行。
      // 联网搜索 / 长思考的首字静默期可达几分钟,这段静默必须让客户端
      // 持续收到字节,否则 IDE 会按首字节/读空闲超时掐断连接(即「断流」)。
      await _beginSse(res);
      // 注释行只是字节,部分客户端(严格 SSE 客户端/自研 agent)会跳过注释,
      // 仍按「首个 data 事件」计时。这里立刻发一个合法的空 delta 数据块,
      // 保证首字静默期开始前已有可解析的 data 事件。
      await writeOut(OpenAiSseTranslator.makeChunk(
        completionId,
        created,
        model,
        {'role': 'assistant', 'content': ''},
        null,
        null,
      ));
      await writeOut(': keepalive\n\n');
      keepalive = _startKeepalive(res, ': keepalive\n\n', onTick: () => keepalives++);

      await pumpLines(
        result.response!,
        (line) async {
          if (line.trim().isEmpty) return;
          lineCount++;
          final events = translator.parseLine(line);
          final type = translator.lastCcEvent;
          if (type.isNotEmpty) {
            typeHistogram[type] = (typeHistogram[type] ?? 0) + 1;
            if (firstType == null) {
              firstType = type;
              firstMs = DateTime.now().difference(startedAt).inMilliseconds;
            }
          }
          if (events == null || events.isEmpty) return;
          await writeOut(events.join());
        },
        idle: streamIdleTimeout,
        hardIdle: effectiveStreamHardIdleTimeout,
        onIdle: (quiet) => log.info(
          '上游静默 ${quiet.inSeconds}s,继续保活等待 '
          '(/v1/chat/completions,联网搜索/长思考属正常)',
        ),
      );
      if (clientGone) {
        endReason = 'client-gone';
        return;
      }

      // 上游在流内报错(限流 / 上下文超限 / 连接失败)时必须显式下发,
      // 否则客户端只看到「流静默结束」——即用户感知的「断流」。
      final upstreamErr = translator.upstreamError;
      if (upstreamErr != null) {
        log.warn('上游流内错误 /v1/chat/completions: ${upstreamErr['body']}');
        final body = upstreamErr['body'];
        await writeOut('data: ${jsonEncode({
          'error': body is Map && body['error'] is Map
              ? body['error']
              : {'message': '$body', 'type': 'upstream_error'},
          'retry_after': body is Map ? (body['retry_after'] ?? 10) : 10,
        })}\n\n');
        await writeOut(translator.doneEvent);
        failedRequests++;
        endReason = 'upstream-error-event';
        return;
      }

      final incomplete = translator.incompleteDetail();
      if (incomplete != null) {
        log.warn('上游流未正常完成 /v1/chat/completions: $incomplete');
        await writeOut('data: ${jsonEncode({
          'error': {
            'message': incompleteUpstreamError(incomplete).body['error']['message'],
            'type': 'rate_limit_error',
          },
          'retry_after': 10,
        })}\n\n');
        await writeOut(translator.doneEvent);
        failedRequests++;
        endReason = 'incomplete($incomplete)';
        return;
      }
      if (!translator.hasOutput) {
        const msg = 'Empty response from upstream (zero output tokens)';
        await writeOut('data: ${jsonEncode({
          'error': {'message': msg, 'type': 'rate_limit_error'},
          'retry_after': 10,
        })}\n\n');
        failedRequests++;
        endReason = 'empty-upstream';
        return;
      }

      // 长上下文下上游偶发「只叙述计划、零 tool-call、finish=stop」的提前
      // 收尾。对 agent 回环的短叙述回合自动续跑一次,把后续工具调用接在
      // 同一个助手消息里,避免 IDE 把任务当成正常结束。
      if (continueGenerate != null &&
          translator.finishedWithStop &&
          translator.toolCallCount == 0 &&
          translator.textLength <= 200) {
        log.warn('上游回合仅叙述无工具调用(finish=stop, '
            'textLen=${translator.textLength}),自动续跑一次');
        UpstreamResult? retry;
        try {
          retry = await continueGenerate();
        } catch (e) {
          log.warn('续跑请求失败: $e');
        }
        if (retry != null && retry.ok && retry.response != null) {
          final cont = OpenAiSseTranslator(model, completionId, created);
          await pumpLines(
            retry.response!,
            (line) async {
              if (line.trim().isEmpty) return;
              final events = cont.parseLine(line);
              if (events == null || events.isEmpty) return;
              await writeOut(events.join());
            },
            idle: streamIdleTimeout,
            hardIdle: effectiveStreamHardIdleTimeout,
            onIdle: (quiet) => log.info(
              '续跑上游静默 ${quiet.inSeconds}s,继续保活等待 (/v1/chat/completions)',
            ),
          );
          if (clientGone) {
            endReason = 'continued-client-gone';
            return;
          }
          if (cont.upstreamError == null &&
              cont.incompleteDetail() == null &&
              cont.hasOutput) {
            await writeOut(cont.doneEvent);
            successRequests++;
            endReason = 'success(continued)';
            return;
          }
          log.warn('续跑未产出可用结果(finish=${cont.debugFinishReason} '
              'hasOutput=${cont.hasOutput} upstreamError=${cont.upstreamError})');
        } else if (retry != null) {
          log.warn('续跑上游返回 ${retry.status},按原始回合收尾');
        }
      }
      await writeOut(translator.doneEvent);
      successRequests++;
      endReason = 'success';
    } on TimeoutException catch (_) {
      log.warn('上游流连续静默超过硬上限 /v1/chat/completions');
      await writeOut('data: ${jsonEncode({
        'error': {
          'message': 'Response timeout - request timed out',
          'type': 'rate_limit_error',
        },
        'retry_after': 5,
      })}\n\n');
      failedRequests++;
      endReason = 'hard-idle-timeout';
    } catch (e) {
      log.error('上游流出错 /v1/chat/completions: $e');
      await writeOut('data: ${jsonEncode({
        'error': {'message': '$e', 'type': 'proxy_error'},
      })}\n\n');
      failedRequests++;
      endReason = 'error: $e';
    } finally {
      keepalive?.cancel();
      final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
      log.info('[DEBUG] chat 流结束 id=$completionId reason=$endReason '
          'elapsed=${elapsed}ms lines=$lineCount types=$typeHistogram '
          'first=$firstType(+${firstMs ?? '-'}ms) '
          'finish=${translator.debugFinishReason} '
          'tokens=${translator.inputTokens}/${translator.outputTokens} '
          'clientGone=$clientGone writeError=${writeError ?? '-'} '
          'keepalives=$keepalives hasOutput=${translator.hasOutput} '
          'text="${translator.textPreview}" '
          'reasoning="${translator.reasoningPreview}" '
          'upstreamError=${translator.upstreamError}');
      await _closeQuietly(res);
    }
  }

  Future<void> _chatNonStream(
    HttpResponse res,
    UpstreamResult result,
    String model,
    String completionId,
    int created,
  ) async {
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
                'arguments': rawInput is String ? rawInput : jsonEncode(rawInput ?? {}),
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

    log.info('[DEBUG] chat(nonstream) id=$completionId 读取完成 '
        'textLen=${fullText.length} reasoningLen=${reasoningContent.length} '
        'toolCalls=${toolCalls?.length ?? 0} finish=$finishReason '
        'sawFinish=$sawFinish upstreamError=${upstreamError == null ? '-' : 'yes'} '
        'text="${fullText.length > 120 ? '${fullText.substring(0, 120)}…' : fullText}"');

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
        'total_tokens': ((u['inputTokens'] as num?)?.toInt() ?? 0) +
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
    final bytes = await _readBodyChecked(req, sendErr: (s, t, m, r) async {
      await _anthropicError(res, s, t, m, r);
    });
    if (bytes == null) return;
    final rewrite = _applyVirtualModel(bytes);
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k.toLowerCase()] = v.join(',');
    });

    final anthropicReq = await _parseJson(rewrite.bytes, res, sendErr: (s, t, m, r) async {
      await _anthropicError(res, s, t, m, r);
    });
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
    final model = (anthropicReq['model'] is String && (anthropicReq['model'] as String).isNotEmpty)
        ? anthropicReq['model'] as String
        : CcDefaults.defaultModel;

    final result = await upstream.forwardGenerate(
      ccBody: ccBody,
      sessionId: sessionId,
      incomingHeaders: headers,
    );
    if (result.attempts > 1) retriedRequests++;

    if (!result.ok) {
      log.error('POST /v1/messages -> ${result.status} '
          '(attempts=${result.attempts}, key=${result.key.masked})');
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

    log.info('POST /v1/messages -> 200 (key=${result.key.masked}, '
        'attempts=${result.attempts}, stream=$isStream)');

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
    var clientGone = false;
    Timer? keepalive;

    Future<void> writeOut(String s) async {
      if (clientGone) return;
      try {
        res.write(s);
        await res.flush();
      } catch (_) {
        clientGone = true;
      }
    }

    try {
      // 上游已 200:立即下发 message_start,再用 Anthropic 标准 ping 保活。
      // 联网搜索 / 长思考的首字静默期可达几分钟,这段时间必须有字节持续出网,
      // 否则 IDE 会按首字节/读空闲超时掐断连接(即「断流」)。
      await _beginSse(res);
      await writeOut(translator.startEvents.join());
      translator.startEvents.clear();
      keepalive = _startKeepalive(
        res,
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
      if (clientGone) return;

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
      await writeOut('event: error\ndata: ${jsonEncode({
        'type': 'error',
        'error': {
          'type': 'rate_limit_error',
          'message': 'Response timeout - request timed out',
        },
        'retry_after': 5,
      })}\n\n');
      failedRequests++;
    } catch (e) {
      log.error('上游流出错 /v1/messages: $e');
      await writeOut('event: error\ndata: ${jsonEncode({
        'type': 'error',
        'error': {'type': 'internal_error', 'message': '$e'},
      })}\n\n');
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
                'arguments': rawInput is String ? rawInput : jsonEncode(rawInput ?? {}),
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
      await _anthropicError(res, 429, 'rate_limit_error',
          'Response timeout - request timed out', 5);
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
      await _anthropicError(res, err.status, 'upstream_error',
          err.body['error']['message'] as String, err.retryAfter);
      failedRequests++;
      return;
    }
    if (fullText.isEmpty &&
        thinkingText.isEmpty &&
        (toolCalls == null || toolCalls!.isEmpty)) {
      await _anthropicError(res, 429, 'rate_limit_error',
          'Empty response from upstream (zero output tokens)', 10);
      failedRequests++;
      return;
    }

    await _json(res, 200,
        buildAnthropicResponse(model, fullText, toolCalls, finishReason, usage, thinkingText));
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
    if (retryAfter != null) res.headers.set('Retry-After', retryAfter.toString());
    res.write(jsonEncode(body));
    await res.close();
  }

  // ── POST /v1/responses ──────────────────────────

  Future<void> _handleResponses(HttpRequest req, HttpResponse res) async {
    final bytes = await _readBodyChecked(req, sendErr: (s, t, m, r) async {
      await _responsesError(res, s, t, m, r);
    });
    if (bytes == null) return;
    final rewrite = _applyVirtualModel(bytes);
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k.toLowerCase()] = v.join(',');
    });

    final respReq = await _parseJson(rewrite.bytes, res, sendErr: (s, t, m, r) async {
      await _responsesError(res, s, t, m, r);
    });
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
      await _responsesError(res, 400, 'invalid_request_error', 'input is required', null);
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
    final model = (chatReq['model'] is String && (chatReq['model'] as String).isNotEmpty)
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
      'tool_choice': respReq['tool_choice'] is String ? respReq['tool_choice'] : 'auto',
      'tools': respReq['tools'] ?? const [],
      'input': respReq['input'],
    };

    final result = await upstream.forwardGenerate(
      ccBody: ccBody,
      sessionId: sessionId,
      incomingHeaders: headers,
    );
    if (result.attempts > 1) retriedRequests++;

    if (!result.ok) {
      log.error('POST /v1/responses -> ${result.status} '
          '(attempts=${result.attempts}, key=${result.key.masked})');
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

    log.info('POST /v1/responses -> 200 (key=${result.key.masked}, '
        'attempts=${result.attempts}, stream=${chatReq['stream'] == true})');

    if (chatReq['stream'] == true) {
      await _responsesStream(res, result, model, responseId, created);
    } else {
      await _responsesNonStream(res, result, model, responseId, created, echoOpts);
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
    Timer? keepalive;

    Future<void> writeEvents(List<String> events) async {
      for (final ev in events) {
        res.write(ev);
      }
      await res.flush();
    }

    try {
      await _beginSse(res);
      // 上游已 200:立刻把 response.created / in_progress 推下去 ——
      // 首字静默期 15~40s,这期间客户端持续有字节,不会被中间层掐掉
      await writeEvents(translator.start());
      keepalive = _startKeepalive(res, ': keepalive\n\n');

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
        await writeEvents(translator.fail(
            (e['body']['error']['message'] ?? 'Upstream error').toString()));
        failedRequests++;
        return;
      }
      await writeEvents(translator.finish());
      successRequests++;
    } on TimeoutException catch (_) {
      await writeEvents(translator.fail('Response timeout - request timed out'));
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
                'arguments': rawInput is String ? rawInput : jsonEncode(rawInput ?? {}),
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
      await _responsesError(res, 429, 'rate_limit_error',
          'Response timeout - request timed out', 5);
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
      await _responsesError(res, err.status, 'upstream_error',
          err.body['error']['message'] as String, err.retryAfter);
      failedRequests++;
      return;
    }
    if (fullText.isEmpty &&
        thinkingText.isEmpty &&
        (toolCalls == null || toolCalls!.isEmpty)) {
      await _responsesError(res, 429, 'rate_limit_error',
          'Empty response from upstream (zero output tokens)', 10);
      failedRequests++;
      return;
    }
    echoOpts['finishReason'] = finishReason;
    await _json(res, 200, buildResponsesObject(
      responseId, model, created, fullText, thinkingText, toolCalls, usage,
      opts: echoOpts,
    ));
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
    res.headers.set('Access-Control-Allow-Methods', 'GET, POST, PUT, DELETE, OPTIONS');
    res.headers.set('Access-Control-Allow-Headers', 'Authorization, Content-Type, Accept');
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
    },
    'keys': pool.stats(),
  };
}