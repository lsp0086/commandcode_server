import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'cc_envelope.dart';
import 'cc_errors.dart';

/// 从 Authorization: Bearer 或 x-api-key 提取 `user_` 开头的 Key。
/// 返回 null 表示缺失或格式不对。
String? getApiKeyFromHeaders(Map<String, dynamic> headers) {
  final auth = (headers['authorization'] ?? headers['Authorization'] ?? '').toString();
  if (auth.startsWith('Bearer ')) {
    final m = RegExp(r'user_[a-zA-Z0-9_-]+').firstMatch(auth.substring(7));
    if (m != null) return m.group(0);
  }
  final xKey = (headers['x-api-key'] ?? headers['X-Api-Key'] ?? '').toString();
  if (xKey.isNotEmpty) {
    final m = RegExp(r'user_[a-zA-Z0-9_-]+').firstMatch(xKey);
    if (m != null) return m.group(0);
  }
  return null;
}

// ── Anthropic /v1/messages → OpenAI Chat ─────────────────────────

Map<String, dynamic> convertAnthropicToOpenAI(Map<String, dynamic> req) {
  String systemPrompt = '';
  List<Map<String, dynamic>>? systemBlocks;
  final sys = req['system'];
  if (sys != null) {
    if (sys is String) {
      systemPrompt = sys;
    } else if (sys is List) {
      systemBlocks = <Map<String, dynamic>>[];
      for (final b in sys) {
        if (b is Map && b['type'] == 'text') {
          final blk = <String, dynamic>{
            'type': 'text',
            'text': (b['text'] ?? '').toString(),
          };
          if (b['cache_control'] != null) blk['cache_control'] = b['cache_control'];
          systemBlocks.add(blk);
        }
      }
      systemPrompt = systemBlocks.map((b) => b['text'].toString()).join('\n');
    }
  }

  final toolNameFromId = <String, String>{};
  final openaiMessages = <Map<String, dynamic>>[];

  if (systemPrompt.isNotEmpty) {
    openaiMessages.add({
      'role': 'system',
      'content': (systemBlocks != null && systemBlocks.isNotEmpty)
          ? systemBlocks
          : systemPrompt,
    });
  }

  final messages = req['messages'];
  if (messages is List) {
    for (final msg in messages) {
      if (msg is! Map) continue;
      if (msg['role'] == 'assistant') {
        var textContent = '';
        var thinkingContent = '';
        final textParts = <Map<String, dynamic>>[];
        var textHasCache = false;
        final toolCalls = <Map<String, dynamic>>[];
        final blocks = msg['content'] is List
            ? (msg['content'] as List)
            : [
                {'type': 'text', 'text': (msg['content'] ?? '').toString()},
              ];
        for (final block in blocks) {
          if (block is! Map) continue;
          if (block['type'] == 'text') {
            textContent += (block['text'] ?? '').toString();
            final part = <String, dynamic>{
              'type': 'text',
              'text': (block['text'] ?? '').toString(),
            };
            if (block['cache_control'] != null) {
              part['cache_control'] = block['cache_control'];
              textHasCache = true;
            }
            textParts.add(part);
          } else if (block['type'] == 'thinking') {
            thinkingContent += (block['thinking'] ?? '').toString();
          } else if (block['type'] == 'tool_use') {
            toolNameFromId[(block['id'] ?? '').toString()] =
                (block['name'] ?? '').toString();
            toolCalls.add({
              'id': block['id'],
              'type': 'function',
              'function': {
                'name': (block['name'] ?? '').toString(),
                'arguments': jsonEncode(block['input'] ?? {}),
              },
            });
          }
        }
        final assistantMsg = <String, dynamic>{
          'role': 'assistant',
          'content': (textParts.length > 1 || textHasCache)
              ? textParts
              : (textContent.isNotEmpty ? textContent : null),
        };
        if (thinkingContent.isNotEmpty) {
          assistantMsg['reasoning_content'] = thinkingContent;
        }
        if (toolCalls.isNotEmpty) assistantMsg['tool_calls'] = toolCalls;
        openaiMessages.add(assistantMsg);
      } else if (msg['role'] == 'user') {
        var textContent = '';
        final parts = <Map<String, dynamic>>[];
        var textHasCache = false;
        final toolResults = <Map<String, dynamic>>[];
        final content = msg['content'];
        if (content is String) {
          textContent = content;
        } else if (content is List) {
          for (final block in content) {
            if (block is! Map) continue;
            if (block['type'] == 'text') {
              textContent += (block['text'] ?? '').toString();
              final part = <String, dynamic>{
                'type': 'text',
                'text': (block['text'] ?? '').toString(),
              };
              if (block['cache_control'] != null) {
                part['cache_control'] = block['cache_control'];
                textHasCache = true;
              }
              parts.add(part);
            } else if (block['type'] == 'image') {
              // Anthropic 图片块:{type:'image', source:{type:'base64', media_type, data}}
              final s = block['source'];
              String url = '';
              if (s is Map) {
                if (s['type'] == 'base64' && s['data'] != null) {
                  url = 'data:${s['media_type'] ?? 'image/png'};base64,${s['data']}';
                } else if (s['url'] != null) {
                  url = s['url'].toString();
                }
              }
              if (url.isNotEmpty) {
                parts.add({'type': 'image_url', 'image_url': {'url': url}});
              }
            } else if (block['type'] == 'tool_result') {
              toolResults.add(Map<String, dynamic>.from(block));
            }
          }
        }
        // tool_result 优先入队:OpenAI 语义要求 tool 消息紧跟 assistant 的
        // tool_calls,同一条 user 消息里的文本要排在 tool 结果之后
        for (final tr in toolResults) {
          final tc = tr['content'];
          final toolContent = tc is String
              ? tc
              : tc is List
                  ? tc.map((c) => c is Map ? (c['text'] ?? '') : '').join('\n')
                  : (tc ?? '').toString();
          final toolMsg = <String, dynamic>{
            'role': 'tool',
            'tool_call_id': (tr['tool_use_id'] ?? '').toString(),
            'content': toolContent,
          };
          final name = toolNameFromId[(tr['tool_use_id'] ?? '').toString()];
          if (name != null && name.isNotEmpty) toolMsg['name'] = name;
          openaiMessages.add(toolMsg);
        }
        if (parts.isNotEmpty || textContent.isNotEmpty) {
          final singleText =
              parts.length <= 1 &&
              (parts.isEmpty || parts[0]['type'] == 'text') &&
              !textHasCache;
          openaiMessages.add({
            'role': 'user',
            'content': singleText ? textContent : parts,
          });
        }
      }
    }
  }

  final out = <String, dynamic>{
    'model': (req['model'] is String && (req['model'] as String).isNotEmpty)
        ? req['model']
        : CcDefaults.defaultModel,
    'messages': openaiMessages,
    'max_tokens': req['max_tokens'] ?? CcDefaults.defaultMaxTokens,
    'stream': req['stream'] == true,
  };

  final tools = req['tools'];
  if (tools is List && tools.isNotEmpty) {
    out['tools'] = tools
        .whereType<Map>()
        .map(
          (t) => {
            'type': 'function',
            'function': {
              'name': (t['name'] ?? '').toString(),
              'description': (t['description'] ?? '').toString(),
              'parameters':
                  t['input_schema'] ?? {'type': 'object', 'properties': {}},
            },
          },
        )
        .toList();
  }

  final tc = req['tool_choice'];
  if (tc != null) {
    if (tc is Map) {
      if (tc['type'] == 'auto' || tc['type'] == null) {
        out['tool_choice'] = 'auto';
      } else if (tc['type'] == 'any') {
        out['tool_choice'] = 'required';
      } else if (tc['type'] == 'tool') {
        out['tool_choice'] = {
          'type': 'function',
          'function': {'name': (tc['name'] ?? '').toString()},
        };
      } else if (tc['type'] == 'none') {
        out['tool_choice'] = 'none';
      }
    } else {
      out['tool_choice'] = tc;
    }
  }

  if (req['temperature'] != null) out['temperature'] = req['temperature'];
  if (req['top_p'] != null) out['top_p'] = req['top_p'];
  if (req['stop_sequences'] != null) out['stop'] = req['stop_sequences'];
  final metadata = req['metadata'];
  if (metadata is Map && metadata['user_id'] != null) {
    out['user'] = metadata['user_id'];
  }

  // Anthropic thinking → reasoning_effort(LiteLLM 标准映射)
  final thinking = req['thinking'];
  if (thinking is Map) {
    if (thinking['type'] == 'disabled' || thinking['type'] == 'none') {
      // 不发送 reasoning_effort
    } else if (thinking['type'] == 'adaptive') {
      out['reasoning_effort'] = (thinking['effort'] ?? 'medium').toString();
    } else if (thinking['budget_tokens'] != null) {
      final b = (thinking['budget_tokens'] as num).toInt();
      if (b >= 10000) {
        out['reasoning_effort'] = 'high';
      } else if (b >= 5000) {
        out['reasoning_effort'] = 'medium';
      } else {
        out['reasoning_effort'] = 'low';
      }
    }
  }

  return out;
}

