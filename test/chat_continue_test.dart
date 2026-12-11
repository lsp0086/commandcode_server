// 端到端单测:agent 回环(最后一条是工具结果)下,上游回合只叙述计划、
// 零 tool-call 且 finish=stop 时,代理自动续跑一次,把后续工具调用接在
// 同一个助手消息里;普通提问(最后一条是 user)不触发续跑。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:commandcode_server/core/cc_envelope.dart';
import 'package:commandcode_server/core/cc_upstream.dart';
import 'package:commandcode_server/core/key_pool.dart';
import 'package:commandcode_server/core/log_store.dart';
import 'package:commandcode_server/core/proxy_server.dart';
import 'package:test/test.dart';

/// 按 /alpha/generate 调用次数返回不同 NDJSON 的假上游。
abstract class FakeUpstream {
  HttpServer get server;
}

class SequencedFakeCc implements FakeUpstream {
  SequencedFakeCc(this.sequence);

  final List<List<String>> sequence;

  @override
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

/// 主回合正常收尾;审计请求回一行事件后挂住不结束,
/// 用来验证客户端断开后代理是否中止在途审计并释放并发。
class HangingAuditFakeCc implements FakeUpstream {
  @override
  late final HttpServer server;
  final List<String> seenBodies = [];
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
    final body = utf8.decode(
      await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b)),
    );
    final res = req.response;
    res.statusCode = 200;
    if (req.uri.path != '/alpha/generate') {
      res.headers.contentType = ContentType.json;
      res.write('{}');
      await res.close();
      return;
    }
    generateCount++;
    seenBodies.add(body);
    res.headers.contentType =
        ContentType('application', 'x-ndjson', charset: 'utf-8');
    if (!body.contains('综合审计')) {
      res.write(narrationOnly.join('\n'));
      await res.close();
      return;
    }
    res.write('{"type":"start"}\n');
    await res.flush();
    // 挂住:等代理主动断开(或测试收尾放行)。
    await Future.any([
      res.done.then((_) {}, onError: (_) {}),
      _release.future,
    ]);
    try {
      await res.close();
    } catch (_) {}
  }
}

