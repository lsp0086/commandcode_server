import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 设备档案:指纹 / config.environment / config.workingDir / x-project-slug /
/// lifecycle.os 共用同一份(见 cc_fingerprint.dart)。
class DeviceProfile {
  DeviceProfile({String? projectDir})
    : projectDir = (projectDir != null && projectDir.isNotEmpty)
          ? projectDir
          : CcDefaults.defaultProjectDir;

  final String projectDir;

  String get slug => slugifyProjectPath(projectDir);
}

/// CC 线常量(对齐 command-code@1.96.2 源码)。
class CcDefaults {
  CcDefaults._();

  /// 上游校验的 CLI 协议版本。npm 上有新版本只告警、不自动改。
  static const String protocolVersion = '1.96.2';

  static const String upstreamOrigin = 'https://api.commandcode.ai';

  static const String defaultProjectDir = r'C:\Users\dev\projects\app';
  static const String defaultModel = 'deepseek/deepseek-v4-flash';
  static const int defaultMaxTokens = 64000;
  static const int maxTokensCap = 200000;

  /// 信封 mode。服务端枚举(真机 400 报出来的):
  /// agent | learning | custom-agent | custom-agent-create | title-gen |
  /// tool-desc | compact | vision
  static const String cliMode = 'agent';

  /// lifecycle metadata 的 mode(注意这是另一个枚举):interactive | non-interactive
  static const String cliSessionMode = 'interactive';
}

/// CLI 的 slug 规则:对完整工作目录做 slugify,空则 "root"。
/// slug 与 config.workingDir 同源:slug = slugify(workingDir)。
String slugifyProjectPath(String path) {
  final s = path
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  return s.isEmpty ? 'root' : s;
}

String generateTraceparent() {
  final r = Random.secure();
  final traceId = List.generate(16, (_) => r.nextInt(256));
  final parentId = List.generate(8, (_) => r.nextInt(256));
  final th = traceId.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  final ph = parentId.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '00-$th-$ph-01';
}

int nowUnix() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// 信封 config.date:UTC 当天。
String ccDateStr() => DateTime.now().toUtc().toIso8601String().substring(0, 10);

final Random _rng = Random.secure();