// ── OpenAI Responses /v1/responses → Chat ────────────────────────

String responsesTextOf(dynamic content) {
  if (content is String) return content;
  if (content is List) {
    return content
        .map((p) => p is Map ? (p['text'] ?? '').toString() : '')
        .join('');
  }
  return '';
}

bool isResponsesImagePart(dynamic part) {
  return part is Map &&
      (part['type'] == 'input_image' || part['image_url'] != null);
}

List<Map<String, dynamic>> responsesImagePartsOf(dynamic parts) {
  if (parts is! List) return const [];
  final out = <Map<String, dynamic>>[];
  for (final part in parts) {
    if (!isResponsesImagePart(part)) continue;
    final p = part as Map;
    final raw = p['image_url'] ?? p['input_image'];
    String url = '';
    if (raw is String) {
      url = raw;
    } else if (raw is Map) {
      url = (raw['url'] ?? '').toString();
    }
    if (url.isNotEmpty) {
      out.add({'type': 'image_url', 'image_url': {'url': url}});
    }
  }
  return out;
}

// data URL 图片:一段文本里超过这个长度的 data URL 就当成"图"提出来单独发
const int inlineImageMin = 256 * 1024;
// 单张 data URL 上限:再大就不要了,只留占位说明
const int maxToolImageUrl = 12 * 1024 * 1024;
final RegExp _dataUrlRe = RegExp(
  r'data:image/[a-z0-9.+-]+;base64,[A-Za-z0-9+/=]+',
  caseSensitive: false,
);

