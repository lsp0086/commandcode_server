// 上游重试逻辑单测:本地假 CC 上游 + 真实 CcUpstream。
//   - 单 Key 时 429 直接失败(换无可换,不透传重试);
//   - 多 Key 时 429 换 Key 重试到耗尽;
//   - 401/403 冷却并轮换;5xx / 其他 4xx 同样重试;
//   - 2xx 一律流式透传;attempts 随结果返回。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:commandcode_server/core/cc_envelope.dart';
import 'package:commandcode_server/core/cc_upstream.dart';
import 'package:commandcode_server/core/key_pool.dart';
import 'package:test/test.dart';

/// 可编排行为的假 CC 上游:按 Key 记录尝试次数,可强制状态码 / NDJSON 响应。
class FakeCcUpstream {
  FakeCcUpstream({
    this.status,
    this.ndjson,
    Map<String, int>? perKeyStatus,
  }) : perKeyStatus = perKeyStatus ?? <String, int>{};

  /// 全局状态码(非 200 时所有尝试一律回该状态)。测试中可改写。
  int? status;

  /// 200 时返回的 NDJSON 行。
  final List<String>? ndjson;

  /// 按 Authorization 头区分的状态码(优先级高于全局)。
  final Map<String, int> perKeyStatus;

  /// 非 200 时返回的错误体(默认按 429 / 其它状态给一条通用文案)。
  String? errorBody;

  late final HttpServer server;
  int requests = 0;
  final List<String> paths = [];
  final Map<String, int> keyAttempts = <String, int>{};
  final List<String> seenBodies = [];
  final List<String> seenSessionIds = [];
  final List<String> seenVersions = [];

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  /// 只数 /v1/generate 的次数(排除指纹 / lifecycle 预请求)。
  int get generateCount =>
      paths.where((p) => p == '/v1/generate').length;

  Future<void> stop() async => await server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    requests++;
    paths.add(req.uri.path);
    final auth = req.headers.value('authorization') ?? '(none)';
    seenVersions.add(req.headers.value('x-command-code-version') ?? '(none)');
    // 只统计生成请求的 Key 分布(指纹 / lifecycle 预请求也带 Authorization)
    if (req.uri.path == '/v1/generate') {
      keyAttempts[auth] = (keyAttempts[auth] ?? 0) + 1;
    }
    seenSessionIds.add(req.headers.value('x-session-id') ?? '');
    final res = req.response;
    final s = perKeyStatus[auth] ?? status;
    if (s != null && s != 200) {
      res.statusCode = s;
      res.headers.contentType = ContentType.json;
      res.write(
        errorBody ??
            (s == 429
                ? '{"error":{"message":"rate limited","code":"USAGE_EXCEEDED"}}'
                : '{"error":{"message":"upstream unavailable"}}'),
      );
      await res.close();
      return;
    }
    res.statusCode = 200;
    res.headers.contentType = ContentType('application', 'x-ndjson');
    res.write((ndjson ?? defaultNdjson).join('\n'));
    await res.close();
  }

  static const List<String> defaultNdjson = [
    '{"type":"start"}',
    '{"type":"text-start"}',
    '{"type":"text-delta","text":"Hello"}',
    '{"type":"text-delta","text":" world"}',
    '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":10,"outputTokens":5,"cachedInputTokens":8}}',
  ];
}

CcUpstream makeUpstream(FakeCcUpstream fake, KeyPool pool, {int maxAttempts = 4}) {
  final u = CcUpstream(
    pool: pool,
    device: DeviceProfile(),
    maxAttempts: maxAttempts,
    retryInterval: const Duration(milliseconds: 10),
    upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
  );
  u.configureClient();
  return u;
}

Map<String, dynamic> simpleEnvelope() => buildCcRequest({
  'model': 'deepseek/deepseek-v4-flash',
  'messages': [
    {
      'role': 'user',
      'content': 'hi',
    },
  ],
}, device: DeviceProfile());

