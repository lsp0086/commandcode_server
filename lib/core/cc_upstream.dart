import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'cc_envelope.dart';
import 'cc_errors.dart';
import 'cc_fingerprint.dart';
import 'cc_free_catalog.dart';
import 'cc_models.dart';
import 'key_pool.dart';

/// 一次上游调用的结果。2xx 时 stream 非空(调用方逐块透传给客户端)。
class UpstreamResult {
  UpstreamResult.ok(this.attempts, HttpClientResponse res, this.key)
    : status = res.statusCode,
      response = res,
      headers = res.headers,
      stream = res,
      bodyBytes = null,
      aborted = false;

  UpstreamResult.error(
    this.attempts,
    this.status,
    this.bodyBytes,
    this.key, {
    this.headers,
    this.response,
    this.stream,
    this.aborted = false,
  });

  final int attempts;
  final int status;
  final HttpClientResponse? response;
  final Stream<List<int>>? stream;
  final List<int>? bodyBytes;
  final HttpHeaders? headers;
  final KeyInfoLike key;

  /// 重试被调用方主动中止(客户端已断开 / 建连总时限兜底),而非上游真失败。
  final bool aborted;

  bool get ok => status >= 200 && status < 300;
}

/// KeyInfoLike:CcUpstream 不直接依赖 key_pool,便于单测替身。
class KeyInfoLike {
  KeyInfoLike(this.key);
  final String key;
  String get masked => key.length <= 12 ? '***' : '${key.substring(0, 8)}...${key.substring(key.length - 4)}';
}

typedef AttemptLogger = void Function(int attempt, int maxAttempts, String message);

/// CC 上游客户端(重试 / 换 Key / 流式透传 / 指纹与 lifecycle 预请求 / 模型拉取)。
///
/// 重试策略(参考 nim_server,适配 CC):
///   · 429 限流:标记 Key 冷却,多 Key 时**始终强制换 Key 重试**;
///     **池中只有 1 个 Key 时直接失败**(换无可换,重试只会再吃一次限流);
///   · 400 额度/套餐类(insufficient credits / premium credits exhausted /
///     Model not in plan):同一 Key 重试必复现,标记该 Key 冷却并**立即换
///     Key**;池里没有可用 Key 时直接失败,不烧重试次数;
///   · 401/403:冷却 10 分钟,按 switchKeyOnRetry 换 Key 重试;
///   · 5xx / 超时 / 网络错误:换 Key 重试(默认换);
///   · 其余 4xx(参数校验错等):请求本身有问题,换 Key 也一样,**直接失败**
///     并把上游 body 透给客户端;
///   · 2xx:一律流式透传(CC 上游即使非 SSE 请求也返回 NDJSON 流)。
class CcUpstream {
  CcUpstream({
    required this.pool,
    required this.device,
    this.maxAttempts = 10,
    this.retryInterval = const Duration(seconds: 1),
    this.switchKeyOnRetry = true,
    this.maxInFlightPerKey = 1,
    this.connectTimeout = const Duration(seconds: 15),
    this.fingerprintSalt = '',
    this.cliMode = CcDefaults.cliMode,
    this.cliSessionMode = CcDefaults.cliSessionMode,
    this.zdr = false,
    this.upstreamProxy = '',
    this.onAttempt,
    this.upstreamOrigin = CcDefaults.upstreamOrigin,
  });

  final KeyPoolRef pool;
  final DeviceProfile device;
  int maxAttempts;
  Duration retryInterval;
  bool switchKeyOnRetry;
  int maxInFlightPerKey;
  final Duration connectTimeout;
  String fingerprintSalt;
  String cliMode;
  String cliSessionMode;
  bool zdr;
  String upstreamProxy;
  final AttemptLogger? onAttempt;

  /// 上游源地址(实例字段便于测试指向本地假上游)。
  final String upstreamOrigin;

  String get ccVersion => CcDefaults.protocolVersion;

  final _client = HttpClient()
    // 空闲连接主动断开,避免复用到上游已关闭的 keep-alive 连接
    ..idleTimeout = const Duration(seconds: 60);

  final _keyStates = <String, _KeyState>{};

  _KeyState _stateOf(String apiKey) {
    final s = _keyStates.putIfAbsent(apiKey, () => _KeyState(apiKey));
    s.lastSeen = DateTime.now();
    return s;
  }

  // ── 主转发 ────────────────────────────────────────