({String text, List<String> images}) extractInlineImages(String text) {
  final images = <String>[];
  final stripped = text.replaceAllMapped(_dataUrlRe, (m) {
    final url = m.group(0)!;
    if (url.length < inlineImageMin) return url; // 小图留文本
    if (url.length > maxToolImageUrl) return '[image omitted: too large]';
    images.add(url);
    return '[image]';
  });
  return (text: stripped, images: images);
}

/// function_call_output.output 可能是字符串或内容块数组(可带图)。
({String text, List<String> images}) splitToolOutput(dynamic output) {
  if (output == null) return (text: '', images: const []);
  final texts = <String>[];
  final images = <String>[];
  void pushText(dynamic raw) {
    final r = extractInlineImages((raw ?? '').toString());
    if (r.text.isNotEmpty) texts.add(r.text);
    images.addAll(r.images);
  }

  if (output is String) {
    pushText(output);
  } else if (output is List) {
    for (final part in output) {
      if (part is! Map) continue;
      if (part['type'] == 'input_image' || part['type'] == 'image_url') {
        final raw = part['image_url'];
        final url = raw is String
            ? raw
            : raw is Map
                ? (raw['url'] ?? '').toString()
                : '';
        if (url.startsWith('data:')) {
          if (url.length <= maxToolImageUrl) {
            images.add(url);
          } else {
            texts.add('[image omitted: too large]');
          }
        } else if (url.isNotEmpty) {
          texts.add('[image: $url]');
        }
      } else if (part['text'] is String) {
        pushText(part['text']);
      } else {
        pushText(jsonEncode(part));
      }
    }
  } else {
    pushText(jsonEncode(output));
  }
  return (text: texts.where((s) => s.isNotEmpty).join('\n'), images: images);
}

