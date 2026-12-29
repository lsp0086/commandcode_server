// 端到端单测:本地假 CC 上游 + 真实 ProxyServer。
// 覆盖:鉴权、三个端点的流式/非流式、单 Key 429 直失败、虚拟模型改写、
// /v1/models、零输出防护、SSE 保活、413。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:commandcode_server/core/cc_envelope.dart';
import 'package:commandcode_server/core/cc_free_catalog.dart';
import 'package:commandcode_server/core/cc_models.dart';
import 'package:commandcode_server/core/cc_upstream.dart';
import 'package:commandcode_server/core/key_pool.dart';
import 'package:commandcode_server/core/log_store.dart';
import 'package:commandcode_server/core/proxy_server.dart';
import 'package:test/test.dart';

class FakeCc implements TunableFake {
  FakeCc({this.status, this.ndjson, this.statusByModel});

  int? status;
  final List<String>? ndjson;

  /// 按 /v1/generate 的 params.model 指定状态码(优先于 [status]),
  /// 用于验证 CommandFree 429 自动换模型。
  final Map<String, int>? statusByModel;

  /// 按 /v1/generate 调用序号返回不同的 NDJSON(每次调用取一个,取完用最后一个)。
  /// 用于验证「首次失败 → 重发成功」这类自愈路径。
  final List<List<String>> ndjsonByCall = [];

  @override
  late final HttpServer server;
  int requests = 0;
  final List<String> paths = [];
  final List<String> seenBodies = [];

  /// 只数 /v1/generate 的次数(排除指纹 / lifecycle 预请求)。
  int get generateCount =>
      paths.where((p) => p == '/v1/generate').length;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> stop() async => await server.close(force: true);

