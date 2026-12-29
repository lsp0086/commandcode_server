// core 层单测:Key 池解析/冷却、CC 信封构建、设备指纹派生、
// 协议转换(Anthropic/Responses → Chat)、错误与 finishReason 映射。
import 'package:commandcode_server/core/cc_convert.dart';
import 'package:commandcode_server/core/cc_envelope.dart';
import 'package:commandcode_server/core/cc_errors.dart';
import 'package:commandcode_server/core/cc_fingerprint.dart';
import 'package:commandcode_server/core/cc_free_catalog.dart';
import 'package:commandcode_server/core/key_pool.dart';
import 'package:test/test.dart';

void main() {
  group('KeyPool', () {
    test('parseInput 只接受 user_ 前缀', () {
      final r = KeyPool.parseInput(
        'user_abc123\n# comment\n\nnvapi-xxxx\nuser_abcd\nsk-nim',
      );
      expect(r.added, 2);
      expect(r.skipped, 2); // nvapi-xxxx 与 sk-nim(空行/注释不计入)
      expect(r.invalid, isNotEmpty);
    });

    test('单 Key 判定', () {
      final pool = KeyPool();
      expect(pool.isSingleKey, true);
      pool.add(KeyInfo('user_abc123'));
      pool.add(KeyInfo('user_def456'));
      expect(pool.isSingleKey, false);
    });

    test('429 冷却与恢复', () {
      final pool = KeyPool();
      final k = KeyInfo('user_abc123');
      pool.add(k);
      pool.markRateLimited(k, retryAfter: const Duration(seconds: 42));
      expect(k.isBlocked, true);
      expect(k.cooldownSeconds, lessThanOrEqualTo(42));
      pool.markOk(k);
      expect(k.isBlocked, false);
    });

    test('429 长冷却不再截断 120s(5 小时窗口)', () {
      final pool = KeyPool();
      final k = KeyInfo('user_abc123');
      pool.add(k);
      pool.markRateLimited(k, retryAfter: const Duration(hours: 5));
      expect(k.isBlocked, true);
      expect(k.cooldownSeconds, greaterThan(4 * 3600));
    });

    test('resetRateLimits 清冷却标记与 429 计数', () {
      final pool = KeyPool();
      final a = KeyInfo('user_aaa');
      final b = KeyInfo('user_bbb');
      pool.add(a);
      pool.add(b);
      pool.markRateLimited(a, retryAfter: const Duration(days: 7));
      b.rateLimited = 2;
      expect(pool.resetRateLimits(), 2);
      expect(a.isBlocked, false);
      expect(a.rateLimited, 0);
      expect(b.rateLimited, 0);
      // 无记录时再重置返回 0
      expect(pool.resetRateLimits(), 0);
    });

    test('401/403 冷却 10 分钟', () {
      final pool = KeyPool();
      final k = KeyInfo('user_abc123');
      pool.add(k);
      pool.markAuthError(k);
      expect(k.cooldownSeconds, greaterThan(540));
    });

    test('轮询:跳过冷却 Key,全部冷却时取最快恢复', () {
      final pool = KeyPool();
      final a = KeyInfo('user_aaa');
      final b = KeyInfo('user_bbb');
      pool.add(a);
      pool.add(b);
      pool.markRateLimited(a, retryAfter: const Duration(seconds: 60));
      expect(identical(pool.acquire(), b), true);
      pool.release(b);
      // 全部冷却:取最快恢复的(b 未冷却过——这里 b 仍未冷却)
      expect(pool.acquire(), isNotNull);
    });
  });

  group('CcEnvelope.buildCcRequest', () {
    final device = DeviceProfile();

    Map<String, dynamic> envelope(Map<String, dynamic> req) =>
        buildCcRequest(req, device: device);

    test('9 键信封 + params 默认值', () {
      final body = envelope({
        'model': 'deepseek/deepseek-v4-flash',
        'messages': [
          {
            'role': 'user',
            'content': 'hi',
          },
        ],
      });
      expect(body.keys.toList(), [
        'config',
        'memory',
        'taste',
        'skills',
        'permissionMode',
        'mode',
        'params',
      ]);
      expect(body['memory'], isNull);
      expect(body['skills'], isNull);
      expect(body['permissionMode'], 'standard');
      expect(body['mode'], 'agent');
      final params = body['params'] as Map<String, dynamic>;
      expect(params['stream'], true); // CC 总是 stream
      expect(params['max_tokens'], 64000);
      expect(params['model'], 'deepseek/deepseek-v4-flash');
      // 空 system 占位(默认开启)
      expect((params['system'] as List).first['text'], ' ');
      final config = body['config'] as Map<String, dynamic>;
      expect(config['environment'], 'win32');
      expect(config['workingDir'], device.projectDir);
      expect(config['date'], matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
    });

    test('user string content → CC 块数组;assistant tool_calls → tool-call 块', () {
      final body = envelope({
        'model': 'm',
        'messages': [
          {
            'role': 'user',
            'content': 'hi',
          },
          {
            'role': 'assistant',
            'content': 'let me check',
            'reasoning_content': 'think',
            'tool_calls': [
              {
                'id': 'call_1',
                'type': 'function',
                'function': {'name': 'get_weather', 'arguments': '{"city":"SH"}'},
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_1',
            'name': 'get_weather',
            'content': 'sunny',
          },
        ],
      });
      final messages = (body['params'] as Map)['messages'] as List;
      expect((messages[0]['content'] as List).first['type'], 'text');
      final assistant = messages[1]['content'] as List;
      expect(assistant[0]['type'], 'reasoning'); // reasoning 在最前
      expect(assistant[1]['type'], 'text');
      expect(assistant[2]['type'], 'tool-call');
      expect(assistant[2]['input'], {'city': 'SH'});
      final tool = messages[2];
      expect(tool['role'], 'tool');
      expect((tool['content'] as List).first['output']['value'], 'sunny');
    });

    test('image_url → CC image 块(带 mimeType)', () {
      final body = envelope({
        'model': 'm',
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '描述'},
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/jpeg;base64,AAAA'},
              },
            ],
          },
        ],
      });
      final parts = ((body['params'] as Map)['messages'] as List).first['content'] as List;
      expect(parts[1]['type'], 'image');
      expect(parts[1]['image'], 'data:image/jpeg;base64,AAAA');
      expect(parts[1]['mimeType'], 'image/jpeg');
    });

    test('max_tokens 上限 200000;模型缺省回退默认值', () {
      final body = envelope({
        'messages': [
          {
            'role': 'user',
            'content': 'hi',
          },
        ],
        'max_tokens': 999999,
      });
      expect((body['params'] as Map)['max_tokens'], 200000);
      expect((body['params'] as Map)['model'], CcDefaults.defaultModel);
    });

    test('tools 映射 + tool_choice none 清空 tools', () {
      final body = envelope({
        'model': 'm',
        'messages': [],
        'tools': [
          {
            'type': 'function',
            'function': {
              'name': 'f',
              'description': 'd',
              'parameters': {'type': 'object'},
            },
          },
        ],
        'tool_choice': 'none',
      });
      final params = body['params'] as Map<String, dynamic>;
      expect(params['tools'], isEmpty);
      expect(params.containsKey('tool_choice'), false);

      final body2 = envelope({
        'model': 'm',
        'messages': [],
        'tools': [],
        'tool_choice': 'required',
      });
      expect((body2['params'] as Map)['tool_choice'], {'type': 'any'});
    });

    test('prompt_cache_key 在 system 最后一块落 ephemeral 断点', () {
      final body = envelope({
        'model': 'm',
        'prompt_cache_key': 'pk_1',
        'messages': [
          {
            'role': 'system',
            'content': 'sys',
          },
          {
            'role': 'user',
            'content': 'hi',
          },
        ],
      });
      final system = (body['params'] as Map)['system'] as List;
      expect(system.last['cache_control'], {'type': 'ephemeral'});
    });

    test('assistant 思考内容:多种客户端写法都归一成 reasoning 块', () {
      // thinking 模型要求历史里的 assistant 消息都带回 reasoning_content,
      // 客户端写法不一,任一形态都要能透传,否则上游整轮 400。
      final shapes = <String, Map<String, dynamic>>{
        'reasoning_content 字符串': {
          'role': 'assistant',
          'content': 'a1',
          'reasoning_content': 'r1',
        },
        'reasoning_content 块数组': {
          'role': 'assistant',
          'content': 'a1',
          'reasoning_content': [
            {'type': 'text', 'text': 'r1'},
          ],
        },
        'reasoning 字段': {
          'role': 'assistant',
          'content': 'a1',
          'reasoning': 'r1',
        },
        'content 里 reasoning 块': {
          'role': 'assistant',
          'content': [
            {'type': 'reasoning', 'text': 'r1'},
            {'type': 'text', 'text': 'a1'},
          ],
        },
        'content 里 thinking 块(Anthropic 风格)': {
          'role': 'assistant',
          'content': [
            {'type': 'thinking', 'thinking': 'r1'},
            {'type': 'text', 'text': 'a1'},
          ],
        },
      };
      for (final entry in shapes.entries) {
        final body = envelope({
          'model': 'm',
          'messages': [
            {'role': 'user', 'content': 'hi'},
            entry.value,
            {'role': 'user', 'content': 'again'},
          ],
        });
        final messages = (body['params'] as Map)['messages'] as List;
        final parts = messages[1]['content'] as List;
        expect(parts[0]['type'], 'reasoning', reason: entry.key);
        expect(parts[0]['text'], 'r1', reason: entry.key);
        expect(parts[1]['type'], 'text', reason: entry.key);
        expect(parts[1]['text'], 'a1', reason: entry.key);
      }
    });

    test('assistant 无思考内容时不凭空生成 reasoning 块', () {
      final body = envelope({
        'model': 'm',
        'messages': [
          {
            'role': 'assistant',
            'content': 'a1',
          },
        ],
      });
      final messages = (body['params'] as Map)['messages'] as List;
      final parts = messages[0]['content'] as List;
      expect(parts.length, 1);
      expect(parts[0]['type'], 'text');
    });

    test('backfillAssistantReasoning 只给缺思考内容的 assistant 补占位', () {
      final filled = backfillAssistantReasoning([
        {'role': 'user', 'content': 'hi'},
        {'role': 'assistant', 'content': 'a1'},
        {
          'role': 'assistant',
          'content': 'a2',
          'reasoning_content': '真实思考',
        },
      ]);
      expect(filled[0], {'role': 'user', 'content': 'hi'});
      expect((filled[1] as Map)['reasoning_content'], kMissingReasoningPlaceholder);
      // 客户端已带回的真实思考内容必须原样保留
      expect((filled[2] as Map)['reasoning_content'], '真实思考');
    });

    test('needsReasoningBackfill 识别缺思考内容的历史', () {
      expect(
        needsReasoningBackfill([
          {'role': 'assistant', 'content': 'a1'},
        ]),
        isTrue,
      );
      expect(
        needsReasoningBackfill([
          {'role': 'assistant', 'content': 'a1', 'reasoning_content': 'r'},
        ]),
        isFalse,
      );
      expect(needsReasoningBackfill([{'role': 'user', 'content': 'hi'}]), isFalse);
    });
  });

  group('设备的指纹派生', () {
    test('同一 key 确定性派生,换盐换设备', () {
      final a = CcFingerprint.generate('user_test_key_1');
      final b = CcFingerprint.generate('user_test_key_1');
      final c = CcFingerprint.generate('user_test_key_1', salt: 'pepper');
      final d = CcFingerprint.generate('user_test_key_2');
      expect(a['thumbmark'], b['thumbmark']);
      expect(a['thumbmark'], isNot(c['thumbmark']));
      expect(a['thumbmark'], isNot(d['thumbmark']));
    });

    test('MachineGuid 形状 8-4-4-4-12;MAC 形状;组件字段齐全', () {
      final fp = CcFingerprint.generate('user_shape_check');
      final components = fp['components'] as Map<String, dynamic>;
      expect(components['platform'], 'win32');
      expect(components['arch'], 'x64');
      expect(components['runtime'], 'cli');
      expect(components['cpuCount'], isA<int>());
      expect(components['memGiB'], isIn([8, 16, 24, 32, 48, 64]));
      expect(components['macHashes'], isA<List>());
      expect(components['timezone'], isA<String>());
      // thumbmark 是 64 位 hex
      expect(fp['thumbmark'], matches(RegExp(r'^[0-9a-f]{64}$')));
      // component 哈希同为 64 位 hex
      for (final v in [
        components['machineIdHash'],
        components['osUserHash'],
        components['hostnameHash'],
        components['gitEmailHash'],
      ]) {
        expect(v, matches(RegExp(r'^[0-9a-f]{64}$')));
      }
    });

    test('不同 key 的设备身份不同(多账号不同机)', () {
      final a = CcFingerprint.generate('user_a');
      final b = CcFingerprint.generate('user_b');
      expect(a['thumbmark'] == b['thumbmark'], false);
    });
  });

  group('错误与 finishReason 映射', () {
    test('CC 状态码映射', () {
      expect(mapCcError(400, '{"error":{"message":"bad"}}').status, 400);
      expect(mapCcError(401, null).status, 401);
      expect(mapCcError(402, null).status, 429); // 付费失败按限流
      expect(mapCcError(403, null).status, 401);
      expect(mapCcError(500, null).status, 502);
      expect(mapCcError(503, null).status, 503);
      expect(mapCcError(418, null).status, 502); // 未列出 → 502
    });

    test('429 透传 code 与 retry_after', () {
      final r = mapCcError(429, '{"success":false,"error":{"code":"USAGE_EXCEEDED","message":"quota used"}}');
      expect(r.status, 429);
      expect(r.code, 'USAGE_EXCEEDED');
      expect(r.body['error']['message'], 'quota used');
      expect(r.body['retry_after'], 30);
      expect(r.retryAfter, 30);
    });

    test('ccRateLimitCooldown:5h 默认 / weekly 7d / 绝不出现 30 天', () {
      expect(ccRateLimitCooldown(), const Duration(hours: 5));
      expect(
        ccRateLimitCooldown(message: '<429> rate limited'),
        const Duration(hours: 5),
      );
      expect(
        ccRateLimitCooldown(message: '<429> Weekly limit reached'),
        const Duration(days: 7),
      );
      // 回归:历史 bug —— 文案里出现 monthly / month 曾被推断成 30 天冷却,
      // 把好 Key 关了一整月。CC 没有月度窗口,必须回到 5 小时。
      expect(
        ccRateLimitCooldown(message: 'monthly quota exceeded'),
        const Duration(hours: 5),
      );
      expect(
        ccRateLimitCooldown(message: 'insufficient monthly credits'),
        const Duration(hours: 5),
      );
      // Retry-After 头部比窗口更长时以头部为准,更短仍按窗口
      expect(
        ccRateLimitCooldown(retryAfter: const Duration(hours: 9)),
        const Duration(hours: 9),
      );
      expect(
        ccRateLimitCooldown(retryAfter: const Duration(seconds: 30)),
        const Duration(hours: 5),
      );
      // 任何 Retry-After 都不会越过 7 天硬上限
      expect(
        ccRateLimitCooldown(retryAfter: const Duration(days: 30)),
        const Duration(days: 7),
      );
    });

    test('ccRateLimitOf:优先读 rateLimit.window / reset 结构化字段', () {
      final now = DateTime.utc(2026, 12, 28, 12);
      // weekly 窗口 + reset 6 小时后 → 冷却 6 小时(不是默认 7 天)
      final r = ccRateLimitOf(
        message: '<429> usage limit for your plan reached',
        body: {
          'error': {
            'code': 'RATE_LIMITED',
            'message': 'usage limit for your plan reached',
            'rateLimit': {
              'window': 'weekly',
              'reset': now.add(const Duration(hours: 6)).millisecondsSinceEpoch ~/ 1000,
            },
          },
        },
        now: now,
      );
      expect(r.window, CcRateLimitWindow.weekly);
      expect(r.cooldown, const Duration(hours: 6));

      // 结构化窗口 fiveHour,消息里却带 weekly 字样 → 以结构化字段为准
      final r2 = ccRateLimitOf(
        message: '<429> weekly limit',
        body: {
          'error': {
            'rateLimit': {'window': 'fiveHour'},
          },
        },
        now: now,
      );
      expect(r2.window, CcRateLimitWindow.fiveHour);
      expect(r2.cooldown, const Duration(hours: 5));

      // reset 已过期 → 回到窗口默认值
      final r3 = ccRateLimitOf(
        body: {
          'error': {
            'rateLimit': {
              'window': 'weekly',
              'reset': now.subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000,
            },
          },
        },
        now: now,
      );
      expect(r3.cooldown, const Duration(days: 7));

      // 完全没有结构化字段 + 文案无窗口字样 → 5 小时
      final r4 = ccRateLimitOf(message: 'rate limited', now: now);
      expect(r4.window, CcRateLimitWindow.fiveHour);
      expect(r4.cooldown, const Duration(hours: 5));
    });

    test('ccKeyLevelErrorOf:额度 / 套餐类 400 归为 Key 级错误', () {
      expect(
        ccKeyLevelErrorOf(
          'You have insufficient credits to make this request.',
        ),
        CcKeyLevelError.insufficientCredits,
      );
      expect(
        ccKeyLevelErrorOf('Premium credits exhausted'),
        CcKeyLevelError.premiumCreditsExhausted,
      );
      expect(
        ccKeyLevelErrorOf('Model not in plan: subquadratic/subq-savant-1.5'),
        CcKeyLevelError.modelNotInPlan,
      );
      expect(ccKeyLevelErrorOf('Invalid input: expected string'), isNull);
      expect(ccKeyLevelErrorOf(null), isNull);
    });

    test('errorMessageOf 提取 error.message / message', () {
      expect(errorMessageOf({'error': {'message': 'boom'}}), 'boom');
      expect(errorMessageOf({'message': 'top'}), 'top');
      expect(errorMessageOf(null), isNull);
      expect(errorMessageOf('not-a-map'), isNull);
    });

    test('isLimitsMessage:消息含 limit/limits 即视为 limits 限制', () {
      expect(isLimitsMessage('You have reached your limits'), true);
      expect(isLimitsMessage('<429> Daily limit exceeded'), true);
      expect(isLimitsMessage('<429> rate limited'), true);
      expect(isLimitsMessage('too many requests'), false);
      expect(isLimitsMessage(null), false);
    });

    test('流内 error 事件的 statusCode 不被抹平', () {
      final r = mapCcEventError({
        'error': {'message': '<429> slow down', 'statusCode': 429},
      });
      expect(r.status, 429);
      expect(r.reportedStatus, 429);
      final r2 = mapCcEventError({
        'error': {'message': 'boom', 'statusCode': 503},
      });
      expect(r2.status, 503);
    });

    test('识别「历史缺 reasoning_content」校验错误', () {
      final mapped = mapCcEventError({
        'error': {
          'message': "Missing required parameter: 'messages[2].reasoning_content'. "
              'This model needs the reasoning of every earlier assistant message: '
              "send back the 'reasoning_content' returned with that message. "
              "If 'reasoning_content' is not available, consider starting a new "
              'session or conversation history.',
          'statusCode': 400,
        },
      });
      expect(isMissingReasoningContentError(mapped.body), isTrue);
      // 其它 400 不能被误判成「缺思考内容」→ 否则会走补齐重发。
      final other = mapCcEventError({
        'error': {'message': 'context length exceeded', 'statusCode': 400},
      });
      expect(isMissingReasoningContentError(other.body), isFalse);
      expect(isMissingReasoningContentError(null), isFalse);
    });

    test('finishReason 归一化', () {
      expect(mapFinishReason('tool-calls'), 'tool_calls');
      expect(mapFinishReason('tool_use'), 'tool_calls');
      expect(mapFinishReason('max_output_tokens'), 'length');
      expect(mapFinishReason('model_context_window_exceeded'), 'length');
      expect(mapFinishReason('error'), 'upstream_error');
      expect(mapFinishReason('connection-error'), 'upstream_error');
      expect(mapFinishReason('weird'), 'weird');
    });

    test('出口映射', () {
      expect(toOpenAiFinishReason('upstream_error'), 'upstream_error');
      expect(toOpenAiFinishReason('pause_turn'), 'length');
      expect(toOpenAiFinishReason('other'), 'stop');
      expect(mapAnthropicStopReason('tool_calls'), 'tool_use');
      expect(mapAnthropicStopReason('length'), 'max_tokens');
      expect(mapAnthropicStopReason('stop'), 'end_turn');
      expect(mapAnthropicStopReason('pause_turn'), 'pause_turn');
    });

    test('normalizeUsage 防异常计费', () {
      final u = {'inputTokens': 100, 'outputTokens': 0, 'cachedInputTokens': 90};
      normalizeUsage(u);
      expect(u['inputTokens'], 0);
      expect(u['cachedInputTokens'], 0);
    });
  });

  group('协议转换', () {
    test('Anthropic → OpenAI:system / tool_result / thinking', () {
      final out = convertAnthropicToOpenAI({
        'model': 'claude-sonnet-4-6',
        'system': 'be nice',
        'max_tokens': 100,
        'thinking': {'type': 'enabled', 'budget_tokens': 12000},
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'hi'},
              {
                'type': 'image',
                'source': {'type': 'base64', 'media_type': 'image/png', 'data': 'QQ=='},
              },
            ],
          },
          {
            'role': 'assistant',
            'content': [
              {'type': 'thinking', 'thinking': 'hmm'},
              {'type': 'text', 'text': 'ok'},
              {'type': 'tool_use', 'id': 't1', 'name': 'f', 'input': {'a': 1}},
            ],
          },
          {
            'role': 'user',
            'content': [
              {'type': 'tool_result', 'tool_use_id': 't1', 'content': 'done'},
            ],
          },
        ],
      });
      expect(out['reasoning_effort'], 'high'); // budget 12000 ≥ 10000
      final messages = out['messages'] as List;
      expect(messages[0]['role'], 'system');
      // 图片 → image_url
      final userParts = messages[1]['content'] as List;
      expect(userParts[1]['type'], 'image_url');
      expect(userParts[1]['image_url']['url'], 'data:image/png;base64,QQ==');
      // assistant:thinking → reasoning_content
      expect(messages[2]['reasoning_content'], 'hmm');
      expect((messages[2]['tool_calls'] as List).first['function']['name'], 'f');
      // tool_result → tool 消息且 name 回填
      expect(messages[3]['role'], 'tool');
      expect(messages[3]['name'], 'f');
      expect(messages[3]['content'], 'done');
    });

    test('Responses → Chat:instructions/function_call_output/input_image', () {
      final out = convertResponsesToChat({
        'model': 'gpt-5.5',
        'instructions': 'sys prompt',
        'input': [
          {'type': 'message', 'role': 'user', 'content': 'look'},
          {
            'type': 'function_call',
            'call_id': 'c1',
            'name': 'shot',
            'arguments': '{}',
          },
          {
            'type': 'function_call_output',
            'call_id': 'c1',
            'output': [
              {'type': 'input_image', 'image_url': 'data:image/png;base64,${'A' * 300000}'},
            ],
          },
        ],
      });
      final messages = out['messages'] as List;
      expect(messages[0]['role'], 'system');
      expect(messages[1]['content'], 'look');
      // function_call 挂到 assistant 累积消息
      expect(messages[2]['role'], 'assistant');
      // 大 base64 图片不进 tool-result 文本,而是放到后续 user 图片消息
      final toolMsg = messages.firstWhere((m) => m['role'] == 'tool');
      expect(toolMsg['content'], '');
      final lastUser = messages.last;
      expect(lastUser['role'], 'user');
      expect((lastUser['content'] as List).any((p) => p['type'] == 'image_url'), true);
    });

    test('Responses previous_response_id 由服务层拒绝(转换层不含该键)', () {
      final out = convertResponsesToChat({
        'input': 'hi',
        'previous_response_id': 'resp_x',
      });
      expect(out['messages'], hasLength(1));
    });
  });

  group('官方 Free 目录解析', () {
    test('从页面 HTML 解析 Free 行与 Context 列', () {
      // 结构取自 docs/plans/go:第二列是上下文窗口,Free 徽标是模型
      // 单元格里文本为 Free 的链接;没有 Free 徽标的行不收录。
      const html = '''
        <table><tbody>
        <tr><td><a href="/models/muse-ember-1-1-free">Muse Ember 1.1</a><a href="https://commandcode.ai/docs/resources/pricing-limits#muse-ember-1-1-free">Free</a></td><td>1M</td><td>—</td></tr>
        <tr><td><a href="/models/subq-savant-1-4-free">SubQ Savant 1.4</a><a href="https://commandcode.ai/docs/resources/pricing-limits#subq-savant-1-4-free">Free</a></td><td>4.2M</td><td>—</td></tr>
        <tr><td><a href="/models/flint-v1-1-free">Flint 1.1</a><a href="https://commandcode.ai/docs/resources/pricing-limits#flint-free">Free</a></td><td>262K</td><td>—</td></tr>
        <tr><td><a href="/models/gpt-6-luna">GPT-6 Luna</a></td><td>1.1M</td><td>—</td></tr>
        </tbody></table>
      ''';
      final entries = CcFreeCatalog.parseHtml(html);
      expect(entries.length, 3, reason: '无 Free 徽标的行不收录');
      expect(entries.map((e) => e.contextK).toList(), [1000, 4200, 262]);
      final keys = entries.expand((e) => e.keys).toSet();
      expect(
        keys,
        containsAll(['museember11', 'subqsavant14', 'flintv11', 'flint11']),
      );
    });

    test('未标注 FREE 徽标的行即使价格显示 Free 也不算', () {
      // 用户要求:价格列出现 Free(划线价/活动价)但没有官方 FREE 徽标的
      // 行属于虚假免费,不能确认。徽标必须是模型名单元格里指向
      // pricing-limits 的 Free 链接。
      const html = '''
        <table><tbody>
        <tr><td><a href="/models/fake-free">Fake Free</a></td><td>1M</td><td>Free</td><td>Free</td></tr>
        <tr><td><a href="/models/price-only">Price Only</a></td><td>1M</td><td><a href="#free-deal">Free</a></td><td>Free</td></tr>
        <tr><td><a href="/models/linked-free">Linked Free</a><a href="#free-deal">Free</a></td><td>1M</td><td>Free</td></tr>
        <tr><td><a href="/models/crux-alpha-free">Crux Alpha</a><a href="https://commandcode.ai/docs/resources/pricing-limits#crux-alpha-free">Free</a></td><td>1M</td><td>Free</td></tr>
        </tbody></table>
      ''';
      final entries = CcFreeCatalog.parseHtml(html);
      expect(entries.length, 1, reason: '只有带官方 FREE 徽标的行才收录');
      expect(entries.single.keys, contains('cruxalpha'));
      expect(entries.single.contextK, 1000);
    });

    test('Context 列换算成 K tokens', () {
      expect(CcFreeCatalog.parseContextK('1M'), 1000);
      expect(CcFreeCatalog.parseContextK('4.2M'), 4200);
      expect(CcFreeCatalog.parseContextK('256K'), 256);
      expect(CcFreeCatalog.parseContextK('—'), null);
    });
  });

  group('会话派生', () {
    test('deriveSessionId 确定性 + UUID 形状 + 首条非 user 后不参与', () {
      final body = buildCcRequest({
        'model': 'm',
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'hello'},
            ],
          },
          {
            'role': 'assistant',
            'content': 'prev',
          },
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'later'},
            ],
          },
        ],
      }, device: DeviceProfile());
      final a = deriveSessionId('user_k', body);
      final b = deriveSessionId('user_k', body);
      expect(a, b);
      expect(isWireUuid(a), true);
      // 首条非 user 消息之后的输入不参与 → 只差 later 也应该相同
      final body2 = buildCcRequest({
        'model': 'm',
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'hello'},
            ],
          },
          {
            'role': 'assistant',
            'content': 'prev',
          },
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'DIFFERENT'},
            ],
          },
        ],
      }, device: DeviceProfile());
      expect(deriveSessionId('user_k', body2), a);
    });

    test('客户端 session header 优先', () {
      final body = buildCcRequest({
        'model': 'm',
        'messages': [
          {
            'role': 'user',
            'content': 'hi',
          },
        ],
      }, device: DeviceProfile());
      final id = getSessionId(
        incomingHeaders: {'x-session-id': 'session-abcdef'},
        apiKey: 'user_k',
        promptCacheKey: null,
        ccBody: body,
      );
      expect(id, 'session-abcdef');
    });
  });
}