/// 单条请求内"工具截图"总字节预算(从最新往回保留,超预算的老图换占位)。
/// 0 = 关闭。工具截图会随每一轮全量重传,是内存与首字延迟的头号杀手。
const int defaultToolImageBytes = 6 * 1024 * 1024;

void trimToolImages(List<Map<String, dynamic>> messages, {int budgetBytes = defaultToolImageBytes}) {
  if (budgetBytes <= 0) return;
  final refs = <({Map<String, dynamic> m, Map part})>[];
  for (final m in messages) {
    final content = m['content'];
    if (content is! List) continue;
    for (final part in content) {
      if (part is Map && part['_toolImage'] == true) {
        refs.add((m: m, part: part));
      }
    }
  }
  if (refs.isEmpty) return;
  final keep = <int>{};
  var used = 0;
  for (var i = refs.length - 1; i >= 0; i--) {
    final url = (refs[i].part['image_url'] is Map
            ? (refs[i].part['image_url']['url'] ?? '')
            : '')
        .toString();
    if (keep.isEmpty || used + url.length <= budgetBytes) {
      keep.add(i);
      used += url.length;
    }
  }
  if (keep.length == refs.length) return;
  for (var i = 0; i < refs.length; i++) {
    if (keep.contains(i)) continue;
    final content = refs[i].m['content'] as List;
    final idx = content.indexOf(refs[i].part);
    if (idx == -1) continue;
    content[idx] = {
      'type': 'text',
      'text': '[older tool screenshot omitted: image budget exceeded]',
    };
  }
}

String responsesReasoningOf(Map item) {
  final summary = item['summary'];
  if (summary is List && summary.isNotEmpty) {
    return summary.map((p) => p is Map ? (p['text'] ?? '') : '').join('');
  }
  final content = item['content'];
  if (content is List && content.isNotEmpty) {
    return content.map((p) => p is Map ? (p['text'] ?? '') : '').join('');
  }
  final text = item['text'];
  return text is String ? text : '';
}

String newResponsesId(String prefix) {
  final hex = newUuid().replaceAll('-', '');
  return prefix + hex.substring(0, 24);
}