/// UUID v4(CLI 侧 randomUUID 的对等物)。
String newUuid() {
  final b = List<int>.generate(16, (_) => _rng.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// CC 线上信封的 threadId 只接受合法 UUID(CLI 的 toWireThreadId):
/// 非 UUID 的 session 值一律不发。
bool isWireUuid(String? v) {
  if (v == null) return false;
  return RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  ).hasMatch(v);
}

/// CLI 的 toWireToolOutput:只取文本块,用 '\n' 拼接。
String toWireToolOutputValue(dynamic content) {
  if (content is String) return content;
  if (content is List) {
    final parts = <String>[];
    for (final c in content) {
      if (c is Map && c['type'] == 'text') {
        parts.add((c['text'] ?? '').toString());
      }
    }
    return parts.join('\n');
  }
  if (content == null) return '';
  return content.toString();
}

dynamic tryParseJson(String? str) {
  if (str == null) return {};
  try {
    return jsonDecode(str);
  } catch (_) {
    return {};
  }
}

/// 客户端未提供会话标识时按请求内容派生(sha1(apiKey + model + system +
/// 首个非 user 消息之前的连续 user 文本)),格式化为 UUID。
String deriveSessionId(String apiKey, Map<String, dynamic> ccBody) {
  final params = (ccBody['params'] as Map?) ?? const {};
  final builder = BytesBuilder(copy: false);
  void feed(String s) {
    builder.add(utf8.encode(s));
    builder.add(const [0]); // '\0'
  }

  feed(apiKey);
  feed((params['model'] ?? '').toString());
  final system = params['system'];
  if (system is List) {
    for (final b in system) {
      if (b is Map && b['text'] is String) feed(b['text'] as String);
    }
  }
  final messages = params['messages'];
  if (messages is List) {
    for (final msg in messages) {
      if (msg is! Map) continue;
      if (msg['role'] != 'user') break; // assistant / tool 起始后不参与派生
      final content = msg['content'];
      if (content is! List) continue;
      for (final p in content) {
        if (p is Map && p['type'] == 'text' && p['text'] is String) {
          feed(p['text'] as String);
        }
      }
    }
  }
  final bytes = sha1.convert(builder.takeBytes()).bytes;
  // 只取前 16 字节(Node 侧 digest().subarray(0,16));sha1 是 20 字节,
  // 不截断会得到 44 字符的非 UUID 串。
  final b = bytes.sublist(0, 16);
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// 优先从客户端传来的 session 类 header 获取;否则按请求内容派生。
String getSessionId({
  required Map<String, dynamic> incomingHeaders,
  required String apiKey,
  String? promptCacheKey,
  required Map<String, dynamic> ccBody,
}) {
  final candidates = <dynamic>[
    incomingHeaders['x-session-id'],
    incomingHeaders['x-claude-code-session-id'],
    incomingHeaders['session_id'],
    promptCacheKey,
  ];
  for (final id in candidates) {
    if (id is String && id.length >= 8) return id;
  }
  return deriveSessionId(apiKey, ccBody);
}

/// /v1/generate 的 9 键信封(threadId 由转发侧重排时插入)。
///
/// [openaiReq] 是 OpenAI 形状的请求体(Map)。返回的 Map 键顺序:
/// config, memory, taste, skills, permissionMode, mode, params。
/// params 内字段顺序对齐 CLI 抓包:model, messages, max_tokens, stream,
/// (system), (temperature), (reasoning_effort), tools, (tool_choice),
/// (parallel_tool_calls)。
Map<String, dynamic> buildCcRequest(
  Map<String, dynamic> openaiReq, {
  required DeviceProfile device,
  String cliMode = CcDefaults.cliMode,
  bool emptySystemPlaceholder = true,
}) {
  final model = openaiReq['model'];
  final messages = openaiReq['messages'];
  final maxTokens = openaiReq['max_tokens'];
  final temperature = openaiReq['temperature'];
  final tools = openaiReq['tools'];
  final reasoningEffort = openaiReq['reasoning_effort'];
  final toolChoice = openaiReq['tool_choice'];
  final parallelToolCalls = openaiReq['parallel_tool_calls'];
  final promptCacheKey = openaiReq['prompt_cache_key'];

  // 提取系统提示:OpenAI 的 system / developer 都映射为系统提示。
  // 形态对齐 CLI 的 toWireSystem —— 块数组,非最后一块补 \n,cache_control 逐块保留。
  final systemBlocks = <Map<String, dynamic>>[];
  final chatMessages = <dynamic>[];
  if (messages is List) {
    for (final m in messages) {
      if (m is! Map) continue;
      final role = m['role'];
      if (role == 'system' || role == 'developer') {
        final content = m['content'];
        if (content is String) {
          if (content.isNotEmpty) {
            systemBlocks.add({'type': 'text', 'text': content});
          }
        } else if (content is List) {
          for (final c in content) {
            if (c is! Map) continue;
            final text = c['text'] ?? c['content'] ?? '';
            if ((text == '' || text == null) && c['cache_control'] == null) {
              continue;
            }
            final block = <String, dynamic>{
              'type': 'text',
              'text': (text ?? '').toString(),
            };
            if (c['cache_control'] != null) {
              block['cache_control'] = c['cache_control'];
            }
            systemBlocks.add(block);
          }
        } else if (content != null) {
          systemBlocks.add({'type': 'text', 'text': content.toString()});
        }
      } else {
        chatMessages.add(m);
      }
    }
  }
  for (var i = 0; i < systemBlocks.length - 1; i++) {
    systemBlocks[i]['text'] = '${systemBlocks[i]['text']}\n';
  }

  // tool_call_id → tool_name 反查表(名字原样透传,不重命名)
  final toolNameMap = <String, String>{};
  for (final msg in chatMessages) {
    if (msg is Map && msg['role'] == 'assistant' && msg['tool_calls'] is List) {
      for (final tc in msg['tool_calls'] as List) {
        if (tc is Map && tc['id'] != null) {
          final fn = tc['function'];
          toolNameMap[tc['id'].toString()] =
              (fn is Map ? (fn['name'] ?? '') : '').toString();
        }
      }
    }
  }

  final ccMessages = chatMessages.map<Map<String, dynamic>>((msg) {
    if (msg is! Map) {
      return {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': ''},
        ],
      };
    }
    final role = msg['role'];
    if (role == 'user') {
      final content = msg['content'];
      if (content is String) {
        return {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': content},
          ],
        };
      }
      if (content is List) {
        final parts = content
            .map<Map<String, dynamic>?>((part) {
              if (part is! Map) return null;
              if (part['type'] == 'image_url') {
                final url = (part['image_url'] is Map
                    ? (part['image_url']['url'] ?? '')
                    : '')
                    .toString();
                final mediaType = RegExp(
                  r'^data:([^;,]+)',
                ).firstMatch(url)?.group(1);
                final imagePart = <String, dynamic>{
                  'type': 'image',
                  'image': url,
                };
                if (mediaType != null) imagePart['mimeType'] = mediaType;
                return imagePart;
              }
              return Map<String, dynamic>.from(part);
            })
            .whereType<Map<String, dynamic>>()
            .toList();
        return {'role': 'user', 'content': parts};
      }
      return {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': (content ?? '').toString()},
        ],
      };
    }
    if (role == 'assistant') {
      final parts = <Map<String, dynamic>>[];
      // 思考内容必须回传:CC 在 thinking 模式下校验 reasoning 是否随历史带回。
      // 次序:[reasoning, text, tool-call],reasoning 在最前。
      final reasoning = extractAssistantReasoning(Map<String, dynamic>.from(msg));
      if (reasoning != null) {
        parts.add({'type': 'reasoning', 'text': reasoning});
      }
      final content = msg['content'];
      if (content is String) {
        if (content.isNotEmpty) parts.add({'type': 'text', 'text': content});
      } else if (content is List) {
        for (final part in content) {
          if (part is! Map) continue;
          if (part['type'] == 'text') {
            parts.add(Map<String, dynamic>.from(part));
          }
          // reasoning / thinking 块已由 extractAssistantReasoning 统一提取,
          // 不再原样透传(客户端可能用 thinking / summary 等别名,原样发上游会被丢掉)。
        }
      }
      if (msg['tool_calls'] is List) {
        for (final tc in msg['tool_calls'] as List) {
          if (tc is! Map) continue;
          final fn = tc['function'];
          final args = fn is Map ? fn['arguments'] : null;
          parts.add({
            'type': 'tool-call',
            'toolCallId': (tc['id'] ?? '').toString(),
            'toolName': (fn is Map ? (fn['name'] ?? '') : '').toString(),
            'input': args is String ? tryParseJson(args) : (args ?? {}),
          });
        }
      }
      return {'role': 'assistant', 'content': parts};
    }
    if (role == 'tool') {
      return {
        'role': 'tool',
        'content': [
          {
            'type': 'tool-result',
            'toolCallId': (msg['tool_call_id'] ?? '').toString(),
            'toolName':
                toolNameMap[(msg['tool_call_id'] ?? '').toString()] ??
                (msg['name'] ?? '').toString(),
            'output': {
              'type': 'text',
              'value': toWireToolOutputValue(msg['content']),
            },
          },
        ],
      };
    }
    // 未知 role 兜底:归一化为 user
    return {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': (msg['content'] ?? '').toString()},
      ],
    };
  }).toList();

  // 缓存断点:system 是块数组,断点可以原样留在 system 上。
  final hasCacheMarker =
      systemBlocks.any((b) => b['cache_control'] != null) ||
      ccMessages.any(
        (msg) =>
            msg['content'] is List &&
            (msg['content'] as List).any(
              (part) => part is Map && part['cache_control'] != null,
            ),
      );
  if (promptCacheKey is String &&
      promptCacheKey.isNotEmpty &&
      !hasCacheMarker &&
      systemBlocks.isNotEmpty) {
    systemBlocks[systemBlocks.length - 1]['cache_control'] = {
      'type': 'ephemeral',
    };
  }

  final body = <String, dynamic>{
    'config': {
      'workingDir': device.projectDir,
      'date': ccDateStr(),
      'environment': 'win32',
      'structure': <String>[],
      'isGitRepo': false,
      'currentBranch': '',
      'mainBranch': '',
      'gitStatus': '',
      'recentCommits': <String>[],
    },
    'memory': null,
    'taste': null,
    'skills': null, // CLI 发 null,不是空串
    'permissionMode': 'standard',
    'mode': cliMode,
    // threadId 需为合法 UUID,否则整键省略(CLI 的 toWireThreadId)——
    // 在转发侧拿到 sessionId 后补
    'params': <String, dynamic>{
      'model': (model is String && model.isNotEmpty)
          ? model
          : CcDefaults.defaultModel,
      'messages': ccMessages,
      'max_tokens': _clampMaxTokens(maxTokens),
      'stream': true, // CC API 总是 stream
    },
  };

  final params = body['params'] as Map<String, dynamic>;
  if (systemBlocks.isNotEmpty) {
    params['system'] = systemBlocks;
  } else if (emptySystemPlaceholder) {
    // CC 上游在 params.system 缺省时会注入约 7.5K token 默认提示词,
    // 发一个空格占位即可绕过(真机验证 7653 → 85)。
    params['system'] = [
      {'type': 'text', 'text': ' '},
    ];
  }
  if (temperature != null) params['temperature'] = temperature;

  if (reasoningEffort != null) params['reasoning_effort'] = reasoningEffort;

  // CLI 总是下发 tools(没有工具时是空数组);只有 name/description/input_schema。
  final wireTools = <Map<String, dynamic>>[];
  if (tools is List) {
    for (final t in tools) {
      if (t is! Map) continue;
      final fn = t['function'];
      wireTools.add({
        'name': (fn is Map ? (fn['name'] ?? '') : (t['name'] ?? '')).toString(),
        'description':
            (fn is Map ? (fn['description'] ?? '') : (t['description'] ?? ''))
                .toString(),
        'input_schema': fn is Map
            ? (fn['parameters'] ?? t['input_schema'] ?? {'type': 'object', 'properties': {}})
            : (t['input_schema'] ?? {'type': 'object', 'properties': {}}),
      });
    }
  }
  params['tools'] = wireTools;

  if (toolChoice != null) {
    final isNone = toolChoice == 'none' ||
        (toolChoice is Map && toolChoice['type'] == 'none');
    if (isNone) {
      // none 表示本轮禁用工具:CC 枚举只有 auto/any/tool,传 none 会被 400。
      params['tools'] = <Map<String, dynamic>>[];
    } else if (toolChoice is String) {
      const map = {'auto': 'auto', 'required': 'any'};
      params['tool_choice'] = {'type': map[toolChoice] ?? 'auto'};
    } else if (toolChoice is Map && toolChoice['type'] == 'function') {
      final fn = toolChoice['function'];
      params['tool_choice'] = {
        'type': 'tool',
        'name': fn is Map ? (fn['name'] ?? '') : '',
      };
    } else {
      params['tool_choice'] = toolChoice;
    }
  }

  if (parallelToolCalls != null) {
    params['parallel_tool_calls'] = parallelToolCalls;
  }

  return body;
}