  /// 转发已构建好的 CC 信封到当前 CLI 使用的 /v1/generate。
  /// Key 由池内按尝试获取;每 Key 首次使用前自动完成 fingerprint/lifecycle
  /// 预请求(节流在 _KeyState 内)。sessionId 由调用方按请求内容派生后传入,
  /// 同一次请求的所有尝试共用,避免上游看到不同 threadId。
  Future<UpstreamResult> forwardGenerate({
    required Map<String, dynamic> ccBody,
    required String sessionId,
    Map<String, String> incomingHeaders = const {},
    int? attemptLimit,
    /// 探测请求(free 模型 limits 恢复检测)传 false:429 是预期信号,
    /// 不烧 Key 冷却。
    bool markRateLimitedOn429 = true,
    /// 返回 true 时立即停止重试(客户端已断开 / 建连总时限兜底),
    /// 在每次尝试开始前检查,返回 [UpstreamResult.aborted] 的结果。
    bool Function()? shouldAbort,
  }) async {
    final limit = (attemptLimit ?? maxAttempts).clamp(1, maxAttempts);
    var lastStatus = 503;
    List<int>? lastErrorBody;
    String lastError = 'no attempts';
    var attempts = 0;

    KeyInfo? heldKey; // 当前持有的 Key(不换 Key 时跨尝试复用)
    var holding = false;

    void dropHeld() {
      if (holding) {
        pool.release(heldKey!);
        holding = false;
      }
    }

    // 信封重排:threadId 只在 sessionId 是合法 UUID 时插入(CLI 的 toWireThreadId)
    final body = _reorderEnvelope(ccBody, sessionId);

    // 免费模型口径:额度耗尽 / 付费窗口限流只挡付费模型,免费模型不扣
    // credits、走自己的日额度,同一把 Key 仍然可用 —— 取 Key 与「还有没有
    // 别的 Key」都按这个口径判断。
    final reqModel =
        ((body['params'] as Map?)?['model'] ?? '').toString();
    final isFreeModel = CcFreeCatalog.isFree(reqModel);

    for (var attempt = 1; attempt <= limit; attempt++) {
      // 客户端已断开 / 建连总时限到点:不再烧剩余尝试,尽快交还调用方收尾。
      if (shouldAbort?.call() ?? false) {
        dropHeld();
        return UpstreamResult.error(
          attempts,
          lastStatus,
          lastErrorBody,
          KeyInfoLike('(aborted)'),
          aborted: true,
        );
      }
      attempts = attempt;
      final key = holding
          ? heldKey!
          : pool.acquire(
              maxInFlightPerKey: maxInFlightPerKey,
              forFreeModel: isFreeModel,
            );
      if (key == null) {
        return UpstreamResult.error(
          attempts,
          503,
          utf8.encode(jsonEncode({'error': 'key pool empty'})),
          KeyInfoLike('(pool-empty)'),
        );
      }
      heldKey = key;
      holding = true;

      // 首次使用该 Key(或距上次超过 8h+抖动)时,先发指纹 + lifecycle 预请求
      await ensureInitialized(key.key);

      final headers = <String, String>{
        'Content-Type': 'application/json',
        'User-Agent': 'cli',
        'x-command-code-version': ccVersion,
        'x-cli-environment': 'production',
        'x-project-slug': device.slug,
        'x-taste-learning': 'false',
        'x-session-id': sessionId,
        'Authorization': 'Bearer ${key.key}',
        'traceparent': generateTraceparent(),
        if (zdr) 'x-cmd-zdr': '1',
      };

      try {
        final bodyBytes = utf8.encode(jsonEncode(body));
        final req = await _client
            .openUrl('POST', Uri.parse('$upstreamOrigin/v1/generate'))
            .timeout(connectTimeout);
        headers.forEach((k, v) => req.headers.set(k, v));
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
        final res = await req.close().timeout(connectTimeout);

        if (res.statusCode >= 200 && res.statusCode < 300) {
          pool.markOk(key);
          dropHeld();
          return UpstreamResult.ok(attempts, res, key);
        }

        lastErrorBody = await _drain(res);
        lastStatus = res.statusCode;
        if (res.statusCode == 429) {
          // 限流 Key 必须轮换(429 无视 switchKeyOnRetry 设置);
          // 但池中只有 1 个 Key 时换无可换 —— 直接失败,把上游 429 透给下游。
          // CC 限流只有 5 小时 / daily / weekly 三种窗口(见 ccRateLimitOf),
          // 冷却按上游 rateLimit.window + reset 判定,最长 7 天。
          final rl = ccRateLimitOf(
            message: errorMessageFromBytes(lastErrorBody),
            body: _jsonBodyOf(lastErrorBody),
            retryAfter: _retryAfter(res),
          );
          // 作用域:免费模型的日额度只挡免费模型;付费模型的窗口(5 小时 /
          // 周消费上限)只挡付费模型 —— 免费模型不花 credits。
          final scope = keyBlockScopeFor(
            freeModel: isFreeModel,
            dailyWindow: rl.window == CcRateLimitWindow.daily,
          );
          if (markRateLimitedOn429) {
            pool.markRateLimited(
              key,
              retryAfter: rl.cooldown,
              window: ccRateLimitWindowLabel(rl.window),
              scope: scope,
            );
          }
          lastError = '429 限流(${ccRateLimitWindowLabel(rl.window)} 窗口,'
              '冷却 ${_humanDuration(rl.cooldown)})';
          if (pool.isSingleKey) {
            onAttempt?.call(attempt, limit, '$lastError,Key 池仅 1 个 Key,直接失败 (${key.masked})');
            dropHeld();
            return UpstreamResult.error(attempts, res.statusCode, lastErrorBody, key, headers: res.headers);
          }
          lastError = '$lastError,换 Key 重试';
          dropHeld();
        } else if (res.statusCode == 401 || res.statusCode == 403) {
          pool.markAuthError(key);
          lastError = '${res.statusCode} Key 鉴权失败,$_switchMsg';
          if (switchKeyOnRetry) dropHeld();
        } else if (res.statusCode >= 500) {
          pool.markError(key);
          lastError = '上游 ${res.statusCode},$_switchMsg';
          if (switchKeyOnRetry) dropHeld();
        } else {
          // 4xx:先看是不是「Key 级」错误(额度 / 套餐),那换 Key 才有意义;
          // 其余 4xx 是请求本身的错,换 Key 一定复现 —— 直接失败,不烧重试。
          final message = errorMessageFromBytes(lastErrorBody);
          final keyLevel = ccKeyLevelErrorOf(message);
          if (keyLevel != null) {
            pool.markCreditsExhausted(
              key,
              reason: switch (keyLevel) {
                CcKeyLevelError.insufficientCredits => '额度不足',
                CcKeyLevelError.premiumCreditsExhausted => '高级额度用尽',
                CcKeyLevelError.modelNotInPlan => '套餐不含该模型',
              },
            );
            lastError = '${res.statusCode} Key 级错误(${message ?? '?'}),换 Key 重试';
            dropHeld();
            // 池里已经没有可用 Key:再试也是同一个结果,立即把上游 4xx 交还。
            if (pool.availableFor(freeModel: isFreeModel) == 0) {
              onAttempt?.call(
                attempt,
                limit,
                '${res.statusCode} Key 池无可用 Key,直接失败 (${key.masked})',
              );
              return UpstreamResult.error(
                attempts,
                res.statusCode,
                lastErrorBody,
                key,
                headers: res.headers,
              );
            }
          } else {
            // 请求级错误:确定性复现,立即失败(以前会白跑满 maxAttempts)。
            pool.markOk(key);
            onAttempt?.call(
              attempt,
              limit,
              '上游 ${res.statusCode}(请求级错误,不重试) (${key.masked})',
            );
            dropHeld();
            return UpstreamResult.error(
              attempts,
              res.statusCode,
              lastErrorBody,
              key,
              headers: res.headers,
            );
          }
        }
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } on TimeoutException catch (_) {
        pool.markError(key);
        lastStatus = 504;
        lastError = '上游超时,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } on SocketException catch (_) {
        pool.markError(key);
        lastStatus = 502;
        lastError = '网络错误,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } on HandshakeException catch (_) {
        pool.markError(key);
        lastStatus = 502;
        lastError = 'TLS 握手失败,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } catch (e) {
        pool.markError(key);
        lastStatus = 500;
        lastError = '异常:$e';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      }

      // 重试间隔
      if (attempt < limit && retryInterval > Duration.zero) {
        await Future<void>.delayed(retryInterval);
      }
    }
    dropHeld();
    return UpstreamResult.error(
      attempts,
      lastStatus,
      lastErrorBody ??
          utf8.encode(
            jsonEncode({
              'error': {
                'message': 'upstream failed after $limit attempts: $lastError',
                'type': 'upstream_error',
              },
            }),
          ),
      KeyInfoLike('(exhausted)'),
    );
  }