/// Responses input → Chat messages(无状态:full input 每轮全带)。
/// 不支持 previous_response_id / store,收到直接 400。
Map<String, dynamic> convertResponsesToChat(Map<String, dynamic> req) {
  final messages = <Map<String, dynamic>>[];

  final instructions = req['instructions'];
  if (instructions != null) {
    final sys = responsesTextOf(instructions);
    if (sys.isNotEmpty) messages.add({'role': 'system', 'content': sys});
  }

  Map<String, dynamic>? pending; // 累积中的 assistant 消息
  final pendingToolImages = <Map<String, dynamic>>[];
  void flushToolImages() {
    if (pendingToolImages.isEmpty) return;
    messages.add({
      'role': 'user',
      'content': [
        {'type': 'text', 'text': '[images returned by tool calls]'},
        ...pendingToolImages,
      ],
    });
    pendingToolImages.clear();
  }

  Map<String, dynamic> ensurePending() =>
      pending ??= {'role': 'assistant', 'content': null, 'tool_calls': []};

  void flushPending() {
    if (pending == null) return;
    final p = pending!;
    if ((p['tool_calls'] as List).isEmpty) p.remove('tool_calls');
    if (p['reasoning_content'] == null) p.remove('reasoning_content');
    if (p['content'] == null && p['tool_calls'] == null) {
      pending = null;
      return;
    }
    messages.add(p);
    pending = null;
  }

  final input = req['input'];
  if (input is String) {
    messages.add({'role': 'user', 'content': input});
  } else if (input is List) {
    for (final item in input) {
      if (item is! Map) continue;
      final itemType = item['type'] ?? (item['role'] != null ? 'message' : null);
      // 非 function_call_output 的 item 打断 tool_result 序列,先 flush 图片
      if (itemType != 'function_call_output') flushToolImages();
      switch (itemType) {
        case 'reasoning':
          final t = responsesReasoningOf(item);
          if (t.isNotEmpty) {
            ensurePending()['reasoning_content'] = t;
          }
          break;
        case 'message':
          final text = responsesTextOf(item['content']);
          final images = responsesImagePartsOf(item['content']);
          final role = item['role'];
          if (role == 'assistant') {
            if (text.isNotEmpty) ensurePending()['content'] = text;
          } else if (role == 'system' || role == 'developer') {
            flushPending();
            messages.add({'role': 'system', 'content': text});
          } else if (images.isNotEmpty) {
            flushPending();
            messages.add({
              'role': 'user',
              'content': [
                if (text.isNotEmpty) {'type': 'text', 'text': text},
                ...images,
              ],
            });
          } else {
            flushPending();
            messages.add({'role': 'user', 'content': text});
          }
          break;
        case 'function_call':
          ensurePending()['tool_calls'].add({
            'id': (item['call_id'] ?? item['id'] ?? 'call_${newUuid().substring(0, 8)}').toString(),
            'type': 'function',
            'function': {
              'name': (item['name'] ?? '').toString(),
              'arguments': (item['arguments'] ?? '{}').toString(),
            },
          });
          break;
        case 'function_call_output':
          flushPending();
          final split = splitToolOutput(item['output']);
          messages.add({
            'role': 'tool',
            'tool_call_id': (item['call_id'] ?? '').toString(),
            'content': split.text,
          });
          if (split.images.isNotEmpty) {
            // 并行 tool_call 的图片统一累积,由 flushToolImages() 放到所有
            // tool_result 之后(CC/Anthropic 要求 tool_result 紧跟 tool_use)
            pendingToolImages.addAll(
              split.images.map(
                (url) => {
                  'type': 'image_url',
                  'image_url': {'url': url},
                  '_toolImage': true,
                },
              ),
            );
          }
          break;
        default:
          break;
      }
    }
  }
  flushPending();
  flushToolImages();

  // 统一裁剪工具截图(此时所有 item 都已转成 chat 形态)
  trimToolImages(messages);

  List<Map<String, dynamic>>? tools;
  final rawTools = req['tools'];
  if (rawTools is List && rawTools.isNotEmpty) {
    tools = rawTools
        .whereType<Map>()
        .where((t) => t['type'] == 'function' || t['name'] != null)
        .map(
          (t) => {
            'type': 'function',
            'function': {
              'name': (t['name'] ?? '').toString(),
              'description': (t['description'] ?? '').toString(),
              'parameters': t['parameters'] ?? {'type': 'object', 'properties': {}},
            },
          },
        )
        .toList();
    if (tools.isEmpty) tools = null;
  }

  Map<String, dynamic>? toolChoice;
  final tc = req['tool_choice'];
  if (tc is String) {
    toolChoice = {'type': tc};
  } else if (tc is Map && tc['name'] != null) {
    toolChoice = {
      'type': 'function',
      'function': {'name': tc['name']},
    };
  }

  final out = <String, dynamic>{
    'model': req['model'],
    'messages': messages,
    'stream': req['stream'] == true,
  };
  if (tools != null) out['tools'] = tools;
  if (toolChoice != null) out['tool_choice'] = toolChoice;
  if (req['max_output_tokens'] != null) {
    out['max_tokens'] = req['max_output_tokens'];
  }
  if (req['temperature'] != null) out['temperature'] = req['temperature'];
  if (req['top_p'] != null) out['top_p'] = req['top_p'];
  if (req['parallel_tool_calls'] != null) {
    out['parallel_tool_calls'] = req['parallel_tool_calls'];
  }
  final reasoning = req['reasoning'];
  final eff = reasoning is Map ? reasoning['effort'] : null;
  if (eff != null) out['reasoning_effort'] = eff;
  return out;
}