void main() {
  late FakeCcUpstream fake;

  setUp(() async {
    fake = FakeCcUpstream();
    await fake.start();
  });

  tearDown(() async {
    await fake.stop();
  });

  test('2xx:流式透传,attempts=1,Key 标记 ok', () async {
    final pool = KeyPool();
    final k = KeyInfo('user_ok_key');
    pool.add(k);
    final u = makeUpstream(fake, pool);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: '11111111-2222-4333-8444-555555555555',
    );
    expect(result.ok, true);
    expect(result.attempts, 1);
    expect(k.ok, 1);
    expect(result.stream, isNotNull);
    final lines = await result.stream!
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .toList();
    expect(lines.where((l) => l.contains('text-delta')).length, 2);
  });

  test('单 Key:429 直接失败,不透传重试 body 保留', () async {
    fake.status = 429;
    final pool = KeyPool();
    final k = KeyInfo('user_single_429');
    pool.add(k);
    final u = makeUpstream(fake, pool);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000001',
    );
    expect(result.ok, false);
    expect(result.status, 429);
    expect(result.attempts, 1, reason: '单 Key 时 429 必须直接失败');
    // 上游 429 错误体原样透出(客户端能看到 rate limit 语义)
    final body = utf8.decode(result.bodyBytes!);
    expect(body, contains('rate limited'));
    expect(k.rateLimited, 1);
    expect(fake.generateCount, 1, reason: '只应打一次上游(预请求除外)');
  });

  test('单 Key:降级路径多 Key 池只剩一个时同样直接失败', () async {
    fake.status = 429;
    final pool = KeyPool();
    pool.add(KeyInfo('user_only_one'));
    final u = makeUpstream(fake, pool);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000002',
    );
    expect(result.status, 429);
    expect(result.attempts, 1);
  });

  test('多 Key:429 换 Key 重试到耗尽,每 Key 各被尝试', () async {
    fake.status = 429;
    final pool = KeyPool();
    pool.add(KeyInfo('user_multi_a'));
    pool.add(KeyInfo('user_multi_b'));
    final u = makeUpstream(fake, pool, maxAttempts: 4);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000003',
    );
    expect(result.ok, false);
    expect(result.status, 429);
    expect(result.attempts, 4, reason: '4 次尝试全部用完');
    expect(fake.generateCount, 4);
    // 两个 Key 都被用过(冷却后仍会放行,由上游决定)
    expect(fake.keyAttempts.values.fold(0, (a, b) => a + b), 4);
    expect(fake.keyAttempts.length, 2);
  });

  test('多 Key:429 后恢复成功(retry recovered)', () async {
    final pool = KeyPool();
    pool.add(KeyInfo('user_rec_a'));
    pool.add(KeyInfo('user_rec_b'));
    // 假上游:第一个 Key 一律 429,第二个 Key 200
    fake.perKeyStatus['Bearer user_rec_a'] = 429;
    final u = makeUpstream(fake, pool, maxAttempts: 4);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000004',
    );
    expect(result.ok, true);
    expect(result.attempts, 2);
    expect(result.status, 200);
  });

  test('401 冷却并轮换;403 同样冷却', () async {
    fake.perKeyStatus['Bearer user_auth_a'] = 401;
    fake.perKeyStatus['Bearer user_auth_b'] = 403;
    final pool = KeyPool();
    final a = KeyInfo('user_auth_a');
    final b = KeyInfo('user_auth_b');
    pool.add(a);
    pool.add(b);
    final u = makeUpstream(fake, pool, maxAttempts: 2);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000005',
    );
    expect(result.ok, false);
    expect(result.attempts, 2);
    expect(a.isBlocked, true);
    expect(b.isBlocked, true);
    expect(a.cooldownSeconds, greaterThan(540));
  });

  test('请求级 4xx(400)快速失败,不再跑满重试次数', () async {
    fake.status = 400;
    fake.errorBody = '{"success":false,"error":{"code":"BAD_REQUEST",'
        '"status":400,"message":"Invalid request error: expected string"}}';
    final pool = KeyPool();
    final k = KeyInfo('user_400_key');
    pool.add(k);
    final u = makeUpstream(fake, pool, maxAttempts: 3);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000006',
    );
    expect(result.status, 400);
    expect(result.attempts, 1, reason: '请求级 400 换 Key 也复现,必须立即失败');
    expect(fake.generateCount, 1);
    expect(k.isBlocked, false, reason: '400 不是 Key 的过错,不冷却');
    expect(k.ok, 1, reason: '400 计数为 ok(不计错)');
  });

  test('额度类 400(insufficient credits):换 Key 继续,好 Key 直接成功', () async {
    fake.perKeyStatus['Bearer user_broke_a'] = 400;
    fake.errorBody = '{"success":false,"error":{"code":"BAD_REQUEST",'
        '"status":400,"message":"You have insufficient credits to make this request."}}';
    final pool = KeyPool();
    final broke = KeyInfo('user_broke_a');
    final rich = KeyInfo('user_rich_b');
    pool.add(broke);
    pool.add(rich);
    final u = makeUpstream(fake, pool, maxAttempts: 4);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000009',
    );
    expect(result.ok, true, reason: '换到有额度的 Key 应成功');
    expect(result.attempts, 2);
    expect(broke.creditsExhausted, 1);
    expect(broke.isBlocked, true, reason: '额度耗尽的 Key 应进入冷却');
    expect(broke.blockedReason, '额度不足');
  });

  test('额度类 400 且池里没有可用 Key:立即失败,不打满重试', () async {
    fake.status = 400;
    fake.errorBody = '{"success":false,"error":{"code":"BAD_REQUEST",'
        '"status":400,"message":"You have insufficient credits to make this request."}}';
    final pool = KeyPool();
    final k = KeyInfo('user_broke_only');
    pool.add(k);
    final u = makeUpstream(fake, pool, maxAttempts: 5);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000010',
    );
    expect(result.status, 400);
    expect(result.attempts, 1, reason: '没有别的 Key 可换,不该再空转');
    expect(fake.generateCount, 1);
    expect(utf8.decode(result.bodyBytes!), contains('insufficient credits'));
    expect(k.creditsExhausted, 1);
  });

  test('429 结构化窗口:weekly + reset 决定冷却,不会变成 30 天', () async {
    fake.status = 429;
    final reset = DateTime.now().add(const Duration(hours: 3)).millisecondsSinceEpoch ~/ 1000;
    fake.errorBody = '{"success":false,"error":{"code":"RATE_LIMITED",'
        '"status":429,"message":"usage limit for your plan reached",'
        '"rateLimit":{"window":"weekly","reset":$reset}}}';
    final pool = KeyPool();
    final k = KeyInfo('user_429_weekly');
    pool.add(k);
    final u = makeUpstream(fake, pool, maxAttempts: 3);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000011',
    );
    expect(result.status, 429);
    // reset 还有 3 小时 → 冷却 ≈3h,而不是 weekly 默认 7 天,更不是 30 天
    expect(k.cooldownSeconds, inInclusiveRange(2 * 3600, 3 * 3600 + 5));
    expect(k.blockedReason, contains('429 weekly'));
    // 付费模型的 429 不该连带挡住免费模型
    expect(k.isBlockedFor(freeModel: false), isTrue);
    expect(k.isBlockedFor(freeModel: true), isFalse);
  });

  test('5xx 重试后耗尽', () async {
    fake.status = 500;
    final pool = KeyPool();
    pool.add(KeyInfo('user_500_a'));
    pool.add(KeyInfo('user_500_b'));
    final u = makeUpstream(fake, pool, maxAttempts: 3);

    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000007',
    );
    expect(result.status, 500);
    expect(result.attempts, 3);
  });

  test('连接被拒:网络错误重试到耗尽', () async {
    final pool = KeyPool();
    pool.add(KeyInfo('user_net_a'));
    final u = CcUpstream(
      pool: pool,
      device: DeviceProfile(),
      maxAttempts: 2,
      retryInterval: const Duration(milliseconds: 10),
      // 一个必然拒连的端口
      upstreamOrigin: 'http://127.0.0.1:1',
    );
    u.configureClient();
    final result = await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'sess-uuid-0000-0000-000000000008',
    );
    expect(result.ok, false);
    expect(result.attempts, 2);
  });

  test('指纹 + lifecycle 预请求带上 CLI 头,且每 Key 只初始化一次', () async {
    final fake2 = FakeCcUpstream();
    await fake2.start();
    addTearDown(fake2.stop);
    final pool = KeyPool();
    pool.add(KeyInfo('user_init_a'));
    final u = makeUpstream(fake2, pool, maxAttempts: 2);

    await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: '11111111-2222-4333-8444-555555555555',
    );
    await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: '11111111-2222-4333-8444-555555555555',
    );
    // 2 次生成请求;fingerprint + lifecycle 只在第一次发(节流 8h)
    expect(fake2.requests, 4);
    expect(fake2.paths, containsAll([
      '/v1/fingerprint/record',
      '/v1/lifecycle-events',
      '/v1/generate',
    ]));
    expect(fake2.seenVersions, everyElement(CcDefaults.protocolVersion));
    // 再调一次 ensureInitialized 不应再发(节流期内)
    await u.ensureInitialized('user_init_a');
    expect(fake2.requests, 4);
  });

  test('信封 threadId 仅在 sessionId 是合法 UUID 时插入', () async {
    final fake3 = FakeCcUpstream();
    await fake3.start();
    addTearDown(fake3.stop);
    final pool = KeyPool();
    pool.add(KeyInfo('user_thread_a'));
    final u = makeUpstream(fake3, pool);

    await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: '11111111-2222-4333-8444-555555555555',
    );
    expect(
      fake3.seenSessionIds.where((s) => s.isNotEmpty).first,
      '11111111-2222-4333-8444-555555555555',
    );

    await u.forwardGenerate(
      ccBody: simpleEnvelope(),
      sessionId: 'not-a-uuid-session',
    );
    expect(fake3.seenSessionIds.last, 'not-a-uuid-session');
  });
}