int _clampMaxTokens(dynamic maxTokens) {
  final n = maxTokens is int ? maxTokens : int.tryParse('${maxTokens ?? ''}');
  final base = (n != null && n > 0) ? n : CcDefaults.defaultMaxTokens;
  return base > CcDefaults.maxTokensCap ? CcDefaults.maxTokensCap : base;
}

/// 从 assistant 消息里提取思考内容(兼容各客户端的多种写法)。
///
/// 客户端回传历史时的思考内容写法不统一:
///   · reasoning_content: "..."              (OpenAI 风格字符串)
///   · reasoning_content: [{text: "..."}]    (块数组)
///   · reasoning: "..."                      (OpenRouter 风格)
///   · content: [{type: "reasoning", ...}]   (内容块形式)
///   · content: [{type: "thinking", ...}]    (Anthropic 风格)
/// 任意一种都能取到就返回拼接后的文本,取不到返回 null。
String? extractAssistantReasoning(Map<String, dynamic> msg) {
  final direct = _reasoningTextOf(msg['reasoning_content']);
  if (direct != null) return direct;
  final alt = _reasoningTextOf(msg['reasoning']);
  if (alt != null) return alt;
  final content = msg['content'];
  if (content is List) {
    final buf = StringBuffer();
    for (final part in content) {
      if (part is! Map) continue;
      final type = part['type'];
      if (type != 'reasoning' && type != 'thinking') continue;
      final t = _reasoningTextOf(part['text'] ?? part['thinking'] ?? part['content']);
      if (t != null) buf.write(t);
    }
    final s = buf.toString();
    if (s.isNotEmpty) return s;
  }
  return null;
}