// ── Responses 响应构建 ─────────────────────────────────────

Map<String, dynamic> buildResponsesUsage(
  Map<String, dynamic>? usage,
  int fallbackOutputTokens,
) {
  final u = usage ?? {};
  normalizeUsage(u);
  final inTok = (u['inputTokens'] as num?)?.toInt() ?? 0;
  final outTok = (u['outputTokens'] as num?)?.toInt() ?? fallbackOutputTokens;
  final details = u['inputTokenDetails'];
  return {
    'input_tokens': inTok,
    'input_tokens_details': {
      'cached_tokens': (u['cachedInputTokens'] as num?)?.toInt() ?? 0,
      'cache_write_tokens':
          details is Map ? ((details['cacheWriteTokens'] as num?)?.toInt() ?? 0) : 0,
    },
    'output_tokens': outTok,
    'output_tokens_details': {'reasoning_tokens': 0},
    'total_tokens': inTok + outTok,
  };
}

List<Map<String, dynamic>> buildResponsesOutput(
  String fullText,
  String thinkingText,
  List<Map<String, dynamic>>? toolCalls,
) {
  final output = <Map<String, dynamic>>[];
  if (thinkingText.isNotEmpty) {
    output.add({
      'type': 'reasoning',
      'id': newResponsesId('rs_'),
      'summary': [
        {'type': 'summary_text', 'text': thinkingText},
      ],
    });
  }
  if (fullText.isNotEmpty) {
    output.add({
      'type': 'message',
      'id': newResponsesId('msg_'),
      'status': 'completed',
      'role': 'assistant',
      'content': [
        {
          'type': 'output_text',
          'text': fullText,
          'annotations': <dynamic>[],
        },
      ],
    });
  }
  for (final tc in toolCalls ?? const <Map<String, dynamic>>[]) {
    final fn = tc['function'];
    final rawArgs = fn is Map ? fn['arguments'] : '{}';
    output.add({
      'type': 'function_call',
      'id': newResponsesId('fc_'),
      'call_id': (tc['id'] ?? '').toString(),
      'name': fn is Map ? (fn['name'] ?? '').toString() : '',
      'arguments': rawArgs is String ? rawArgs : jsonEncode(rawArgs ?? {}),
      'status': 'completed',
    });
  }
  return output;
}