  String get _switchMsg => switchKeyOnRetry ? '换 Key 重试' : '同 Key 重试';

  /// 按 CLI 的键顺序重排:config, memory, taste, skills, permissionMode,
  /// threadId, mode, promptCache, params。threadId 仅在合法 UUID 时插入。
  Map<String, dynamic> _reorderEnvelope(
    Map<String, dynamic> body,
    String sessionId,
  ) {
    if (!isWireUuid(sessionId)) return body;
    final ordered = <String, dynamic>{};
    for (final k in ['config', 'memory', 'taste', 'skills', 'permissionMode']) {
      if (body.containsKey(k)) ordered[k] = body[k];
    }
    ordered['threadId'] = sessionId;
    for (final k in ['mode', 'promptCache', 'params']) {
      if (body.containsKey(k)) ordered[k] = body[k];
    }
    return ordered;
  }

  void configureClient() {
    // dart:io 的 findProxy 对 https 目标自动建立 CONNECT 隧道。
    // 注意:dart:io 原生不支持代理鉴权,地址中的账号密码会被忽略(见 README)。
    if (upstreamProxy.isNotEmpty) {
      final uri = Uri.tryParse(upstreamProxy);
      if (uri != null && uri.host.isNotEmpty) {
        _client.findProxy = (_) => 'PROXY ${uri.host}:${uri.hasPort ? uri.port : 80}';
        return;
      }
    }
    _client.findProxy = null;
  }

