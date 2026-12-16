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

class FakeCc {
  FakeCc({this.status, this.ndjson, this.statusByModel});

  int? status;
  final List<String>? ndjson;

  /// 按 /v1/generate 的 params.model 指定状态码(优先于 [status]),
  /// 用于验证 CommandFree 429 自动换模型。
  final Map<String, int>? statusByModel;

  /// 按 /v1/generate 调用序号返回不同的 NDJSON(每次调用取一个,取完用最后一个)。
  /// 用于验证「首次失败 → 重发成功」这类自愈路径。
  final List<List<String>> ndjsonByCall = [];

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
    expect(keyA.isBlocked, true);
    expect(keyB.ok, 1);
  });

  test('chat/completions 流式:免费模型流内 429 → 优先换另一个候选模型', () async {
    // 免费模型多为模型级限流:流内 429 先在别名候选里换一个没试过的模型
    // (不烧 Key 配额),虚拟模型指向 / 停靠下标 / 切换计数一并更新。
    final fake429 = FakeCc();
    fake429.ndjsonByCall.add([
      '{"type":"start"}',
      '{"type":"error","error":{"message":"<429> rate limited"}}',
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

  test('chat/completions 流式:免费候选全部流内 429 → 降级换 Key 重发', () async {
    // 免费模型优先换模型;候选试完后落到换 Key 策略,两段衔接不断链。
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
    // 初始模型 + 2 个候选都 429 后,换 Key 重发成功:共 3 次生成请求
    expect(fake429.generateCount, 3);
    expect(virtualModels['CommandFree'], 'meta/model-b:free');
    expect(s.stats()['requests']['modelSwitches'], 1);
    // 轮询顺序:第 1/3 次用 keyA,第 2 次(候选模型 b)用 keyB → 冷却的是 keyB
    expect(keyB.rateLimited, 1, reason: '第二个候选模型流内 429 的 Key 已冷却');
    expect(keyB.isBlocked, true);
    // keyA 两次 HTTP 200(首次 + 换 Key 重发)都计 ok——流内错误不影响 200 计数
    expect(keyA.ok, 2);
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
    expect(keyA.isBlocked, true);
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
}