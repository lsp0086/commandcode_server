// 三个 SSE 翻译器单测:CC NDJSON → OpenAI / Anthropic / Responses。
import 'dart:convert';

import 'package:commandcode_server/core/cc_translators.dart';
import 'package:test/test.dart';

const ccLines = <String>[
  '{"type":"start"}',
  '{"type":"start-step"}',
  '{"type":"text-start"}',
  '{"type":"reasoning-delta","text":"thinking..."}',
  '{"type":"reasoning-end"}',
  '{"type":"text-delta","text":"Hel"}',
  '{"type":"text-delta","text":"lo"}',
  '{"type":"tool-input-start"}',
  '{"type":"provider-metadata","metadata":{"m":1}}',
  '{"type":"finish","finishReason":"stop","totalUsage":{"inputTokens":100,"outputTokens":5,"cachedInputTokens":80}}',
];

List<String> dataPayloads(List<String> sseLines) {
  final out = <String>[];
  for (final l in sseLines) {
    if (l.startsWith('data: ')) out.add(l.substring(6).trim());
  }
  return out;
}

List<Map<String, dynamic>> parseEvents(List<String> sseLines) =>
    dataPayloads(sseLines).map((s) => jsonDecode(s) as Map<String, dynamic>).toList();

void main() {
  group('OpenAiSseTranslator', () {
    test('文本增量 → chat.completion.chunk;finish → usage chunk', () {
      final t = OpenAiSseTranslator('m', 'chatcmpl_x', 1700000000);
      final all = <String>[];
      for (final line in ccLines) {
        all.addAll(t.parseLine(line) ?? const []);
      }
      final chunks = parseEvents(all);
      // reasoning 首块带 role,文本首块增量
      final reasoning = chunks.firstWhere((c) => c['choices'][0]['delta']['reasoning_content'] != null);
      expect(reasoning['choices'][0]['delta']['reasoning_content'], 'thinking...');
      final texts = chunks.where((c) => c['choices'][0]['delta']['content'] != null).toList();
      expect(texts.map((c) => c['choices'][0]['delta']['content']).join(), 'Hello');
      // finish chunk:usage + finish_reason
      final finish = chunks.last;
      expect(finish['choices'][0]['finish_reason'], 'stop');
      expect(finish['usage']['prompt_tokens'], 100);
      expect(finish['usage']['completion_tokens'], 5);
      expect(finish['usage']['prompt_tokens_details']['cached_tokens'], 80);
      expect(finish['usage']['total_tokens'], 105);
      expect(t.hasOutput, true);
      expect(t.incompleteDetail(), isNull);
      expect(t.doneEvent, 'data: [DONE]\n\n');
    });

    test('tool-call → tool_calls delta', () {
      final t = OpenAiSseTranslator('m', 'id', 1);
      final out = <String>[];
      out.addAll(t.parseLine('{"type":"tool-call","toolCallId":"call_1","toolName":"f","input":{"a":1}}') ?? const []);
      final chunk = parseEvents(out).first;
      final tc = chunk['choices'][0]['delta']['tool_calls'][0];
      expect(tc['id'], 'call_1');
      expect(tc['function']['name'], 'f');
      expect(tc['function']['arguments'], '{"a":1}');
    });

    test('无 finish → incompleteDetail = no finish event', () {
      final t = OpenAiSseTranslator('m', 'id', 1);
      t.parseLine('{"type":"text-delta","text":"hi"}');
      expect(t.incompleteDetail(), 'no finish event');
    });

    test('upstream_error finish reason 保留,不被折成 stop', () {
      final t = OpenAiSseTranslator('m', 'id', 1);
      final out = <String>[];
      out.addAll(t.parseLine('{"type":"finish","finishReason":"upstream-error"}') ?? const []);
      expect(out, isEmpty, reason: '非标准 finish_reason 不直接产出 chunk');
      expect(t.incompleteDetail(), 'provider reported an upstream connection failure');
    });

    test('零输出保护判据', () {
      final t = OpenAiSseTranslator('m', 'id', 1);
      t.parseLine('{"type":"start"}');
      expect(t.hasOutput, false);
    });

    test('尾部三连复读抛 LoopBreak,正常短回复不误杀', () {
      final loop = OpenAiSseTranslator('m', 'id', 1);
      final seg = '正在为你生成第X轮方案草稿,请稍候。';
      var broke = false;
      for (var i = 0; i < 30 && !broke; i++) {
        try {
          loop.parseLine(jsonEncode({'type': 'text-delta', 'text': seg}));
        } on LoopBreak {
          broke = true;
        }
      }
      expect(broke, true);

      final normal = OpenAiSseTranslator('m', 'id', 1);
      for (final s in ['你好,', '这是', '正常回复。']) {
        expect(
          () => normal.parseLine(jsonEncode({'type': 'text-delta', 'text': s})),
          returnsNormally,
        );
      }
    });

    test('同一工具同参连调 3 次抛 LoopBreak', () {
      final t = OpenAiSseTranslator('m', 'id', 1);
      Map<String, dynamic> line(int i) => {
        'type': 'tool-call',
        'toolCallId': 'call_$i',
        'toolName': 'read_file',
        'input': {'path': 'a.dart'},
      };
      t.parseLine(jsonEncode(line(0)));
      t.parseLine(jsonEncode(line(1)));
      expect(() => t.parseLine(jsonEncode(line(2))), throwsA(isA<LoopBreak>()));
    });
  });

  group('AnthropicSseTranslator', () {
    test('message_start → thinking/text 块 → message_delta/message_stop', () {
      final t = AnthropicSseTranslator.create('claude-x', 'msg_1');
      final all = <String>[...t.startEvents];
      t.startEvents.clear();
      for (final line in ccLines) {
        all.addAll(t.parseLine(line));
      }
      all.addAll(t.finalizeEvents());
      final text = all.join();

      expect(text, contains('event: message_start'));
      expect(text, contains('"type":"thinking_delta"'));
      expect(text, contains('"type":"signature_delta"'), reason: 'thinking 块关闭前补签名');
      expect(text, contains('"type":"text_delta"'));
      expect(text, contains('event: message_delta'));
      expect(text, contains('event: message_stop'));

      final delta = RegExp(r'event: message_delta\ndata: (\{.*?\})\n\n', dotAll: true)
          .firstMatch(text)!
          .group(1)!;
      final m = jsonDecode(delta) as Map<String, dynamic>;
      expect(m['delta']['stop_reason'], 'end_turn');
      expect(m['usage']['input_tokens'], 20, reason: 'inputTokens 100 - cached 80');
      expect(m['usage']['output_tokens'], 5);
      expect(m['usage']['cache_read_input_tokens'], 80);
    });

    test('零输出 → error 事件(rate_limit_error)', () {
      final t = AnthropicSseTranslator.create('claude-x', 'msg_2');
      t.parseLine('{"type":"start"}');
      t.parseLine('{"type":"finish","finishReason":"stop"}');
      expect(t.hasAnyOutput, false);
      final tail = t.finalizeEvents().join();
      expect(tail, contains('rate_limit_error'));
    });

    test('流内 error 事件原样下发', () {
      final t = AnthropicSseTranslator.create('claude-x', 'msg_3');
      final out = t.parseLine('{"type":"error","error":{"message":"boom","statusCode":503}}');
      expect(out.join(), contains('event: error'));
      expect(t.upstreamError, isNotNull);
      expect(t.upstreamError!['status'], 503);
      // 有 error 时 finalize 不再追加收尾
      expect(t.finalizeEvents(), isEmpty);
    });

    test('tool_use → content_block_start/input_json_delta', () {
      final t = AnthropicSseTranslator.create('claude-x', 'msg_4');
      final out = t.parseLine('{"type":"tool-call","toolCallId":"toolu_1","toolName":"f","input":{"a":1}}');
      final text = out.join();
      expect(text, contains('"type":"tool_use"'));
      expect(text, contains('input_json_delta'));
      expect(text, contains('event: content_block_stop'));
      expect(t.outputTokens, greaterThanOrEqualTo(20));
    });
  });

  group('ResponsesSseTranslator', () {
    test('start → deltas → completed,sequence_number 递增', () {
      final t = ResponsesSseTranslator('gpt-5.5', 'resp_1', 1700000000);
      final all = <String>[...t.start()];
      for (final line in ccLines) {
        all.addAll(t.parseLine(line));
      }
      all.addAll(t.finish());
      final text = all.join();

      expect(text, contains('event: response.created'));
      expect(text, contains('event: response.in_progress'));
      expect(text, contains('event: response.reasoning_summary_text.delta'));
      expect(text, contains('event: response.output_text.delta'));
      expect(text, contains('event: response.completed'));

      // sequence_number 单调递增
      final seqs = RegExp(r'"sequence_number":(\d+)')
          .allMatches(text)
          .map((m) => int.parse(m.group(1)!))
          .toList();
      for (var i = 1; i < seqs.length; i++) {
        expect(seqs[i], seqs[i - 1] + 1);
      }
      expect(t.hasOutput, true);
    });

    test('length → response.incomplete + incomplete_details', () {
      final t = ResponsesSseTranslator('gpt-5.5', 'resp_2', 1700000000);
      t.parseLine('{"type":"text-delta","text":"hi"}');
      t.parseLine('{"type":"finish","finishReason":"max_output_tokens"}');
      final tail = t.finish().join();
      expect(tail, contains('event: response.incomplete'));
      expect(tail, contains('max_output_tokens'));
      expect(tail, isNot(contains('response.completed')));
    });

    test('无 finish → response.failed', () {
      final t = ResponsesSseTranslator('gpt-5.5', 'resp_3', 1700000000);
      t.parseLine('{"type":"text-delta","text":"hi"}');
      final tail = t.finish().join();
      expect(tail, contains('event: response.failed'));
      expect(tail, contains('upstream_error'));
    });

    test('流内 error → fail() 收尾', () {
      final t = ResponsesSseTranslator('gpt-5.5', 'resp_4', 1700000000);
      t.parseLine('{"type":"text-delta","text":"hi"}');
      t.parseLine('{"type":"error","error":{"message":"boom","statusCode":429}}');
      expect(t.upstreamError!['status'], 429);
      final tail = t.fail('boom').join();
      expect(tail, contains('event: response.failed'));
    });
  });
}