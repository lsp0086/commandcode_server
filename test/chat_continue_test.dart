// 端到端单测:agent 回环(最后一条是工具结果)下,上游回合只叙述计划、
// 零 tool-call 且 finish=stop 时,代理自动续跑一次,把后续工具调用接在
// 同一个助手消息里;普通提问(最后一条是 user)不触发续跑。
import 'dart:convert';
import 'dart:io';

import 'package:commandcode_server/core/cc_envelope.dart';
import 'package:commandcode_server/core/cc_upstream.dart';
import 'package:commandcode_server/core/key_pool.dart';
import 'package:commandcode_server/core/log_store.dart';
import 'package:commandcode_server/core/proxy_server.dart';
import 'package:test/test.dart';

/// 按 /alpha/generate 调用次数返回不同 NDJSON 的假上游。
class SequencedFakeCc {
  SequencedFakeCc(this.sequence);

  final List<List<String>> sequence;

  late final HttpServer server;
  final List<String> paths = [];
  final List<String> seenBodies = [];

  int get generateCount => paths.where((p) => p == '/alpha/generate').length;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> stop() async => await server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final bodyBytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    paths.add(req.uri.path);
    seenBodies.add(utf8.decode(bodyBytes));
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType =
        ContentType('application', 'x-ndjson', charset: 'utf-8');
    final idx = (generateCount - 1).clamp(0, sequence.length - 1);
    res.write(sequence[idx].join('\n'));
    await res.close();
  }
}

const narrationOnly = [
  '{"type":"start"}',
  '{"type":"start-step"}',
  '{"type":"text-start"}',
  '{"type":"text-delta","text":"正在读取它们的布局细节。"}',
  '{"type":"text-end"}',
  '{"type":"finish-step","finishReason":"stop"}',
  '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":100,"outputTokens":9}}',
];

const toolCallTurn = [
  '{"type":"start"}',
  '{"type":"start-step"}',
  '{"type":"tool-input-start"}',
  '{"type":"tool-input-delta"}',
  '{"type":"tool-input-end"}',
  '{"type":"tool-call","toolCallId":"call_1","toolName":"read_file","input":{"path":"lib/a.dart"}}',
  '{"type":"finish-step","finishReason":"tool-calls"}',
  '{"type":"finish","finishReason":"tool-calls","totalUsage":{"inputTokens":120,"outputTokens":20}}',
];

Future<ProxyServer> startProxy(SequencedFakeCc fake, KeyPool pool) async {
  final upstream = CcUpstream(
    pool: pool,
    device: DeviceProfile(),
    maxAttempts: 2,
    retryInterval: const Duration(milliseconds: 10),
    upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
  );
  upstream.configureClient();
  final server = ProxyServer(
    host: '127.0.0.1',
    port: 0,
    apiKey: 'sk-cc-test',
    pool: pool,
    upstream: upstream,
    log: LogStore(),
    device: DeviceProfile(),
    modelsProvider: () async => const [],
  );
  await server.start();
  return server;
}

void main() {
  late HttpClient client;

  setUp(() => client = HttpClient());
  tearDown(() => client.close(force: true));

  Future<String> chatStream(ProxyServer server, Map<String, dynamic> body) async {
    final req = await client.postUrl(
      Uri.parse('http://127.0.0.1:${server.boundPort}/v1/chat/completions'),
    );
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-cc-test');
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
    final res = await req.close();
    expect(res.statusCode, 200);
    return res.transform(const Utf8Decoder()).join();
  }

  Map<String, dynamic> bodyWith(List<Map<String, dynamic>> messages) => {
    'model': 'deepseek/deepseek-v4-flash',
    'stream': true,
    'tools': [
      {
        'type': 'function',
        'function': {
          'name': 'read_file',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {'type': 'string'},
            },
          },
        },
      },
    ],
    'messages': messages,
  };

  test('工具结果后的纯叙述回合自动续跑,工具调用并入同一响应', () async {
    final fake = SequencedFakeCc([narrationOnly, toolCallTurn]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool);
    try {
      final sse = await chatStream(
        server,
        bodyWith([
          {'role': 'user', 'content': '优化对话流 UI'},
          {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'call_0',
                'type': 'function',
                'function': {'name': 'read_file', 'arguments': '{"path":"a"}'},
              },
            ],
          },
          {'role': 'tool', 'tool_call_id': 'call_0', 'content': 'file content'},
        ]),
      );
      expect(fake.generateCount, 2);
      expect(sse, contains('正在读取它们的布局细节。'));
      expect(sse, contains('"tool_calls"'));
      expect(sse, contains('"finish_reason":"tool_calls"'));
      expect(RegExp(r'data: \[DONE\]').allMatches(sse).length, 1);
      expect(fake.seenBodies.last, contains('请继续执行'));
    } finally {
      await server.stop();
      await fake.stop();
    }
  });

  test('普通提问的 stop 回合不触发续跑', () async {
    final fake = SequencedFakeCc([narrationOnly, toolCallTurn]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool);
    try {
      final sse = await chatStream(
        server,
        bodyWith([
          {'role': 'user', 'content': '你好'},
        ]),
      );
      expect(fake.generateCount, 1);
      expect(sse, contains('"finish_reason":"stop"'));
    } finally {
      await server.stop();
      await fake.stop();
    }
  });
}