Future<bool> _waitUntil(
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

/// 自动续流审计回答(已完成)。
const auditDoneTurn = [
  '{"type":"start"}',
  '{"type":"text-delta","text":"结论:已完成"}',
  '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":80,"outputTokens":6}}',
];

/// 自动续流审计回答(未完成)。
const auditNotDoneTurn = [
  '{"type":"start"}',
  '{"type":"text-delta","text":"结论:未完成\\n还缺 UI 截图验证"}',
  '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":80,"outputTokens":12}}',
];

Future<ProxyServer> startProxy(
  FakeUpstream fake,
  KeyPool pool, {
  bool autoContinueStream = false,
}) async {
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
    autoContinueStream: autoContinueStream,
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

  test('模型复读循环被掐断:保 IDE 心跳不断,带循环提示重提一次', () async {
    // 首轮复读同一句话(超过三连复读阈值),重提后正常收尾。
    // 要求:流不断([DONE] 仅一次)、重提带循环提示、无误杀正常短回复。
    final loopSeg = '正在为你生成第X轮方案草稿,请稍候。';
    final looping = <String>[
      '{"type":"start"}',
      for (var i = 0; i < 20; i++)
        jsonEncode({'type': 'text-delta', 'text': loopSeg}),
    ];
    final fake = SequencedFakeCc([looping, toolCallTurn]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool);
    try {
      final sse = await chatStream(
        server,
        bodyWith([
          {'role': 'user', 'content': '继续推进任务'},
        ]),
      );
      expect(fake.generateCount, 2, reason: '循环回合应被掐断并重提一次');
      expect(fake.seenBodies.last, contains('重复循环'),
        reason: '重提必须带循环提示');
      // 同一助手消息内接续:只有一个 [DONE],以 tool_calls 正常收尾。
      expect(RegExp(r'data: \[DONE\]').allMatches(sse).length, 1);
      expect(sse, contains('"finish_reason":"tool_calls"'));
    } finally {
      await server.stop();
      await fake.stop();
    }
  });

  test('同工具同参连调被掐断并重提', () async {
    final looping = <String>[
      '{"type":"start"}',
      for (var i = 0; i < 3; i++)
        jsonEncode({
          'type': 'tool-call',
          'toolCallId': 'call_loop_$i',
          'toolName': 'read_file',
          'input': {'path': 'a.dart'},
        }),
    ];
    final fake = SequencedFakeCc([looping, toolCallTurn]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool);
    try {
      final sse = await chatStream(
        server,
        bodyWith([
          {'role': 'user', 'content': '继续推进任务'},
        ]),
      );
      expect(fake.generateCount, 2);
      expect(fake.seenBodies.last, contains('重复循环'));
      expect(RegExp(r'data: \[DONE\]').allMatches(sse).length, 1);
      expect(sse, contains('"finish_reason":"tool_calls"'));
    } finally {
      await server.stop();
      await fake.stop();
    }
  });

  Map<String, dynamic> bodyWithAsk(List<Map<String, dynamic>> messages) {
    final body = bodyWith(messages);
    (body['tools'] as List).add({
      'type': 'function',
      'function': {
        'name': 'AskUserQuestion',
        'parameters': {'type': 'object'},
      },
    });
    return body;
  }

  test('用户选已完成:不再跑上游,直接 stop 终结', () async {
    final fake = SequencedFakeCc([toolCallTurn]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool);
    final askArgs = jsonEncode({
      'questions': [
        {
          'question': '模型已结束本轮回复。当前任务是否已完成?',
          'header': '任务状态',
          'options': [
            {'label': '已完成', 'description': '结束当前任务'},
            {'label': '未完成,请继续', 'description': '继续执行剩余操作'},
          ],
          'multiSelect': false,
        },
      ],
    });
    try {
      final sse = await chatStream(
        server,
        bodyWithAsk([
          {'role': 'user', 'content': '继续推进任务'},
          {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'call_ask_1',
                'type': 'function',
                'function': {'name': 'AskUserQuestion', 'arguments': askArgs},
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_ask_1',
            'content': '{"answers":["已完成"]}',
          },
        ]),
      );
      expect(fake.generateCount, 0, reason: '已完成不应再跑上游');
      expect(sse, contains('任务已完成'));
      expect(sse, contains('"finish_reason":"stop"'));
      expect(RegExp(r'data: \[DONE\]').allMatches(sse).length, 1);
    } finally {
      await server.stop();
      await fake.stop();
    }
  });

  test('用户选未完成:不终结,继续跑上游', () async {
    final fake = SequencedFakeCc([toolCallTurn]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool);
    final askArgs = jsonEncode({
      'questions': [
        {
          'question': '模型已结束本轮回复。当前任务是否已完成?',
          'header': '任务状态',
          'options': [
            {'label': '已完成', 'description': '结束当前任务'},
            {'label': '未完成,请继续', 'description': '继续执行剩余操作'},
          ],
          'multiSelect': false,
        },
      ],
    });
    try {
      final sse = await chatStream(
        server,
        bodyWithAsk([
          {'role': 'user', 'content': '继续推进任务'},
          {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'call_ask_1',
                'type': 'function',
                'function': {'name': 'AskUserQuestion', 'arguments': askArgs},
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_ask_1',
            'content': '{"answers":["未完成,请继续"]}',
          },
        ]),
      );
      expect(fake.generateCount, 1, reason: '未完成应继续跑上游');
      expect(sse, isNot(contains('任务已完成。')));
    } finally {
      await server.stop();
      await fake.stop();
    }
  });

  test('自动续流:三轮审计都判已完成,静默 stop 收尾不弹假审批', () async {
    final fake = SequencedFakeCc([
      narrationOnly,
      auditDoneTurn,
      auditDoneTurn,
      auditDoneTurn,
    ]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool, autoContinueStream: true);
    try {
      final sse = await chatStream(
        server,
        bodyWith([
          {'role': 'user', 'content': '优化对话流 UI'},
        ]),
      );
      expect(fake.generateCount, 4, reason: '1 轮正文 + 3 轮综合审计');
      expect(RegExp(r'data: \[DONE\]').allMatches(sse).length, 1);
      expect(sse, contains('"finish_reason":"stop"'));
      expect(sse, isNot(contains('AskUserQuestion')));
      expect(
        fake.seenBodies.where((b) => b.contains('综合审计')).length,
        3,
        reason: '审计追问必须带综合审计提示',
      );
    } finally {
      await server.stop();
      await fake.stop();
    }
  });

  test('自动续流:审计判未完成就停止审计,直接续跑拼接', () async {
    final fake = SequencedFakeCc([
      narrationOnly,
      auditNotDoneTurn,
      toolCallTurn,
    ]);
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool, autoContinueStream: true);
    try {
      final sse = await chatStream(
        server,
        bodyWith([
          {'role': 'user', 'content': '优化对话流 UI'},
        ]),
      );
      expect(fake.generateCount, 3, reason: '正文 + 第 1 轮审计 + 续跑,不再问后两轮');
      expect(RegExp(r'data: \[DONE\]').allMatches(sse).length, 1);
      expect(sse, contains('"finish_reason":"tool_calls"'));
      expect(fake.seenBodies.last, contains('请继续执行'));
    } finally {
      await server.stop();
      await fake.stop();
    }
  });

  test('自动审计期间客户端断开:中止在途审计并释放并发', () async {
    final fake = HangingAuditFakeCc();
    await fake.start();
    final pool = KeyPool()..add(KeyInfo('user_e2e_key'));
    final server = await startProxy(fake, pool, autoContinueStream: true);
    try {
      // 用裸 socket 发请求且完全不读响应,模拟 IDE 进程被关掉。
      // 走 HttpClient「读完 + detachSocket + destroy」时客户端接收缓冲已空,
      // 只会发 FIN;Linux 内核仍会 ACK 代理后续的保活写入,代理根本感知不到
      // 对端已走(CI 上该用例因此一直挂到 20s 超时)。不读响应则接收缓冲里
      // 留着未读的 SSE 数据,destroy 时内核回 RST,保活写入立刻失败,
      // 正好验证心跳断连检查。
      final socket = await Socket.connect('127.0.0.1', server.boundPort);
      final payload = utf8.encode(jsonEncode(bodyWith([
        {'role': 'user', 'content': '优化对话流 UI'},
      ])));
      socket.write('POST /v1/chat/completions HTTP/1.1\r\n'
          'Host: 127.0.0.1:${server.boundPort}\r\n'
          'Authorization: Bearer sk-cc-test\r\n'
          'Content-Type: application/json\r\n'
          'Content-Length: ${payload.length}\r\n'
          '\r\n');
      socket.add(payload);
      await socket.flush();

      // 等第 1 轮审计打到上游后,再模拟 IDE 取消/关闭连接。
      expect(
        await _waitUntil(() => fake.generateCount >= 2,
            timeout: const Duration(seconds: 5)),
        isTrue,
        reason: '第 1 轮审计应已发起',
      );
      socket.destroy();

      // 心跳确认客户端已断开后:在途审计必须被掐断,并发闸门释放。
      expect(
        await _waitUntil(
          () => (server.stats()['concurrency'] as Map)['active'] == 0,
          timeout: const Duration(seconds: 20),
        ),
        isTrue,
        reason: '客户端已断开,代理应中止审计并释放并发',
      );
      expect(fake.generateCount, 2, reason: '断开后不应继续审计或续跑');
    } finally {
      await server.stop();
      await fake.stop();
    }
  });
}