/// 思考内容字段 → 纯文本(字符串直接用;块数组按 text/thinking/content 拼接)。
String? _reasoningTextOf(dynamic v) {
  if (v == null) return null;
  if (v is String) {
    final s = v.trim();
    return s.isEmpty ? null : v;
  }
  if (v is List) {
    final buf = StringBuffer();
    for (final e in v) {
      final t = _reasoningTextOf(e);
      if (t != null) buf.write(t);
    }
    final s = buf.toString();
    return s.isEmpty ? null : s;
  }
  if (v is Map) {
    final t = _reasoningTextOf(v['text'] ?? v['thinking'] ?? v['content']);
    if (t != null) return t;
  }
  return null;
}

/// 客户端回传历史时缺失的思考内容,用这段占位。
///
/// 上游(thinking 模型)要求「历史里每条 assistant 消息都带回 reasoning_content」,
/// 客户端把思考内容丢掉时整轮 400;用占位补齐能让对话继续。
/// 占位必须是**非空**文本:空串会被上游判为「没带」。
const String kMissingReasoningPlaceholder = '(reasoning omitted)';

/// 给历史里缺思考内容的 assistant 消息补占位(客户端已带回的保持原样)。
///
/// 返回新的消息列表;原列表不变。
List<dynamic> backfillAssistantReasoning(List<dynamic>? messages) {
  if (messages == null) return const [];
  return messages.map((m) {
    if (m is! Map || m['role'] != 'assistant') return m;
    final msg = Map<String, dynamic>.from(m);
    if (extractAssistantReasoning(msg) != null) return m;
    msg['reasoning_content'] = kMissingReasoningPlaceholder;
    return msg;
  }).toList();
}

/// 历史里是否存在「assistant 消息缺思考内容」(需要补占位重发)。
bool needsReasoningBackfill(List<dynamic>? messages) {
  if (messages == null) return false;
  for (final m in messages) {
    if (m is! Map || m['role'] != 'assistant') continue;
    if (extractAssistantReasoning(Map<String, dynamic>.from(m)) == null) return true;
  }
  return false;
}