Map<String, dynamic> buildResponsesObject(
  String responseId,
  String model,
  int created,
  String fullText,
  String thinkingText,
  List<Map<String, dynamic>>? toolCalls,
  Map<String, dynamic>? usage, {
  required Map<String, dynamic> opts,
}) {
  final truncated = opts['finishReason'] == 'length';
  final paused = opts['finishReason'] == 'pause_turn';
  return {
    'id': responseId,
    'object': 'response',
    'created_at': created,
    'status': (truncated || paused) ? 'incomplete' : 'completed',
    'completed_at': nowUnix(),
    'error': null,
    'incomplete_details': truncated
        ? {'reason': 'max_output_tokens'}
        : paused
            ? {'reason': 'pause_turn'}
            : null,
    'input': opts['input'] ?? [],
    'instructions': opts['instructions'],
    'max_output_tokens': opts['max_output_tokens'],
    'model': model,
    'output': buildResponsesOutput(fullText, thinkingText, toolCalls),
    'output_text': fullText,
    'parallel_tool_calls': true,
    'previous_response_id': null,
    'reasoning': opts['reasoning'],
    'store': false,
    'temperature': opts['temperature'] ?? 1,
    'text': {
      'format': {'type': 'text'},
    },
    'tool_choice': opts['tool_choice'] ?? 'auto',
    'tools': opts['tools'] ?? [],
    'top_p': opts['top_p'] ?? 1,
    'truncation': 'disabled',
    'usage': buildResponsesUsage(usage, 0),
    'user': null,
    'metadata': {},
  };
}

// ── Anthropic 响应构建 ─────────────────────────────────────

/// Claude-format fake signature for thinking blocks。Anthropic 对 thinking
/// signature 做密码学校验,第三方代理无法伪造有效签名;Claude Code 的浅校验
/// 只要求 base64 以 'E' 开头、payload 首字节 0x12。payload 由思考文本派生,
/// 每个 block 的签名不同。
String fakeThinkingSignature(String thinkingText) {
  final seed = sha256
      .convert(utf8.encode(thinkingText.isNotEmpty ? thinkingText : 'cc-proxy-thinking'))
      .bytes;
  // 形状对齐 CLI:payload 首字节 0x12,后接长度与种子(由思考文本派生,
  // 每个 block 的签名不同)。Node 侧 subarray(0,64) 越界自动截断,
  // Dart sublist 会抛,这里直接用完整 32 字节。
  final raw = <int>[0x12, seed.length, ...seed];
  return base64.encode(raw);
}

Map<String, dynamic> buildAnthropicResponse(
  String model,
  String fullText,
  List<Map<String, dynamic>>? toolCalls,
  String finishReason,
  Map<String, dynamic>? usage,
  String thinkingText,
) {
  final content = <Map<String, dynamic>>[];
  if (thinkingText.isNotEmpty) {
    content.add({
      'type': 'thinking',
      'thinking': thinkingText,
      'signature': fakeThinkingSignature(thinkingText),
    });
  }
  if (fullText.isNotEmpty) {
    content.add({'type': 'text', 'text': fullText});
  }
  for (final tc in toolCalls ?? const <Map<String, dynamic>>[]) {
    final fn = tc['function'];
    content.add({
      'type': 'tool_use',
      'id': (tc['id'] ?? '').toString(),
      'name': fn is Map ? (fn['name'] ?? '').toString() : '',
      'input': fn is Map ? tryParseJson((fn['arguments'] ?? '{}').toString()) : {},
    });
  }
  final u = usage ?? {};
  normalizeUsage(u);
  // CC 未回报 usage 时按内容长度估算输出 token,避免客户端展示/记账为 0
  final estOut = ((fullText.length + thinkingText.length) / 4).ceil() +
      ((toolCalls?.length ?? 0) * 20);
  final outTok = estOut < 1 ? 1 : estOut;
  return {
    'id': 'msg_${newUuid().substring(0, 12)}',
    'type': 'message',
    'role': 'assistant',
    'model': model,
    'content': content,
    'stop_reason': mapAnthropicStopReason(finishReason),
    'stop_sequence': null,
    'usage': {
      'input_tokens': anthropicInputTokens(u),
      'output_tokens': (u['outputTokens'] as num?)?.toInt() ?? outTok,
      'cache_creation_input_tokens':
          (u['inputTokenDetails'] is Map ? ((u['inputTokenDetails']['cacheWriteTokens'] as num?)?.toInt() ?? 0) : 0),
      'cache_read_input_tokens': (u['cachedInputTokens'] as num?)?.toInt() ?? 0,
    },
  };
}