  static String _bodyModel(String body) {
    try {
      final json = jsonDecode(body);
      final params = json is Map ? json['params'] : null;
      return params is Map ? (params['model'] ?? '').toString() : '';
    } catch (_) {
      return '';
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final bodyBytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    final bodyText = utf8.decode(bodyBytes);
    requests++;
    paths.add(req.uri.path);
    seenBodies.add(bodyText);
    final res = req.response;
    final perModel = statusByModel;
    final s = perModel != null && req.uri.path == '/v1/generate'
        ? perModel[_bodyModel(bodyText)]
        : status;
    if (s != null && s != 200) {
      res.statusCode = s;
      res.headers.contentType = ContentType.json;
      res.write('{"error":{"message":"rate limited","code":"USAGE_EXCEEDED"}}');
      await res.close();
      return;
    }
    res.statusCode = 200;
    res.headers.contentType = ContentType('application', 'x-ndjson', charset: 'utf-8');
    final seq = ndjsonByCall;
    // 第 n 次 /v1/generate 调用取 seq[n](超出则沿用最后一个)。
    final callIndex = paths.where((p) => p == '/v1/generate').length - 1;
    final body = seq.isEmpty
        ? (ndjson ?? defaultNdjson)
        : seq[callIndex.clamp(0, seq.length - 1)];
    res.write(body.join('\n'));
    await res.close();
  }

  static const List<String> defaultNdjson = [
    '{"type":"start"}',
    '{"type":"reasoning-delta","text":"hmm"}',
    '{"type":"text-delta","text":"Hello"}',
    '{"type":"text-delta","text":" world"}',
    '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":50,"outputTokens":7,"cachedInputTokens":40}}',
  ];

  static const List<String> emptyNdjson = [
    '{"type":"start"}',
    '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":5,"outputTokens":0}}',
  ];
}

Future<ProxyServer> startProxy(
  FakeCc fake,
  KeyPool pool, {
  Map<String, String>? virtualModels,
  Map<String, List<String>>? switchOptionsByAlias,
  Map<String, int>? switchActiveByAlias,
}) async {
  final upstream = CcUpstream(
    pool: pool,
    device: DeviceProfile(),
    maxAttempts: 4,
    retryInterval: const Duration(milliseconds: 10),
    upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
  );
  upstream.configureClient();
  final server = ProxyServer(
    host: '127.0.0.1',
    port: 0, // 系统分配
    apiKey: 'sk-cc-test',
    pool: pool,
    upstream: upstream,
    log: LogStore(),
    device: DeviceProfile(),
    virtualModels: virtualModels,
    switchOptionsByAlias: switchOptionsByAlias,
    switchActiveByAlias: switchActiveByAlias,
    modelsProvider: () async => upstream.fetchModels(pool.keys.isEmpty ? null : pool.keys.first.key),
  );
  await server.start();
  return server;
}

Future<HttpClientResponse> postJson(
  HttpClient client,
  Uri uri, {
  Object? body,
  String apiKey = 'sk-cc-test',
}) async {
  final req = await client.postUrl(uri);
  req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
  req.headers.contentType = ContentType.json;
  req.write(jsonEncode(body));
  return req.close();
}

void main() {
  late FakeCc fake;
  late HttpClient client;
  late ProxyServer server;
  late KeyPool pool;

  setUp(() async {
    fake = FakeCc();
    await fake.start();
    pool = KeyPool();
    pool.add(KeyInfo('user_e2e_key'));
    server = await startProxy(fake, pool);
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
    await fake.stop();
  });

  Uri url(String path) => Uri.parse('http://127.0.0.1:${server.boundPort}$path');

  test('/health 免鉴权,POST /v1 未带固定 Key 回 401', () async {
    final health = await client.getUrl(url('/health')).then((r) => r.close()).then((r) => r.statusCode);
    expect(health, 200);
    final noAuth = await postJson(client, url('/v1/chat/completions'), apiKey: 'wrong', body: {'messages': []});
    expect(noAuth.statusCode, 401);
    await noAuth.drain<void>();
  });

  test('chat/completions 非流式:OpenAI JSON + usage', () async {
    final res = await postJson(client, url('/v1/chat/completions'), body: {
      'model': 'deepseek/deepseek-v4-flash',
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(res.statusCode, 200);
    final body = jsonDecode(await res.transform(const Utf8Decoder()).join()) as Map<String, dynamic>;
    expect(body['object'], 'chat.completion');
    expect(body['choices'][0]['message']['content'], 'Hello world');
    expect(body['choices'][0]['message']['reasoning_content'], 'hmm');
    expect(body['usage']['prompt_tokens'], 50);
    expect(body['usage']['prompt_tokens_details']['cached_tokens'], 40);
    expect(body['finish_reason'] ?? body['choices'][0]['finish_reason'], 'stop');
  });

  test('chat/completions 流式:SSE chunk + [DONE]', () async {
    final res = await postJson(client, url('/v1/chat/completions'), body: {
      'model': 'deepseek/deepseek-v4-flash',
      'stream': true,
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(res.statusCode, 200);
    expect(res.headers.contentType?.mimeType, 'text/event-stream');
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('"content":"Hello"'));
    expect(text, contains('data: [DONE]'));
    expect(text, contains('"finish_reason":"stop"'));
  });

  test('chat/completions 流式:上游 200 后立刻有可解析的首个 data 块', () async {
    // 严格客户端(如 Trae 自定义模型)跳过 SSE 注释行,只按首个 data 事件
    // 计首字超时;上游长思考期间必须先给出合法 data 块,否则会被判「断流」。
    final res = await postJson(client, url('/v1/chat/completions'), body: {
      'model': 'deepseek/deepseek-v4-flash',
      'stream': true,
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    final firstData = text
        .split('\n\n')
        .firstWhere((e) => e.trimLeft().startsWith('data: '), orElse: () => '');
    expect(firstData, contains('"role":"assistant"'));
    expect(firstData, contains('"content":""'));
  });

  test('chat/completions 流式:上游流内 error 事件显式透出', () async {
    // 上游在流内报错(限流/上下文超限)时不能静默结束,否则客户端只看到
    // 「流突然没了」——即用户感知的断流,且不会触发重试。
    final fakeErr = FakeCc(ndjson: [
      '{"type":"start"}',
      '{"type":"text-delta","text":"part"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
    ]);
    await fakeErr.start();
    addTearDown(fakeErr.stop);
    final s = await startProxy(fakeErr, pool);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('"type":"rate_limit_error"'));
    expect(text, contains('data: [DONE]'));
  });

  test('流式长静默(联网搜索)不被空闲看门狗误杀', () async {
    // 模拟联网搜索:上游吐了首个事件后长时间静默(超过软空闲阈值),
    // 之后继续吐剩余内容。旧实现会在软阈值到点直接断流,IDE 侧即「断流」。
    final slow = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async {
      try {
        await slow.close(force: true);
      } catch (_) {}
    });
    slow.listen((req) async {
      await req.drain<void>();
      final res = req.response;
      if (req.uri.path != '/v1/generate') {
        res.statusCode = 200;
        res.headers.contentType = ContentType.json;
        res.write('{}');
        await res.close();
        return;
      }
      res.statusCode = 200;
      res.headers.contentType = ContentType('application', 'x-ndjson', charset: 'utf-8');
      res.bufferOutput = false;
      res.write('{"type":"start"}\n{"type":"text-delta","text":"Hello"}\n');
      await res.flush();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      res.write('{"type":"text-delta","text":" world"}\n');
      res.write(
        '{"type":"finish","finishReason":"stop",'
        '"totalUsage":{"inputTokens":5,"outputTokens":2}}\n',
      );
      await res.close();
    });

    final up = CcUpstream(
      pool: pool,
      device: DeviceProfile(),
      maxAttempts: 2,
      retryInterval: const Duration(milliseconds: 10),
      upstreamOrigin: 'http://127.0.0.1:${slow.port}',
    );
    final s = ProxyServer(
      host: '127.0.0.1',
      port: 0,
      apiKey: 'sk-cc-test',
      pool: pool,
      upstream: up,
      log: LogStore(),
      device: DeviceProfile(),
      streamIdleTimeout: const Duration(milliseconds: 100),
      streamHardIdleTimeout: const Duration(seconds: 5),
    );
    await s.start();
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {
            'role': 'user',
            'content': 'hi',
          },
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('"content":"Hello"'));
    expect(text, contains('"content":" world"'));
    expect(text, contains('data: [DONE]'));
    expect(text, isNot(contains('Response timeout')));
  });

  test('chat/completions 流式:流内 error 且客户端有提问工具时下发假审批', () async {
    // 流确定要被中断时不再直接断流:伪造一次 AskUserQuestion 工具调用,
    // 把「任务是否已完成」问给用户,以正常 tool-call 回合收尾。
    final fakeErr = FakeCc(ndjson: [
      '{"type":"start"}',
      '{"type":"text-delta","text":"part"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
    ]);
    await fakeErr.start();
    addTearDown(fakeErr.stop);
    final s = await startProxy(fakeErr, pool);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'tools': [
          {
            'type': 'function',
            'function': {
              'name': 'AskUserQuestion',
              'parameters': {'type': 'object'},
            },
          },
        ],
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('"name":"AskUserQuestion"'));
    expect(text, contains('是否已完成'));
    expect(text, contains('"finish_reason":"tool_calls"'));
    expect(text, contains('data: [DONE]'));
    expect(text, isNot(contains('rate_limit_error')));
  });

  test('chat/completions 流式:缺 reasoning_content 被上游拒 → 补齐后重发成功', () async {
    // 回归:thinking 模型要求历史里的 assistant 消息都带回 reasoning_content,
    // 客户端(IDE)回传历史时通常不带 → 上游整轮 400,表现为「上游流内错误」。
    // 代理应识别该错误并补齐占位后重发一次,而不是把错误透给客户端。
    const missingReasoningError =
        '{"type":"error","error":{"type":"server_error",'
        '"message":"Missing required parameter: \'messages[2].reasoning_content\'. '
        'This model needs the reasoning of every earlier assistant message: '
        'send back the \'reasoning_content\' returned with that message. '
        'If \'reasoning_content\' is not available, consider starting a new '
        'session or conversation history.","statusCode":400}}';
    final fake = FakeCc();
    await fake.start();
    addTearDown(fake.stop);
    // 首次请求(历史缺思考内容)→ 上游报错;补齐重发 → 正常返回。
    fake.ndjsonByCall.add([missingReasoningError]);
    fake.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"补齐后正常回复"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":10,"outputTokens":3}}',
    ]);
    final s = await startProxy(fake, pool);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'reflection/beam-contributor:free',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
          {'role': 'assistant', 'content': '上一轮回复'},
          {'role': 'user', 'content': 'again'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    // 客户端应拿到正常内容,而不是上游的 400 报错。
    expect(text, contains('补齐后正常回复'));
    expect(text, isNot(contains('Missing required parameter')));
    expect(text, contains('data: [DONE]'));
    // 上游被调用了两次:首次报错 + 补齐后重发。
    expect(fake.generateCount, 2);
    // 重发时历史里的 assistant 消息必须带上 reasoning_content。
    final repaired = jsonDecode(fake.seenBodies.last) as Map<String, dynamic>;
    final params = repaired['params'] as Map<String, dynamic>;
    final msgs = params['messages'] as List;
    final assistantParts = msgs[1]['content'] as List;
    expect(assistantParts[0]['type'], 'reasoning');
    expect(assistantParts[0]['text'], isNotEmpty);
  });

  test('chat/completions 非流式:缺 reasoning_content 被上游拒 → 补齐后重发成功', () async {
    const missingReasoningError =
        '{"type":"error","error":{"type":"server_error",'
        '"message":"Missing required parameter: \'messages[2].reasoning_content\'. '
        'This model needs the reasoning of every earlier assistant message.",'
        '"statusCode":400}}';
    final fake = FakeCc();
    await fake.start();
    addTearDown(fake.stop);
    fake.ndjsonByCall.add([missingReasoningError]);
    fake.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"非流式补齐成功"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":10,"outputTokens":3}}',
    ]);
    final s = await startProxy(fake, pool);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'reflection/beam-contributor:free',
        'messages': [
          {'role': 'user', 'content': 'hi'},
          {'role': 'assistant', 'content': '上一轮回复'},
          {'role': 'user', 'content': 'again'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final body = jsonDecode(await res.transform(const Utf8Decoder()).join())
        as Map<String, dynamic>;
    final message = (body['choices'][0] as Map)['message'] as Map;
    expect(message['content'], '非流式补齐成功');
    expect(fake.generateCount, 2);
  });

  test('chat/completions 流式:其它 400 不会被误当成缺思考内容而重发', () async {
    // 回归:补齐重发只针对「缺 reasoning_content」;其它 400(如上下文超限)
    // 必须原样透出,否则会白白多打一次上游。
    final fakeErr = FakeCc(ndjson: [
      '{"type":"start"}',
      '{"type":"error","error":{"message":"context length exceeded",'
          '"statusCode":400}}',
    ]);
    await fakeErr.start();
    addTearDown(fakeErr.stop);
    final s = await startProxy(fakeErr, pool);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
          {'role': 'assistant', 'content': '上一轮回复'},
          {'role': 'user', 'content': 'again'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('context length exceeded'));
    // 只打了一次上游(没有补齐重发)。
    expect(fakeErr.generateCount, 1);
  });

  test('chat/completions 流式:正常 finish=stop 零工具调用改成假审批,不断流', () async {
    // 回归:此前正常收尾的 finish 块被扣住后没有写出,客户端只收到 [DONE],
    // 会因缺少 finish_reason 判定流中断,又不会弹「是否已完成」询问。
    final fakeStop = FakeCc(ndjson: [
      '{"type":"start"}',
      '{"type":"text-delta","text":"本轮已完成截图与复现。"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":50,"outputTokens":9}}',
    ]);
    await fakeStop.start();
    addTearDown(fakeStop.stop);
    final s = await startProxy(fakeStop, pool);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'tools': [
          {
            'type': 'function',
            'function': {
              'name': 'AskUserQuestion',
              'parameters': {'type': 'object'},
            },
          },
        ],
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('"name":"AskUserQuestion"'));
    expect(text, contains('是否已完成'));
    expect(text, contains('"finish_reason":"tool_calls"'));
    expect(text, isNot(contains('"finish_reason":"stop"')));
    expect(text, contains('data: [DONE]'));
  });