  static Future<List<int>> _drain(HttpClientResponse res) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in res) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static Duration? _retryAfter(HttpClientResponse res) {
    final v = res.headers.value('retry-after');
    if (v == null) return null;
    final s = int.tryParse(v.trim());
    if (s == null || s <= 0) return null;
    return Duration(seconds: s);
  }

  /// 错误体字节 → Map(取 429 的 rateLimit 结构化字段用;解析失败返回 null)。
  static Map<String, dynamic>? _jsonBodyOf(List<int>? bytes) {
    if (bytes == null || bytes.isEmpty) return null;
    try {
      final v = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      return v is Map ? Map<String, dynamic>.from(v) : null;
    } catch (_) {
      return null;
    }
  }

  /// 冷却时长的人类可读形式(写进日志,便于事后核对窗口判定)。
  static String _humanDuration(Duration d) {
    if (d.inDays >= 1) {
      final h = d.inHours % 24;
      return h > 0 ? '${d.inDays}d${h}h' : '${d.inDays}d';
    }
    if (d.inHours >= 1) {
      final m = d.inMinutes % 60;
      return m > 0 ? '${d.inHours}h${m}m' : '${d.inHours}h';
    }
    return '${d.inMinutes}m';
  }



  // ── 每 Key 初始化(fingerprint + lifecycle,首次 + 每 8h+2h 抖动) ──

  Future<void> ensureInitialized(String apiKey) async {
    final state = _stateOf(apiKey);
    final now = DateTime.now();
    if (now.isBefore(state.nextInitAt)) return;

    try {
      final headers = <String, String>{
        'Content-Type': 'application/json',
        // 官方 CLI 的指纹预请求与生成请求共用同一个 header 常量表
        'User-Agent': 'cli',
        'x-cli-environment': 'production',
        'Authorization': 'Bearer $apiKey',
        'x-command-code-version': ccVersion,
        if (zdr) 'x-cmd-zdr': '1',
      };
      final fingerprint = state.fingerprint ??
          CcFingerprint.generate(apiKey, salt: fingerprintSalt);
      state.fingerprint = fingerprint;

      await Future.wait([
        _postJson('$upstreamOrigin/v1/fingerprint/record', headers, fingerprint),
        _postJson('$upstreamOrigin/v1/lifecycle-events', headers, {
          'eventType': 'cli_session_exists',
          'metadata': {
            'sessionId': 'sess_${_hex(8)}',
            'cliVersion': ccVersion,
            'mode': cliSessionMode,
            'os': '${fingerprint['components']['platform']}-${fingerprint['components']['arch']}',
          },
        }),
      ]);

      final jitter = Duration(milliseconds: Random().nextInt(2 * 60 * 60 * 1000));
      state.nextInitAt = DateTime.now().add(const Duration(hours: 8)).add(jitter);
    } catch (_) {
      // 预请求失败不影响主流程:下个请求再试
    }
  }

  Future<void> _postJson(String url, Map<String, String> headers, Map<String, dynamic> body) async {
    final bodyBytes = utf8.encode(jsonEncode(body));
    final req = await _client.openUrl('POST', Uri.parse(url)).timeout(connectTimeout);
    headers.forEach(req.headers.set);
    req.contentLength = bodyBytes.length;
    req.add(bodyBytes);
    final res = await req.close().timeout(connectTimeout);
    await _drain(res);
  }

  static String _hex(int n) =>
      List.generate(n, (_) => Random.secure().nextInt(256))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();

  // ── 官方 Free 模型目录 ────────────────────────────

  /// 抓取 docs/plans/go 页面刷新 Free 目录(6 小时缓存)。
  /// free 判定与上下文排序以该页面为准;抓取失败保留上次目录或内置兜底。
  Future<({bool ok, bool fetched})> refreshFreeCatalog({bool force = false}) =>
      CcFreeCatalog.refresh(client: _client, force: force);

  // ── 动态模型列表 ──────────────────────────────────

  Map<String, dynamic>? _dynamicModels; // {fetchedAt, models:[{id,name}]}
  DateTime? _modelsLastFetch;

  /// 最近一次 [fetchModels] 是否来自 Provider API(而不是硬编码兜底列表)。
  /// 只有动态列表可信时才做「已下架模型」的自动替换。
  bool lastModelsFetchDynamic = false;

  /// 优先从 Provider API 拉取(5min 缓存),失败回退硬编码列表。
  Future<List<CcModel>> fetchModels(String? apiKey) async {
    final now = DateTime.now();
    final lastFetch = _modelsLastFetch;
    if (_dynamicModels != null &&
        lastFetch != null &&
        now.difference(lastFetch).inMilliseconds < CcModels.cacheMs) {
      lastModelsFetchDynamic = true;
      return _decodeModels(_dynamicModels!);
    }
    if (apiKey != null && apiKey.isNotEmpty) {
      try {
        final req = await _client
            .openUrl('GET', Uri.parse('$upstreamOrigin/provider/v1/models?view=client'))
            .timeout(const Duration(seconds: 10));
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
        req.headers.set('x-cli-environment', 'production');
        req.headers.set('x-command-code-version', ccVersion);
        final res = await req.close().timeout(const Duration(seconds: 10));
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final body = await _drain(res);
          final data = jsonDecode(utf8.decode(body));
          if (data is Map && data['data'] is List) {
            final models = <Map<String, dynamic>>[];
            for (final m in data['data'] as List) {
              if (m is Map && m['id'] != null) {
                models.add({'id': m['id'].toString(), 'name': m['id'].toString()});
              }
            }
            _dynamicModels = {
              'fetchedAt': now.toIso8601String(),
              'models': models,
            };
            _modelsLastFetch = now;
            lastModelsFetchDynamic = true;
            return _decodeModels(_dynamicModels!);
          }
        }
      } catch (_) {
        // 拉取失败:回退硬编码列表
      }
    }
    lastModelsFetchDynamic = false;
    return CcModels.fallback;
  }

  List<CcModel> _decodeModels(Map<String, dynamic> payload) {
    final models = payload['models'];
    if (models is! List) return CcModels.fallback;
    return models
        .whereType<Map>()
        .map((m) => CcModel(id: (m['id'] ?? '').toString()))
        .toList();
  }

  Map<String, dynamic>? get cachedModelsPayload => _dynamicModels;

  // ── 协议漂移检测(只告警,不改版本号) ────────────────

  Future<void> checkProtocolDrift(void Function(String level, String msg) log) async {
    try {
      final req = await _client
          .openUrl('GET', Uri.parse('https://registry.npmjs.org/command-code/latest'))
          .timeout(const Duration(seconds: 10));
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final pkg = jsonDecode(utf8.decode(await _drain(res)));
        final latest = pkg is Map ? pkg['version'] : null;
        if (latest is String && latest.isNotEmpty) {
          if (latest != CcDefaults.protocolVersion) {
            log('warn', 'CC CLI version drift: protocol may have changed, re-align from the npm package '
                '(implemented ${CcDefaults.protocolVersion}, latest $latest)');
          } else {
            log('info', 'CC CLI version in sync ($latest)');
          }
        }
      }
    } catch (_) {
      // 版本检查失败不影响服务
    }
  }

  void close() => _client.close(force: true);
}

/// CcUpstream 依赖的最小 KeyPool 接口。
abstract class KeyPoolRef {
  KeyInfo? acquire({int maxInFlightPerKey, bool forFreeModel});
  void release(KeyInfo key);
  void markOk(KeyInfo key);
  void markRateLimited(
    KeyInfo key, {
    Duration? retryAfter,
    String? window,
    KeyBlockScope scope,
  });
  void markCreditsExhausted(KeyInfo key, {Duration? retryAfter, String reason});
  void markAuthError(KeyInfo key);
  void markError(KeyInfo key);
  bool get isSingleKey;

  /// 未处于冷却、可立刻用于该类型模型的 Key 数量(额度类 400 后判断
  /// 「还有没有别的 Key 可换」用)。
  int availableFor({required bool freeModel});
}

class _KeyState {
  _KeyState(this.apiKey);
  final String apiKey;
  Map<String, dynamic>? fingerprint;
  DateTime nextInitAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime lastSeen = DateTime.now();
}