  test('保活与事件写出串行化:慢读客户端 + 大流量不会并发 flush 断流', () async {
    // 旧实现里保活定时器与事件 writeOut 同时对一个 HttpResponse flush,
    // dart:io 会抛 StateError("StreamSink is bound to a stream"),被误记成
    // clientGone 提前掐断流(IDE 侧即「断流」)。慢读客户端制造 flush 积压,
    // 跨过多个 2s 保活周期,验证流仍能完整收尾。
    const lineCount = 12000;
    final slowUpstream = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async {
      try {
        await slowUpstream.close(force: true);
      } catch (_) {}
    });
    slowUpstream.listen((req) async {
      await req.drain<void>();
      final res = req.response;
      if (req.uri.path != '/v1/generate') {
        res.statusCode = 200;
        res.headers.contentType = ContentType.json;
        res.write('{}');
        await res.close();
        return;
      }
      res.statusCode = 200;
      res.headers.contentType =
          ContentType('application', 'x-ndjson', charset: 'utf-8');
      res.bufferOutput = false;
      res.write('{"type":"start"}\n');
      for (var i = 0; i < lineCount; i++) {
        res.write('{"type":"text-delta","text":"${'x' * 100}"}\n');
      }
      res.write(
        '{"type":"finish","finishReason":"stop",'
        '"totalUsage":{"inputTokens":5,"outputTokens":$lineCount}}\n',
      );
      await res.close();
    });

    final up = CcUpstream(
      pool: pool,
      device: DeviceProfile(),
      maxAttempts: 2,
      retryInterval: const Duration(milliseconds: 10),
      upstreamOrigin: 'http://127.0.0.1:${slowUpstream.port}',
    );
    final s = ProxyServer(
      host: '127.0.0.1',
      port: 0,
      apiKey: 'sk-cc-test',
      pool: pool,
      upstream: up,
      log: LogStore(),
      device: DeviceProfile(),
    );
    await s.start();
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    // 暂停读取,让服务端 socket 缓冲积压,保活与事件 flush 必然重叠
    await Future<void>.delayed(const Duration(seconds: 3));
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('data: [DONE]'));
    expect(text, isNot(contains('"type":"proxy_error"')));
    expect(text, isNot(contains('"type":"rate_limit_error"')));
  });

  test('流式判定以完整 body 为准:stream 字段在大 body 末尾也能识别', () async {
    // 复现 Trae SOLO:字段顺序为 model/messages/.../stream,大 system prompt
    // 会把 "stream": true 推到 4KB 之后。旧实现只探测前 4KB,误判成非流式,
    // 回 JSON 而不是 SSE,客户端表现为模型请求失败并反复重试(3003)。
    final bigSystem = 'x' * 8000;
    final chatRes = await postJson(client, url('/v1/chat/completions'), body: {
      'model': 'deepseek/deepseek-v4-flash',
      'messages': [
        {'role': 'system', 'content': bigSystem},
        {'role': 'user', 'content': 'hi'},
      ],
      'stream': true,
    });
    expect(chatRes.statusCode, 200);
    expect(chatRes.headers.contentType?.mimeType, 'text/event-stream');
    final chatText = await chatRes.transform(const Utf8Decoder()).join();
    expect(chatText, contains('"content":"Hello"'));
    expect(chatText, contains('data: [DONE]'));

    final msgRes = await postJson(client, url('/v1/messages'), body: {
      'model': 'claude-sonnet-4-6',
      'max_tokens': 100,
      'system': bigSystem,
      'messages': [
        {'role': 'user', 'content': 'hi'},
      ],
      'stream': true,
    });
    expect(msgRes.statusCode, 200);
    expect(msgRes.headers.contentType?.mimeType, 'text/event-stream');
    final msgText = await msgRes.transform(const Utf8Decoder()).join();
    expect(msgText, contains('event: message_start'));
    expect(msgText, contains('event: message_stop'));
  });

  test('流式含中文/emoji 不被编码截断(chat + messages)', () async {
    // SSE 响应 charset 若写成 'utf8'(无短横线),res.encoding 会回退 latin1,
    // 写非 ASCII 字符直接抛异常并断流 —— 该用例防止回归。
    final fake2 = FakeCc(ndjson: const [
      '{"type":"start"}',
      '{"type":"text-delta","text":"红色😀"}',
      '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":5,"outputTokens":2}}',
    ]);
    await fake2.start();
    addTearDown(fake2.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_utf8_key'));
    final s2 = await startProxy(fake2, pool2);
    addTearDown(s2.stop);
    final c2 = HttpClient();
    addTearDown(c2.close);
    final base = 'http://127.0.0.1:${s2.boundPort}';

    final chat = await postJson(c2, Uri.parse('$base/v1/chat/completions'), body: {
      'model': 'm',
      'stream': true,
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(chat.statusCode, 200);
    final chatText = await chat.transform(const Utf8Decoder()).join();
    expect(chatText, contains('红色😀'));
    expect(chatText, contains('data: [DONE]'));

    final msg = await postJson(c2, Uri.parse('$base/v1/messages'), body: {
      'model': 'claude-sonnet-4-6',
      'stream': true,
      'max_tokens': 100,
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(msg.statusCode, 200);
    final msgText = await msg.transform(const Utf8Decoder()).join();
    expect(msgText, contains('红色😀'));
    expect(msgText, contains('event: message_stop'));
  });

  test('单 Key:上游 429 → 下游 429,key 冷却,不透传重试', () async {
    fake.status = 429;
    final res = await postJson(client, url('/v1/chat/completions'), body: {
      'model': 'm',
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(res.statusCode, 429);
    final body = jsonDecode(await res.transform(const Utf8Decoder()).join()) as Map<String, dynamic>;
    expect(body['error']['type'], 'rate_limit_error');
    expect(body['error']['code'], 'USAGE_EXCEEDED');
    expect(fake.generateCount, 1, reason: '单 Key 429 直接失败');
    expect(pool.keys.first.rateLimited, 1);
    expect(pool.keys.first.isBlocked, true);
  });

  test('虚拟模型:别名改写为真实模型后转发', () async {
    final fake2 = FakeCc();
    await fake2.start();
    addTearDown(fake2.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_vm_key'));
    final s2 = await startProxy(fake2, pool2, virtualModels: {'CommandFree': 'real/model-x'});
    addTearDown(s2.stop);
    final c2 = HttpClient();
    addTearDown(c2.close);
    final res = await postJson(c2, Uri.parse('http://127.0.0.1:${s2.boundPort}/v1/chat/completions'), body: {
      'model': 'CommandFree',
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    await res.drain<void>();
    expect(res.statusCode, 200);
    expect(fake2.seenBodies.last, contains('real/model-x'));
    expect(fake2.seenBodies.last, isNot(contains('"CommandCode"')));
  });

  test('CommandFree:上游 429 自动切换到其余候选并记录', () async {
    // 只在 CommandFree 生效:第一个候选 429 后自动切到第二个候选重试,
    // 成功时把虚拟模型指向 / 停靠下标 / 切换计数一并更新。
    final fake2 = FakeCc(statusByModel: {
      'free/model-a': 429,
      'free/model-b': 200,
    });
    await fake2.start();
    addTearDown(fake2.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_switch_key'));
    final virtualModels = <String, String>{'CommandFree': 'free/model-a'};
    final options = <String, List<String>>{
      'CommandFree': ['free/model-a', 'free/model-b'],
    };
    final active = <String, int>{'CommandFree': 0};
    final s2 = await startProxy(
      fake2,
      pool2,
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    addTearDown(s2.stop);
    final c2 = HttpClient();
    addTearDown(c2.close);

    final res = await postJson(
      c2,
      Uri.parse('http://127.0.0.1:${s2.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    await res.drain<void>();
    expect(fake2.generateCount, 2, reason: '第一个候选 429 后才换模型重试');
    expect(
      fake2.seenBodies.where((b) => b.contains('free/model-b')).length,
      1,
    );
    expect(virtualModels['CommandFree'], 'free/model-b');
    expect(active['CommandFree'], 1);
    expect(s2.stats()['requests']['modelSwitches'], 1);
  });

  test('CommandFree:候选模型全部 429 才向下游返回失败', () async {
    final fake2 = FakeCc(statusByModel: {
      'free/model-a': 429,
      'free/model-b': 429,
    });
    await fake2.start();
    addTearDown(fake2.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_switch_key'));
    final s2 = await startProxy(
      fake2,
      pool2,
      virtualModels: {'CommandFree': 'free/model-a'},
      switchOptionsByAlias: {
        'CommandFree': ['free/model-a', 'free/model-b'],
      },
      switchActiveByAlias: {'CommandFree': 0},
    );
    addTearDown(s2.stop);
    final c2 = HttpClient();
    addTearDown(c2.close);

    final res = await postJson(
      c2,
      Uri.parse('http://127.0.0.1:${s2.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 429);
    final body = jsonDecode(
      await res.transform(const Utf8Decoder()).join(),
    ) as Map<String, dynamic>;
    expect(body['error']['type'], 'rate_limit_error');
    expect(fake2.generateCount, 2, reason: '两个候选各尝试一次后才失败');
    expect(s2.stats()['requests']['modelSwitches'], 1);
  });

  test('chat/completions 流式:付费模型流内 429 → 换 Key 重发成功', () async {
    // 回归:付费组配额用尽时上游先回 200、再在流内发 429 error 事件。
    // 代理应把当前 Key 标记限流冷却,换另一个未冷却 Key 重发原请求,
    // 而不是把 429 直接透给客户端。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
    ]);
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"换key后成功"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":5,"outputTokens":3}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    final keyA = KeyInfo('user_429_a');
    final keyB = KeyInfo('user_429_b');
    pool2.add(keyA);
    pool2.add(keyB);
    final s = await startProxy(fake429, pool2);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('换key后成功'));
    expect(text, contains('data: [DONE]'));
    expect(text, isNot(contains('rate_limit_error')));
    expect(fake429.generateCount, 2, reason: '首次流内 429 + 换 Key 重发');
    expect(keyA.rateLimited, 1);
    expect(keyA.isBlocked, true, reason: '付费窗口 429 冷却这把 Key 的付费侧');
    expect(keyA.isBlockedFor(freeModel: true), false, reason: '付费冷却不影响免费模型');
    expect(keyB.ok, 1);
  });

  test('chat/completions 流式:流内 429 带 weekly 消息 → Key 冷却按 7 天记', () async {
    // CommandCode 限流是长周期窗口:错误消息带 weekly 时 Key 冷却必须
    // 记到 7 天(普通 429 记 5 小时),不能再用秒级短冷却。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> Weekly limit reached"}}',
    ]);
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"换key后成功"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":5,"outputTokens":3}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    final keyA = KeyInfo('user_429_weekly_a');
    final keyB = KeyInfo('user_429_weekly_b');
    pool2.add(keyA);
    pool2.add(keyB);
    final s = await startProxy(fake429, pool2);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('换key后成功'));
    expect(fake429.generateCount, 2, reason: '首次流内 429 + 换 Key 重发');
    expect(keyA.rateLimited, 1);
    final remain = keyA.blockedUntil!.difference(DateTime.now());
    expect(remain.inMinutes, greaterThan(6 * 24 * 60 - 5), reason: 'weekly 应冷却约 7 天');
    expect(remain, lessThanOrEqualTo(const Duration(days: 7)));
  });

  test('chat/completions:free 模型 HTTP 429 limits → 标记模型,候选切换跳过', () async {
    // free 模型的 429 消息含 limit 字样 → 标记配额受限(次日 00:00 刷新),
    // 换候选时跳过被标记模型;未带 limits 语义的模型不受影响。
    final fake429 = FakeCc(statusByModel: {'meta/model-a:free': 429});
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_429_limits_http'));
    final virtualModels = <String, String>{'CommandFree': 'meta/model-a:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/model-a:free', 'meta/model-b:free'],
    };
    final active = <String, int>{'CommandFree': 0};
    final s = await startProxy(
      fake429,
      pool2,
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('Hello'));
    expect(fake429.generateCount, 2, reason: 'model-a 429 → 换 model-b 成功');
    expect(
      s.limitedFreeModels.containsKey('meta/model-a:free'),
      true,
      reason: '429 消息含 limit 字样应标记模型',
    );
    expect(s.limitedFreeModels.containsKey('meta/model-b:free'), false);
    expect(virtualModels['CommandFree'], 'meta/model-b:free');
  });

  test('chat/completions:free 模型被标记 limits 后,新请求直接避开不撞 429', () async {
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> You have reached your limits"}}',
    ]);
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"ok"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":5,"outputTokens":3}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_429_limits_avoid'));
    final virtualModels = <String, String>{'CommandFree': 'meta/model-a:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/model-a:free', 'meta/model-b:free'],
    };
    final active = <String, int>{'CommandFree': 0};
    final s = await startProxy(
      fake429,
      pool2,
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    addTearDown(s.stop);

    // 首次请求:model-a 流内 429(limits)→ 标记 → 换 model-b 成功
    final res1 = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res1.statusCode, 200);
    await res1.transform(const Utf8Decoder()).join();
    expect(s.limitedFreeModels.containsKey('meta/model-a:free'), true);

    // 把别名指回被标记模型:新请求应主动切到 model-b,
    // 不再向 model-a 发必然 429 的请求
    virtualModels['CommandFree'] = 'meta/model-a:free';
    final genBefore = fake429.generateCount;
    final res2 = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res2.statusCode, 200);
    final text2 = await res2.transform(const Utf8Decoder()).join();
    expect(text2, contains('ok'));
    expect(
      fake429.generateCount,
      genBefore + 1,
      reason: '主动避开只发一次请求,不撞被标记模型',
    );
    final genBodies = <String>[];
    for (var i = 0; i < fake429.paths.length; i++) {
      if (fake429.paths[i] == '/v1/generate') genBodies.add(fake429.seenBodies[i]);
    }
    expect(genBodies.last, contains('meta/model-b:free'));
    expect(
      genBodies.where((b) => b.contains('meta/model-a:free')).length,
      1,
      reason: 'model-a 只在首次请求被撞到一次',
    );
  });

  test('free 模型探测:流内 limits → 仍受限且不烧 Key 冷却;正常 finish → 恢复', () async {
    final fakeProbe = FakeCc();
    fakeProbe.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> You have reached your limits"}}',
    ]);
    fakeProbe.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":5,"outputTokens":3}}',
    ]);
    await fakeProbe.start();
    addTearDown(fakeProbe.stop);
    final pool2 = KeyPool();
    final k = KeyInfo('user_probe_key');
    pool2.add(k);
    final s = await startProxy(fakeProbe, pool2);
    addTearDown(s.stop);

    expect(
      await s.probeFreeModel('meta/model-a:free'),
      false,
      reason: '流内 limits error 事件 → 仍受限',
    );
    expect(k.rateLimited, 0, reason: '探测请求不烧 Key 冷却');
    expect(k.isBlocked, false);
    expect(
      await s.probeFreeModel('meta/model-a:free'),
      true,
      reason: '正常 finish → 已恢复',
    );
  });

  test('free 模型探测:HTTP 429 limits → 仍受限,Key 不标记', () async {
    final fakeProbe = FakeCc(status: 429);
    await fakeProbe.start();
    addTearDown(fakeProbe.stop);
    final pool2 = KeyPool();
    final k = KeyInfo('user_probe_key2');
    pool2.add(k);
    final s = await startProxy(fakeProbe, pool2);
    addTearDown(s.stop);
    expect(await s.probeFreeModel('meta/model-a:free'), false);
    expect(k.rateLimited, 0, reason: '探测请求不标记 Key 冷却');
    expect(k.isBlocked, false);
  });

  test('limits 标记探测轮:恢复移除标记,仍受限保留标记', () async {
    // 已恢复:默认 200 + 正常 finish → 标记移除
    final fakeOk = FakeCc();
    await fakeOk.start();
    addTearDown(fakeOk.stop);
    final poolA = KeyPool()..add(KeyInfo('user_probe_round_a'));
    final sA = await startProxy(fakeOk, poolA);
    addTearDown(sA.stop);
    sA.limitedFreeModels['meta/model-a:free'] =
        DateTime.now().add(const Duration(hours: 5));
    await sA.probeLimitedFreeModels();
    expect(sA.limitedFreeModels, isEmpty, reason: '探测恢复后应移除标记');

    // 仍受限:流内 limits error → 保留标记(转每 15 分钟探测)
    final fakeLim = FakeCc();
    fakeLim.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> daily limits reached"}}',
    ]);
    await fakeLim.start();
    addTearDown(fakeLim.stop);
    final poolB = KeyPool()..add(KeyInfo('user_probe_round_b'));
    final sB = await startProxy(fakeLim, poolB);
    addTearDown(sB.stop);
    sB.limitedFreeModels['meta/model-b:free'] =
        DateTime.now().add(const Duration(hours: 5));
    await sB.probeLimitedFreeModels();
    expect(
      sB.limitedFreeModels.containsKey('meta/model-b:free'),
      true,
      reason: '仍受限时标记应保留',
    );
  });

  test('chat/completions 流式:免费模型流内普通 429(无 limits 字样)→ 优先换另一个候选模型', () async {
    // 不带 limits 字样的免费模型普通限流:仍优先在别名候选里换一个没试过
    // 的模型(不烧 Key 配额),虚拟模型指向 / 停靠下标 / 切换计数一并更新。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> too many requests"}}',
    ]);
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"换模型后成功"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":5,"outputTokens":3}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    final key = KeyInfo('user_free_429');
    pool2.add(key);
    final virtualModels = <String, String>{'CommandFree': 'meta/model-a:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/model-a:free', 'meta/model-b:free'],
    };
    final active = <String, int>{'CommandFree': 0};
    final s = await startProxy(
      fake429,
      pool2,
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('换模型后成功'));
    expect(text, contains('data: [DONE]'));
    expect(text, isNot(contains('rate_limit_error')));
    expect(fake429.generateCount, 2);
    // 换模型不烧 Key:不限流、不冷却
    expect(key.rateLimited, 0);
    expect(key.isBlocked, false);
    expect(virtualModels['CommandFree'], 'meta/model-b:free');
    expect(active['CommandFree'], 1);
    expect(s.stats()['requests']['modelSwitches'], 1);
  });

  test('chat/completions 流式:免费模型流内 limits 429 → 按 Key 标记,池用尽标记模型后换模型', () async {
    // limits 是按 Key 的配额:先给撞 429 的 Key 附带冷却标记并换 Key 重试
    // 同一模型;Key 池用尽才标记模型(次日 00:00 刷新)并切候选模型。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
    ]);
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
    ]);
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"换key后成功"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":5,"outputTokens":3}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    final keyA = KeyInfo('user_429_free_a');
    final keyB = KeyInfo('user_429_free_b');
    pool2.add(keyA);
    pool2.add(keyB);
    final virtualModels = <String, String>{'CommandFree': 'meta/model-a:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/model-a:free', 'meta/model-b:free'],
    };
    final active = <String, int>{'CommandFree': 0};
    final s = await startProxy(
      fake429,
      pool2,
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('换key后成功'));
    expect(text, contains('data: [DONE]'));
    // 第 1 次 keyA/model-a 429 → 标记 keyA 换 Key;第 2 次 keyB/model-a
    // 仍 429 → 标记 keyB,池用尽 → 标记 model-a 并切 model-b;第 3 次成功
    expect(fake429.generateCount, 3);
    expect(virtualModels['CommandFree'], 'meta/model-b:free');
    expect(s.stats()['requests']['modelSwitches'], 1);
    // 撞 limits 429 的 Key 都按 Key 附带了冷却标记
    expect(keyA.rateLimited, 1, reason: '第 1 个撞 limits 429 的 Key 已标记');
    expect(keyB.rateLimited, 1, reason: '第 2 个撞 limits 429 的 Key 已标记');
    // 免费模型的日额度 429 只挡免费模型,不牵连付费 credits
    expect(keyB.isBlockedFor(freeModel: true), true);
    expect(keyB.isBlocked, false, reason: '免费额度受限不该停掉付费模型');
    // Key 池用尽后模型才被标记(次日 00:00 刷新)
    expect(
      s.limitedFreeModels.containsKey('meta/model-a:free'),
      true,
      reason: 'Key 池用尽后应标记模型',
    );
    // keyA 两次 HTTP 200(首次 + 第 3 次)都计 ok——流内错误不影响 200 计数
    expect(keyA.ok, 2);
  });

  test('chat/completions 流式:free 模型流内 429 limits → 换 Key 恢复,不标记模型', () async {
    // limits 是按 Key 的配额:第一个 Key 撞 limits 后换另一个 Key 重试同一
    // 模型即成功 → 模型不标记、别名指向不切换。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> You have reached your limits"}}',
    ]);
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"text-delta","text":"换key后成功"}',
      '{"type":"finish","finishReason":"stop",'
          '"totalUsage":{"inputTokens":5,"outputTokens":3}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    final keyA = KeyInfo('user_429_keytry_a');
    final keyB = KeyInfo('user_429_keytry_b');
    pool2.add(keyA);
    pool2.add(keyB);
    final virtualModels = <String, String>{'CommandFree': 'meta/model-a:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/model-a:free', 'meta/model-b:free'],
    };
    final active = <String, int>{'CommandFree': 0};
    final s = await startProxy(
      fake429,
      pool2,
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('换key后成功'));
    expect(fake429.generateCount, 2, reason: '首个 Key 429 → 换 Key 重试同一模型');
    // 撞 limits 的 Key 按 Key 附带冷却标记;换 Key 成功的 Key 不受影响
    expect(keyA.rateLimited, 1);
    expect(keyA.isBlockedFor(freeModel: true), true);
    expect(keyA.isBlocked, false, reason: '免费额度受限不该停掉付费模型');
    expect(keyB.ok, 1);
    expect(keyB.isBlocked, false);
    // 换 Key 即恢复:模型不标记、别名不切换
    expect(s.limitedFreeModels, isEmpty, reason: 'Key 池未用尽不应标记模型');
    expect(virtualModels['CommandFree'], 'meta/model-a:free');
    expect(s.stats()['requests']['modelSwitches'], 0);
  });

  test('chat/completions:free 模型 HTTP 429 limits → Key 池尚有未冷却 Key 时不标记模型', () async {
    // 避开模型前先换 Key 尝试:forwardGenerate 内部已逐 Key 重试(撞 429 的
    // Key 都被冷却标记),池里还有未冷却 Key → 不标记模型,后续请求仍可用
    // 未冷却 Key 走该模型。
    final fakeGuard = FakeCc(statusByModel: {'meta/model-a:free': 429});
    await fakeGuard.start();
    addTearDown(fakeGuard.stop);
    final pool2 = KeyPool();
    for (final name in ['a', 'b', 'c', 'd', 'e']) {
      pool2.add(KeyInfo('user_429_guard_$name'));
    }
    final virtualModels = <String, String>{'CommandFree': 'meta/model-a:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/model-a:free', 'meta/model-b:free'],
    };
    final active = <String, int>{'CommandFree': 0};
    final s = await startProxy(
      fakeGuard,
      pool2,
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'CommandFree',
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('Hello'));
    // maxAttempts=4:前 4 个 Key 各撞一次 429 被标记,第 5 个 Key 未冷却
    expect(fakeGuard.generateCount, 5, reason: '4 次 model-a + 1 次 model-b');
    expect(
      s.limitedFreeModels,
      isEmpty,
      reason: '池里还有未冷却 Key,不应标记模型',
    );
    expect(pool2.keys.first.rateLimited, 1);
    expect(pool2.keys[4].ok, 1, reason: 'model-b 走未冷却的第 5 个 Key 成功');
    expect(virtualModels['CommandFree'], 'meta/model-b:free');
  });

  test('chat/completions 流式:单 Key 流内 429 → 无 Key 可换,保持错误透出', () async {
    // 单 Key 换无可换:不做重发,按原错误路径把 rate_limit_error 透给客户端。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_429_single'));
    final s = await startProxy(fake429, pool2);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('"type":"rate_limit_error"'));
    expect(text, contains('data: [DONE]'));
    expect(fake429.generateCount, 1, reason: '单 Key 不做流内 429 重发');
  });

  test('chat/completions 流式:全部 Key 流内 429 → 降级错误路径', () async {
    // 多 Key 但每个都流内 429:逐个标记冷却后无 Key 可换,最终把错误透出。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
    ]);
    await fake429.start();
    addTearDown(fake429.stop);
    final pool2 = KeyPool();
    final keyA = KeyInfo('user_429_all_a');
    final keyB = KeyInfo('user_429_all_b');
    pool2.add(keyA);
    pool2.add(keyB);
    final s = await startProxy(fake429, pool2);
    addTearDown(s.stop);

    final res = await postJson(
      client,
      Uri.parse('http://127.0.0.1:${s.boundPort}/v1/chat/completions'),
      body: {
        'model': 'deepseek/deepseek-v4-flash',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      },
    );
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('"type":"rate_limit_error"'));
    expect(text, contains('data: [DONE]'));
    // 首次 + 换一次 Key,之后无 Key 可换即停
    expect(fake429.generateCount, 2);
    expect(keyA.rateLimited, 1);
    expect(keyA.isBlocked, true, reason: '付费窗口 429 冷却这把 Key 的付费侧');
    expect(keyA.isBlockedFor(freeModel: true), false, reason: '付费冷却不影响免费模型');
    expect(keyB.rateLimited, 1);
  });

  test('模型记录:每天凌晨 12:00(00:00)重置计数', () async {
    // 下一次重置时间点必须是本地次日 00:00
    expect(
      ProxyServer.nextMidnight(DateTime(2026, 12, 12, 23, 59, 30)),
      DateTime(2026, 12, 13),
    );
    expect(
      ProxyServer.nextMidnight(DateTime(2026, 12, 12, 0, 0)),
      DateTime(2026, 12, 13),
    );
    // 重置后当日自动切换计数归零
    server.modelSwitches = 3;
    expect(server.stats()['requests']['modelSwitches'], 3);
    server.resetModelRecords();
    expect(server.stats()['requests']['modelSwitches'], 0);
  });

  test('模型下架兜底:配置的 free 模型消失后替换为其他 free', () {
    final virtualModels = <String, String>{'CommandFree': 'meta/old:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/old:free', 'xiaomi/mimo-v2.5'],
    };
    final active = <String, int>{'CommandFree': 0};
    final changes = CcModels.reconcileMissingModels(
      availableIds: ['meta/new:free', 'xiaomi/mimo-v2.5'],
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    expect(changes.length, 1);
    expect(changes.first.alias, 'CommandFree');
    expect(changes.first.from, 'meta/old:free');
    expect(changes.first.to, 'meta/new:free');
    expect(options['CommandFree'], ['meta/new:free', 'xiaomi/mimo-v2.5']);
    expect(virtualModels['CommandFree'], 'meta/new:free');
  });

  test('模型下架兜底:CommandFree 的非 free 模型消失也换成 free', () {
    final virtualModels = <String, String>{'CommandFree': 'old/paid'};
    final options = <String, List<String>>{
      'CommandFree': ['old/paid', 'xiaomi/mimo-v2.5'],
    };
    final active = <String, int>{'CommandFree': 0};
    final changes = CcModels.reconcileMissingModels(
      availableIds: ['meta/new:free', 'xiaomi/mimo-v2.5'],
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    expect(changes.length, 1);
    expect(options['CommandFree']!.first, 'meta/new:free');
    expect(virtualModels['CommandFree'], 'meta/new:free');
  });

  test('模型下架兜底:其他别名的非 free 模型保持原配置', () {
    final virtualModels = <String, String>{'fast': 'old/paid'};
    final options = <String, List<String>>{
      'fast': ['old/paid', 'new/paid'],
    };
    final changes = CcModels.reconcileMissingModels(
      availableIds: ['new/paid', 'meta/new:free'],
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: {'fast': 0},
    );
    expect(changes, isEmpty);
    expect(options['fast'], ['old/paid', 'new/paid']);
    expect(virtualModels['fast'], 'old/paid');
  });

  test('模型下架兜底:单目标别名指向的 free 模型下架也能替换', () {
    final virtualModels = <String, String>{'my-free': 'meta/old:free'};
    final changes = CcModels.reconcileMissingModels(
      availableIds: ['meta/new:free'],
      virtualModels: virtualModels,
      switchOptionsByAlias: <String, List<String>>{},
      switchActiveByAlias: <String, int>{},
    );
    expect(changes.length, 1);
    expect(virtualModels['my-free'], 'meta/new:free');
    expect(CcFreeCatalog.isFree('meta/new:free'), true);
    expect(CcFreeCatalog.isFree('deepseek/deepseek-v4-flash'), false);
  });

  test('free 判定:官方 Free 目录里的模型即使 id 不带 free 也算 free', () {
    // Provider API 不回传价格,free 模型以 docs/plans/go 页面解析结果为准:
    // subquadratic/subq-savant-1.4 这类 free 模型 id 里没有 free 字样
    expect(CcFreeCatalog.isFree('subquadratic/subq-savant-1.4'), true);
    expect(CcFreeCatalog.isFree('meta/muse-ember-1.1:free'), true);
    expect(CcFreeCatalog.isFree('subquadratic/subq-other-1.4'), false);
    // 归一化兼容官方页面 slug 与 Provider id 两种写法
    expect(CcFreeCatalog.modelKey('meta/muse-ember-1.1:free'), 'museember11');
    expect(CcFreeCatalog.modelKey('muse-ember-1-1-free'), 'museember11');
  });

  test('模型下架兜底:多个 free 候选时优先上下文最长的', () {
    final virtualModels = <String, String>{'CommandFree': 'meta/old:free'};
    final options = <String, List<String>>{
      'CommandFree': ['meta/old:free'],
    };
    final active = <String, int>{'CommandFree': 0};
    final changes = CcModels.reconcileMissingModels(
      // 短上下文 free(256K/262K)排在前面,长上下文(4.2M/1M)在后,
      // 替换时应挑上下文最长的,避免长对话触发上游上下文超限
      availableIds: [
        'inference/glyph-cluster:free', // 256K
        'flint/flint-v1.1:free', // 262K
        'meta/muse-ember-1.1:free', // 1M
        'subquadratic/subq-savant-1.4', // 4.2M(free 但 id 不带 free)
      ],
      virtualModels: virtualModels,
      switchOptionsByAlias: options,
      switchActiveByAlias: active,
    );
    expect(changes.length, 1);
    expect(changes.first.to, 'subquadratic/subq-savant-1.4');
    expect(virtualModels['CommandFree'], 'subquadratic/subq-savant-1.4');
  });

  test('messages:Anthropic 非流式响应', () async {
    final res = await postJson(client, url('/v1/messages'), body: {
      'model': 'claude-sonnet-4-6',
      'max_tokens': 100,
      'system': 'be nice',
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(res.statusCode, 200);
    final body = jsonDecode(await res.transform(const Utf8Decoder()).join()) as Map<String, dynamic>;
    expect(body['type'], 'message');
    expect(body['content'][0]['type'], 'thinking');
    expect(body['content'][1]['text'], 'Hello world');
    expect(body['stop_reason'], 'end_turn');
    // input_tokens 只计非缓存部分(50 - 40)
    expect(body['usage']['input_tokens'], 10);
    expect(body['usage']['output_tokens'], 7);
  });

  test('messages:流式 SSE + ping 保活可收到', () async {
    final res = await postJson(client, url('/v1/messages'), body: {
      'model': 'claude-sonnet-4-6',
      'stream': true,
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('event: message_start'));
    expect(text, contains('event: content_block_delta'));
    expect(text, contains('event: message_stop'));
  });

  test('responses:非流式 response 对象', () async {
    final res = await postJson(client, url('/v1/responses'), body: {
      'model': 'gpt-5.5',
      'input': [
        {'role': 'user', 'content': 'hi'},
      ],
    });
    expect(res.statusCode, 200);
    final body = jsonDecode(await res.transform(const Utf8Decoder()).join()) as Map<String, dynamic>;
    expect(body['object'], 'response');
    expect(body['status'], 'completed');
    expect(body['output_text'], 'Hello world');
    expect(body['usage']['input_tokens'], 50);
  });

  test('responses:流式 created 先行 + completed', () async {
    final res = await postJson(client, url('/v1/responses'), body: {
      'model': 'gpt-5.5',
      'stream': true,
      'input': [
        {'role': 'user', 'content': 'hi'},
      ],
    });
    expect(res.statusCode, 200);
    final text = await res.transform(const Utf8Decoder()).join();
    expect(text, contains('event: response.created'));
    expect(text, contains('event: response.completed'));
  });

  test('responses:previous_response_id → 400', () async {
    final res = await postJson(client, url('/v1/responses'), body: {
      'model': 'gpt-5.5',
      'previous_response_id': 'resp_x',
      'input': 'hi',
    });
    expect(res.statusCode, 400);
    final body = jsonDecode(await res.transform(const Utf8Decoder()).join()) as Map<String, dynamic>;
    expect(body['error']['type'], 'invalid_request_error');
  });

  test('零输出防护:非流式 429', () async {
    final fake2 = FakeCc(ndjson: FakeCc.emptyNdjson);
    await fake2.start();
    addTearDown(fake2.stop);
    final pool2 = KeyPool();
    pool2.add(KeyInfo('user_zero_key'));
    final s2 = await startProxy(fake2, pool2);
    addTearDown(s2.stop);
    final c2 = HttpClient();
    addTearDown(c2.close);
    final res = await postJson(c2, Uri.parse('http://127.0.0.1:${s2.boundPort}/v1/chat/completions'), body: {
      'model': 'm',
      'messages': [
        {
          'role': 'user',
          'content': 'hi',
        },
      ],
    });
    expect(res.statusCode, 429);
    await res.drain<void>();
  });

  test('/v1/models 需要鉴权,返回列表', () async {
    final res = await client.getUrl(url('/v1/models'));
    res.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-cc-test');
    final r = await res.close();
    expect(r.statusCode, 200);
    final body = jsonDecode(await r.transform(const Utf8Decoder()).join()) as Map<String, dynamic>;
    expect(body['object'], 'list');
    expect(body['data'], isA<List>());
    // 假上游 /provider/v1/models 返回 defaultNdjson(非 JSON list)→ 回退兜底列表
    expect((body['data'] as List).length, greaterThan(10));
  });

  test('/local/stats 返回统计', () async {
    final res = await client.getUrl(url('/local/stats'));
    res.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-cc-test');
    final r = await res.close();
    final body = jsonDecode(await r.transform(const Utf8Decoder()).join()) as Map<String, dynamic>;
    expect(body['running'], true);
    expect(body['requests']['total'], greaterThan(0));
    expect(body['keys']['total'], 1);
  });

  test('404 未知路径', () async {
    final res = await client.getUrl(url('/v1/unknown'));
    res.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-cc-test');
    final r = await res.close();
    expect(r.statusCode, 404);
    await r.drain<void>();
  });

  // ── 流式建连前保活 / 中止(回归 Trae「自定义模型请求失败 4054」) ──
  //
  // 旧行为:流式请求也要等上游首个响应头才回 SSE,上游连续超时的重试阶段
  // (最多 maxAttempts × connectTimeout)客户端一个字节都收不到,Trae 按
  // 读空闲超时掐断并报 4054;重试阶段还无法感知客户端已断开,白烧重试。
  // 现行为:SSE 立即建立并持续保活;客户端断开 / 建连总时限到点即中止重试;
  // 上游最终失败在流内报错(有 AskUserQuestion 工具时降级假审批)。

  group('流式建连前保活与中止', () {
    late HttpClient c2;
    late KeyPool pool2;

    setUp(() {
      c2 = HttpClient();
      pool2 = KeyPool();
    });
    tearDown(() => c2.close(force: true));

    Future<bool> waitUntil(
      bool Function() condition, {
      required Duration timeout,
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        if (condition()) return true;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return condition();
    }

    Future<ProxyServer> startTuned(
      TunableFake fake, {
      int maxAttempts = 4,
      Duration connectTimeout = const Duration(seconds: 15),
      Duration? preResponseTimeout,
    }) async {
      final upstream = CcUpstream(
        pool: pool2,
        device: DeviceProfile(),
        maxAttempts: maxAttempts,
        retryInterval: const Duration(milliseconds: 10),
        connectTimeout: connectTimeout,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
      );
      upstream.configureClient();
      final server = ProxyServer(
        host: '127.0.0.1',
        port: 0,
        apiKey: 'sk-cc-test',
        pool: pool2,
        upstream: upstream,
        log: LogStore(),
        device: DeviceProfile(),
        preResponseTimeout: preResponseTimeout,
        modelsProvider: () async => const [],
      );
      await server.start();
      return server;
    }

    Map<String, dynamic> streamBody({List<Map<String, Object>>? tools}) => {
      'model': 'm',
      'stream': true,
      'tools': ?tools,
      'messages': [
        {'role': 'user', 'content': 'hi'},
      ],
    };

    const askTools = [
      {
        'type': 'function',
        'function': {
          'name': 'AskUserQuestion',
          'parameters': {'type': 'object', 'properties': {}},
        },
      },
    ];

    test('上游慢响应:响应头与保活先行,不等上游 200', () async {
      final fake = SlowStartFakeCc(const Duration(seconds: 3));
      await fake.start();
      addTearDown(fake.stop);
      pool2.add(KeyInfo('user_slow_key'));
      final server = await startTuned(fake);
      addTearDown(server.stop);

      final sw = Stopwatch()..start();
      final res = await postJson(
        c2,
        Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        body: streamBody(),
      );
      // SSE 响应头必须立即到达(上游还要 3s 才回 200)。
      expect(res.statusCode, 200);
      expect(res.headers.contentType?.mimeType, 'text/event-stream');
      expect(
        sw.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason: 'SSE 响应头不应等待上游',
      );
      // 首个数据块(空 delta + 保活)同样立即到达,不等上游事件;
      // HttpClientResponse 是单订阅流,用 await for 一次读完。
      final body = <int>[];
      var firstChunkMs = -1;
      await for (final chunk in res) {
        if (firstChunkMs < 0) firstChunkMs = sw.elapsed.inMilliseconds;
        body.addAll(chunk);
      }
      expect(
        firstChunkMs,
        lessThan(2000),
        reason: '首个数据块不应等待上游',
      );
      expect(sw.elapsed.inMilliseconds, greaterThan(3000),
          reason: '上游仍需 3s 才返回');
      final text = utf8.decode(body);
      expect(text, contains('data:'));
      expect(text, contains('Hello'));
      expect(text, contains('data: [DONE]'));
      expect(fake.generateCount, 1);
    });

    test('上游全部失败:HTTP 200 + 流内报错,不再回 HTTP 状态码', () async {
      final fake = FakeCc(status: 500);
      await fake.start();
      addTearDown(fake.stop);
      pool2.add(KeyInfo('user_fail_key'));
      final server = await startTuned(fake);
      addTearDown(server.stop);

      final res = await postJson(
        c2,
        Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        body: streamBody(),
      );
      expect(res.statusCode, 200, reason: 'SSE 已建立,错误在流内下发');
      final text = await res.transform(const Utf8Decoder()).join();
      expect(text, contains('"error"'));
      expect(text, contains('upstream_error'));
      expect(fake.generateCount, 4, reason: 'maxAttempts=4 重试耗尽');
    });

    test('上游全部失败且带提问工具:降级假审批收尾', () async {
      final fake = FakeCc(status: 500);
      await fake.start();
      addTearDown(fake.stop);
      pool2.add(KeyInfo('user_ask_key'));
      final server = await startTuned(fake);
      addTearDown(server.stop);

      final res = await postJson(
        c2,
        Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        body: streamBody(tools: askTools),
      );
      expect(res.statusCode, 200);
      final text = await res.transform(const Utf8Decoder()).join();
      expect(text, contains('AskUserQuestion'));
      expect(text, contains('任务是否已完成'));
      expect(text, contains('"finish_reason":"tool_calls"'));
      expect(text, contains('data: [DONE]'));
      expect(fake.generateCount, 4);
    });

    test('建连总时限到点:停止重试,流内报超时', () async {
      final fake = HangingGenerateFakeCc();
      await fake.start();
      addTearDown(fake.stop);
      pool2.add(KeyInfo('user_deadline_key'));
      final server = await startTuned(
        fake,
        maxAttempts: 50,
        connectTimeout: const Duration(milliseconds: 400),
        preResponseTimeout: const Duration(milliseconds: 150),
      );
      addTearDown(server.stop);

      final res = await postJson(
        c2,
        Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
        body: streamBody(),
      );
      expect(res.statusCode, 200);
      final text = await res.transform(const Utf8Decoder()).join();
      expect(text, contains('建连总时限'));
      expect(text, contains('server_error'));
      expect(
        fake.generateCount,
        1,
        reason: '总时限到点后应停止重试,不烧满 50 次',
      );
    });

    test('重试阶段客户端断开:停止重试并释放并发', () async {
      final fake = HangingGenerateFakeCc();
      await fake.start();
      addTearDown(fake.stop);
      pool2.add(KeyInfo('user_gone_key'));
      final server = await startTuned(
        fake,
        maxAttempts: 50,
        connectTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(server.stop);

      // 裸 socket 发请求且完全不读响应:destroy 时接收缓冲留着未读的 SSE
      // 数据,内核回 RST,保活写入立刻失败,代理才能感知断开(与自动审计
      // 断开用例同一模式;HttpClient 读完再 destroy 只发 FIN,感知不到)。
      final socket = await Socket.connect('127.0.0.1', server.boundPort);
      final payload = utf8.encode(jsonEncode(streamBody()));
      socket.write(
        'POST /v1/chat/completions HTTP/1.1\r\n'
        'Host: 127.0.0.1:${server.boundPort}\r\n'
        'Authorization: Bearer sk-cc-test\r\n'
        'Content-Type: application/json\r\n'
        'Content-Length: ${payload.length}\r\n'
        '\r\n',
      );
      socket.add(payload);
      await socket.flush();

      // 等上游重试进行中(至少第 2 次尝试已发出),再模拟 IDE 断开。
      expect(
        await waitUntil(() => fake.generateCount >= 2,
            timeout: const Duration(seconds: 5)),
        isTrue,
        reason: '重试阶段应已发起多次上游尝试',
      );
      socket.destroy();

      // 保活写失败后:必须停止重试并释放并发。
      expect(
        await waitUntil(
          () => (server.stats()['concurrency'] as Map)['active'] == 0,
          timeout: const Duration(seconds: 20),
        ),
        isTrue,
        reason: '客户端已断开,代理应停止重试并释放并发',
      );
      final countAtEnd = fake.generateCount;
      expect(countAtEnd, lessThan(50), reason: '不应烧满全部 50 次尝试');
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(
        fake.generateCount,
        countAtEnd,
        reason: '断开后不应继续向上游发起尝试',
      );
    });
  });
}

/// 可调参 startTuned 所需的最小假上游接口。
abstract class TunableFake {
  HttpServer get server;
}

/// 上游 /v1/generate 先挂 [delay] 再回正常 NDJSON:验证代理在
/// 「等上游响应头」阶段仍向客户端发保活。
class SlowStartFakeCc implements TunableFake {
  SlowStartFakeCc(this.delay);

  final Duration delay;

  @override
  late final HttpServer server;
  int generateCount = 0;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> stop() async => server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    final res = req.response;
    if (req.uri.path != '/v1/generate') {
      res.statusCode = 200;
      res.headers.contentType = ContentType.json;
      res.write('{}');
      await res.close();
      return;
    }
    generateCount++;
    await Future<void>.delayed(delay);
    res.statusCode = 200;
    res.headers.contentType = ContentType(
      'application',
      'x-ndjson',
      charset: 'utf-8',
    );
    res.write(FakeCc.defaultNdjson.join('\n'));
    await res.close();
  }
}

/// 上游 /v1/generate 永不返回响应(挂住):验证客户端断开 / 建连总时限
/// 触发的重试中止。测试收尾时放行并强制关闭。
class HangingGenerateFakeCc implements TunableFake {
  @override
  late final HttpServer server;
  int generateCount = 0;
  final _release = Completer<void>();

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> stop() async {
    if (!_release.isCompleted) _release.complete();
    await server.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    final res = req.response;
    if (req.uri.path != '/v1/generate') {
      res.statusCode = 200;
      res.headers.contentType = ContentType.json;
      res.write('{}');
      await res.close();
      return;
    }
    generateCount++;
    await Future.any([
      res.done.then((_) {}, onError: (_) {}),
      _release.future,
    ]);
    try {
      await res.close();
    } catch (_) {}
  }
}