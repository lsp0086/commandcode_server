import 'dart:convert';

import 'cc_convert.dart';
import 'cc_errors.dart';
import 'cc_envelope.dart';

/// 模型输出循环中断信号:translator 检测到尾部周期重复 / 同工具连调时抛出,
/// 调用方捕获后掐断上游、保活重试。
class LoopBreak implements Exception {
  LoopBreak(this.detail);

  final String detail;

  @override
  String toString() => 'LoopBreak($detail)';
}

/// 文本尾部周期重复检测:对最近窗口做 KMP 最小周期判定。
/// 窗口整体由同一小块重复 3 次以上铺满即判循环,避免逐 period 扫描的高开销。
bool hasTripleRepeatWindow(String tail) {
  const windows = [240, 600, 1200];
  for (final w in windows) {
    if (tail.length < w) continue;
    final seg = tail.substring(tail.length - w);
    final p = _minPeriod(seg);
    if (p >= 16 && w >= p * 3 && _isPeriodic(seg, p)) return true;
  }
  // 短文本:整体够 3 个周期也算(至少 96 字,避免误杀短回复)。
  if (tail.length >= 96 && tail.length < 240) {
    final p = _minPeriod(tail);
    if (p >= 16 && tail.length >= p * 3 && _isPeriodic(tail, p)) return true;
  }
  return false;
}

int _minPeriod(String s) {
  final n = s.length;
  final pi = List<int>.filled(n, 0);
  for (var i = 1; i < n; i++) {
    var j = pi[i - 1];
    while (j > 0 && s.codeUnitAt(i) != s.codeUnitAt(j)) {
      j = pi[j - 1];
    }
    if (s.codeUnitAt(i) == s.codeUnitAt(j)) j++;
    pi[i] = j;
  }
  final p = n - pi[n - 1];
  return p <= 0 ? n : p;
}

bool _isPeriodic(String s, int p) {
  for (var i = p; i < s.length; i++) {
    if (s.codeUnitAt(i) != s.codeUnitAt(i - p)) return false;
  }
  return true;
}

/// CC NDJSON → OpenAI SSE。与 proxy.mjs 的 createSseTranslator 逐分支对齐。
class OpenAiSseTranslator {
  OpenAiSseTranslator(this.model, this.completionId, this.created);

  final String model;
  final String completionId;
  final int created;

  String lastCcEvent = '';
  Map<String, dynamic>? upstreamError;

  int inputTokens = 0;
  int outputTokens = 0;
  int cachedInputTokens = 0;
  bool get hasOutput => _chunkIndex > 0 || _toolCallIndex > 0;

  /// 诊断用:文本 / 思考前缀(最多 120 字符),用于确认下游收到的是真实内容。
  final StringBuffer _textPreview = StringBuffer();
  final StringBuffer _reasoningPreview = StringBuffer();
  String get textPreview => _textPreview.length > 120
      ? '${_textPreview.toString().substring(0, 120)}…'
      : _textPreview.toString();

  /// 诊断用:上游原始 finishReason → 归一化后的值。
  String get debugFinishReason =>
      '${_rawFinishReason ?? '-'}/${_finishReason ?? '-'}';

  /// 续跑判定用:本回合工具调用数量、正文总长度、是否以正常 stop 收尾。
  int get toolCallCount => _toolCallIndex;
  int get textLength => _textLength;

  /// 自动续流审计用:本回合正文(最多前 6000 字,审计只看结论不需要全文)。
  String get auditText => _fullText.toString();
  bool get finishedWithStop => _sawFinish && _finishReason == 'stop';

  /// 部分结束:上游以 length(输出撞 max_tokens 被截断)或 pause_turn(主动暂停
  /// 长回合)收尾,且本回合没有可让客户端继续执行的工具调用。这类 finish 不能
  /// 当成功直接透传给 IDE(否则任务在中途被当成正常结束),代理要扣住并接管。
  bool get isPartialEnd {
    if (!_sawFinish || _toolCallIndex > 0) return false;
    return _finishReason == 'length' || _finishReason == 'pause_turn';
  }

  /// finish 块是否应先扣住、等代理决策(续跑/审计/假审批)后再写:
  /// 正常 stop(零工具调用)与部分结束(length/pause_turn)都需要接管;
  /// tool_calls 等客户端可直接驱动的正常回合不扣。
  bool get isHoldableFinish {
    if (!_sawFinish || _toolCallIndex > 0) return false;
    return _finishReason == 'stop' ||
        _finishReason == 'length' ||
        _finishReason == 'pause_turn';
  }

  String get reasoningPreview => _reasoningPreview.length > 120
      ? '${_reasoningPreview.toString().substring(0, 120)}…'
      : _reasoningPreview.toString();

  bool _sawFinish = false;
  int _chunkIndex = 0;
  int _textLength = 0;
  final StringBuffer _fullText = StringBuffer();
  int _fullTextLen = 0;
  String? _rawFinishReason;
  String? _finishReason;
  String? _unsupportedFinishReason;
  Map<String, dynamic>? _usage;
  int _toolCallIndex = 0;

  /// 循环检测:最近正文尾部(上限 1500 字,避免无界增长)。
  String _loopTail = '';
  String? _lastToolSig;
  String? _lastToolName;
  int _sameToolSigStreak = 0;
  int _sameToolNameStreak = 0;

  /// 循环重提时带给上游的重复片段(尾部最多 300 字)。
  String get loopExcerpt => _loopTail.length > 300
      ? _loopTail.substring(_loopTail.length - 300)
      : _loopTail;

  static String makeChunk(
    String id,
    int created,
    String model,
    Map<String, dynamic> delta,
    String? finishReason,
    Map<String, dynamic>? usage,
  ) {
    final chunk = <String, dynamic>{
      'id': id,
      'object': 'chat.completion.chunk',
      'created': created,
      'model': model,
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': finishReason},
      ],
    };
    if (usage != null) chunk['usage'] = usage;
    return 'data: ${jsonEncode(chunk)}\n\n';
  }

  /// 解析一行 NDJSON,返回待写出的 SSE data 行;无内容返回 null。
  List<String>? parseLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed == '[DONE]' || trimmed.startsWith(':')) {
      return null;
    }
    Map<String, dynamic> event;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      event = decoded;
    } catch (_) {
      return null;
    }
    final type = event['type'];
    if (type is! String) return null;
    lastCcEvent = type;

    final out = <String>[];
    switch (type) {
      case 'text-start':
      case 'reasoning-start':
      case 'start':
      case 'start-step':
        break;

      case 'text-delta':
        final text = (event['text'] ?? event['delta'] ?? '').toString();
        if (text.isEmpty) break;
        _textLength += text.length;
        _fullTextLen += text.length;
        if (_fullTextLen <= 6000) _fullText.write(text);
        if (_textPreview.length < 120) _textPreview.write(text);
        _loopTail += text;
        if (_loopTail.length > 1500) {
          _loopTail = _loopTail.substring(_loopTail.length - 1500);
        }
        // 同一段话来回说、越说越长:尾部窗口被同一小块铺满 3 次即判循环。
        // 阈值:周期 ≥16 字(避免短句/标点误杀),窗口至少够 3 个周期。
        if (_textLength >= 240 && hasTripleRepeatWindow(_loopTail)) {
          throw LoopBreak('text-repeat len=$_textLength');
        }
        final delta = _chunkIndex == 0
            ? {'role': 'assistant', 'content': text}
            : {'content': text};
        _chunkIndex++;
        out.add(makeChunk(completionId, created, model, delta, null, null));
        break;

      case 'reasoning-delta':
        final text = (event['text'] ?? '').toString();
        if (text.isEmpty) break;
        if (_reasoningPreview.length < 120) _reasoningPreview.write(text);
        final delta = _chunkIndex == 0
            ? {'role': 'assistant', 'reasoning_content': text}
            : {'reasoning_content': text};
        _chunkIndex++;
        out.add(makeChunk(completionId, created, model, delta, null, null));
        break;

      case 'tool-call':
        final id = (event['toolCallId'] ?? '').toString().isNotEmpty
            ? event['toolCallId'].toString()
            : 'call_${DateTime.now().millisecondsSinceEpoch}_$_toolCallIndex';
        final name = (event['toolName'] ?? '').toString();
        final rawInput = event['input'];
        final args = rawInput is String ? rawInput : jsonEncode(rawInput ?? {});
        // 同一个工具带同一参数连调 3 次:也是循环的典型症状。
        final sig = '$name::$args';
        _sameToolSigStreak = (sig == _lastToolSig) ? _sameToolSigStreak + 1 : 1;
        _lastToolSig = sig;
        _sameToolNameStreak =
            (name.isNotEmpty && name == _lastToolName) ? _sameToolNameStreak + 1 : 1;
        _lastToolName = name;
        if (_sameToolSigStreak >= 3) {
          throw LoopBreak('same-tool-sig name=$name x$_sameToolSigStreak');
        }
        // 同名连调放宽到 5 次:不同参数的连调可能是合法的分页/重试。
        if (_sameToolNameStreak >= 5) {
          throw LoopBreak('same-tool-name name=$name x$_sameToolNameStreak');
        }
        final tcEntry = {
          'index': _toolCallIndex,
          'id': id,
          'type': 'function',
          'function': {'name': name, 'arguments': args},
        };
        final delta = _chunkIndex == 0
            ? {'role': 'assistant', 'content': null, 'tool_calls': [tcEntry]}
            : {'tool_calls': [tcEntry]};
        _chunkIndex++;
        _toolCallIndex++;
        out.add(makeChunk(completionId, created, model, delta, null, null));
        break;

      case 'finish-step':
        _sawFinish = true;
        if (event['finishReason'] != null) {
          _rawFinishReason = event['finishReason'].toString();
          _finishReason = mapFinishReason(event['finishReason']);
        }
        final u = event['usage'];
        if (u is Map) {
          _usage = Map<String, dynamic>.from(u);
          inputTokens = (u['inputTokens'] as num?)?.toInt() ?? 0;
          outputTokens = (u['outputTokens'] as num?)?.toInt() ?? 0;
          cachedInputTokens = (u['cachedInputTokens'] as num?)?.toInt() ?? 0;
        }
        break;

      case 'finish':
        _sawFinish = true;
        if (event['finishReason'] != null) {
          _rawFinishReason ??= event['finishReason'].toString();
        }
        // 部分上游只发 finish(无 finish-step),这里也要归一化记录,
        // 否则 finishedWithStop 永远为 false,收尾转折逻辑无法触发。
        _finishReason ??= mapFinishReason(event['finishReason'] ?? 'stop');
        final fr = toOpenAiFinishReason(_finishReason!);
        final usage = event['totalUsage'] is Map
            ? Map<String, dynamic>.from(event['totalUsage'] as Map)
            : _usage;
        if (usage != null) {
          normalizeUsage(usage);
          inputTokens = (usage['inputTokens'] as num?)?.toInt() ?? 0;
          outputTokens = (usage['outputTokens'] as num?)?.toInt() ?? 0;
          cachedInputTokens = (usage['cachedInputTokens'] as num?)?.toInt() ?? 0;
        }
        final openaiUsage = usage == null
            ? null
            : {
                'prompt_tokens': (usage['inputTokens'] as num?)?.toInt() ?? 0,
                'completion_tokens': (usage['outputTokens'] as num?)?.toInt() ?? 0,
                'total_tokens':
                    ((usage['inputTokens'] as num?)?.toInt() ?? 0) +
                        ((usage['outputTokens'] as num?)?.toInt() ?? 0),
                'prompt_tokens_details': {
                  'cached_tokens': (usage['cachedInputTokens'] as num?)?.toInt() ?? 0,
                },
              };
        if (openaiFinishReasons.contains(fr)) {
          out.add(makeChunk(completionId, created, model, {}, fr, openaiUsage));
        } else {
          // 只剩「上游连接失败族」:保留原值,流尾按可重试错误上报
          _unsupportedFinishReason = fr;
        }
        break;

      case 'error':
        upstreamError = _eventErrorToMap(mapCcEventError(event));
        break;

      case 'reasoning-end':
      case 'provider-metadata':
      case 'tool-input-start':
      case 'tool-input-delta':
      case 'tool-input-end':
      case 'tool-error':
      case 'text-end':
        break;

      default:
        break;
    }
    return out.isEmpty ? null : out;
  }

  /// 流未正常走完时的可读原因;正常为 null。
  String? incompleteDetail() {
    final standard = incompleteUpstreamDetail(_sawFinish, _finishReason);
    if (standard != null) return standard;
    final f = _unsupportedFinishReason;
    if (f == null) return null;
    return f == 'upstream_error'
        ? 'provider reported an upstream connection failure'
        : 'provider reported an unsupported finish reason ($f)';
  }

  String get doneEvent => 'data: [DONE]\n\n';

  static Map<String, dynamic> _eventErrorToMap(
    ({int status, String? code, int? reportedStatus, Map<String, dynamic> body}) e,
  ) {
    return {
      'status': e.status,
      'code': e.code,
      // 上游原始状态码(如流内 <504> / statusCode),映射后可能被折成 502,
      // 保留原值供代理判定「该错误是否值得自动续跑重试」。
      if (e.reportedStatus != null) 'reportedStatus': e.reportedStatus,
      'body': e.body,
    };
  }
}

/// CC NDJSON → Anthropic SSE。与 proxy.mjs 的 createAnthropicSseTranslator 对齐。
/// 用法:先写 [startEvents](message_start),再逐行 parseLine,最后 finalize。
class AnthropicSseTranslator {
  AnthropicSseTranslator(this.model, this.messageId);

  final String model;
  final String messageId;

  String lastCcEvent = '';
  Map<String, dynamic>? upstreamError;

  int inputTokens = 0;
  int outputTokens = 0;
  int cachedInputTokens = 0;
  int cacheWriteTokens = 0;

  int _nextBlockIndex = 0;
  int _currentBlockIndex = -1;
  String? _currentBlockType;
  bool _blockStarted = false;
  int _noCacheTokens = -1;
  String? _stopReason;
  String? _finishNorm;
  bool _sawFinish = false;
  bool _hasError = false;
  String _currentThinkingText = '';

  final List<String> startEvents = [];

  factory AnthropicSseTranslator.create(String model, String messageId) {
    final t = AnthropicSseTranslator(model, messageId);
    t.startEvents.add(
      'event: message_start\ndata: ${jsonEncode({
        'type': 'message_start',
        'message': {
          'id': messageId,
          'type': 'message',
          'role': 'assistant',
          'content': <dynamic>[],
          'model': model,
          'usage': {'input_tokens': 0, 'output_tokens': 0},
        },
      })}\n\n',
    );
    return t;
  }

  String _closeBlock() {
    if (!_blockStarted) return '';
    final idx = _currentBlockIndex;
    final type = _currentBlockType;
    var out = '';
    if (type == 'thinking') {
      out += 'event: content_block_delta\ndata: ${jsonEncode({
        'type': 'content_block_delta',
        'index': idx,
        'delta': {
          'type': 'signature_delta',
          'signature': fakeThinkingSignature(_currentThinkingText),
        },
      })}\n\n';
      _currentThinkingText = '';
    }
    _blockStarted = false;
    _currentBlockType = null;
    out += 'event: content_block_stop\ndata: ${jsonEncode({
        'type': 'content_block_stop',
        'index': idx,
      })}\n\n';
    return out;
  }

  String _startBlock(String type, Map<String, dynamic> contentBlock) {
    if (!_blockStarted || _currentBlockType != type) {
      final close = _closeBlock();
      _currentBlockIndex = _nextBlockIndex++;
      _currentBlockType = type;
      _blockStarted = true;
      return '$close'
          'event: content_block_start\ndata: ${jsonEncode({
            'type': 'content_block_start',
            'index': _currentBlockIndex,
            'content_block': contentBlock,
          })}\n\n';
    }
    return '';
  }

  String _startTextBlock() =>
      _startBlock('text', {'type': 'text', 'text': ''});

  String _startThinkingBlock() =>
      _startBlock('thinking', {'type': 'thinking', 'thinking': ''});

  List<String> parseLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed == '[DONE]') return <String>[];
    Map<String, dynamic> event;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return <String>[];
      event = decoded;
    } catch (_) {
      return <String>[];
    }
    final type = event['type'];
    if (type is! String) return <String>[];
    lastCcEvent = type;

    final out = <String>[];
    switch (type) {
      case 'start':
      case 'start-step':
      case 'text-start':
      case 'reasoning-start':
        break;

      case 'reasoning-delta':
        final text = (event['text'] ?? '').toString();
        if (text.isEmpty) break;
        out.add(_startThinkingBlock());
        _currentThinkingText += text;
        out.add(
          'event: content_block_delta\ndata: ${jsonEncode({
            'type': 'content_block_delta',
            'index': _currentBlockIndex,
            'delta': {'type': 'thinking_delta', 'thinking': text},
          })}\n\n',
        );
        break;

      case 'text-delta':
        final text = (event['text'] ?? '').toString();
        out.add(_startTextBlock());
        out.add(
          'event: content_block_delta\ndata: ${jsonEncode({
            'type': 'content_block_delta',
            'index': _currentBlockIndex,
            'delta': {'type': 'text_delta', 'text': text},
          })}\n\n',
        );
        outputTokens += 1;
        break;

      case 'tool-call':
        out.add(_closeBlock());
        final id = (event['toolCallId'] ?? '').toString().isNotEmpty
            ? event['toolCallId'].toString()
            : 'toolu_${newUuid().substring(0, 12)}';
        final name = (event['toolName'] ?? '').toString();
        final rawInput = event['input'];
        final input = rawInput is String ? rawInput : jsonEncode(rawInput ?? {});
        final tcIndex = _nextBlockIndex++;
        out.add(
          'event: content_block_start\ndata: ${jsonEncode({
            'type': 'content_block_start',
            'index': tcIndex,
            'content_block': {
              'type': 'tool_use',
              'id': id,
              'name': name,
              'input': <String, dynamic>{},
            },
          })}\n\n',
        );
        out.add(
          'event: content_block_delta\ndata: ${jsonEncode({
            'type': 'content_block_delta',
            'index': tcIndex,
            'delta': {'type': 'input_json_delta', 'partial_json': input},
          })}\n\n',
        );
        out.add(
          'event: content_block_stop\ndata: ${jsonEncode({
            'type': 'content_block_stop',
            'index': tcIndex,
          })}\n\n',
        );
        outputTokens += 20;
        break;

      case 'finish-step':
      case 'finish':
        _sawFinish = true; // 两者都算完成信号
        if (event['finishReason'] != null) {
          _finishNorm = mapFinishReason(event['finishReason']);
          _stopReason = mapAnthropicStopReason(_finishNorm!);
        }
        final u = event['totalUsage'] ?? event['usage'];
        if (u is Map) {
          normalizeUsage(Map<String, dynamic>.from(u));
          inputTokens = (u['inputTokens'] as num?)?.toInt() ?? inputTokens;
          outputTokens = (u['outputTokens'] as num?)?.toInt() ?? outputTokens;
          cachedInputTokens =
              (u['cachedInputTokens'] as num?)?.toInt() ?? cachedInputTokens;
          final details = u['inputTokenDetails'];
          if (details is Map) {
            cacheWriteTokens =
                (details['cacheWriteTokens'] as num?)?.toInt() ?? cacheWriteTokens;
            final nc = details['noCacheTokens'];
            if (nc is num) _noCacheTokens = nc.toInt();
          }
        }
        break;

      case 'error':
        _hasError = true;
        final mapped = mapCcEventError(event);
        upstreamError = {
          'status': mapped.status,
          'code': mapped.code,
          'body': mapped.body,
        };
        out.add(
          'event: error\ndata: ${jsonEncode({
            'type': 'error',
            'error': mapped.body['error'],
          })}\n\n',
        );
        break;

      case 'reasoning-end':
      case 'provider-metadata':
      case 'tool-input-start':
      case 'tool-input-delta':
      case 'tool-input-end':
      case 'tool-error':
      case 'text-end':
        break;

      default:
        break;
    }
    return out;
  }

  /// 是否真的产出过内容(outputTokens 在 text-delta / tool-call 时递增)。
  bool get hasAnyOutput => outputTokens > 0;

  /// 流未正常走完的可读原因;正常为 null。
  String? get incompleteDetail =>
      incompleteUpstreamDetail(_sawFinish, _finishNorm);

  /// 收尾事件(调用方在写完所有 parseLine 输出后调用)。
  List<String> finalizeEvents() {
    final out = <String>[];
    if (_hasError) return out; // error 事件已在流内下发,按规范即终结
    out.add(_closeBlock());

    final incomplete = incompleteUpstreamDetail(_sawFinish, _finishNorm);
    if (incomplete != null) {
      out.add(
        'event: error\ndata: ${jsonEncode({
          'type': 'error',
          'error': incompleteUpstreamError(incomplete).body['error'],
        })}\n\n',
      );
      return out;
    }
    if (outputTokens == 0) {
      out.add(
        'event: error\ndata: ${jsonEncode({
          'type': 'error',
          'error': {
            'type': 'rate_limit_error',
            'message': 'Empty response from upstream (zero output tokens)',
          },
          'retry_after': 10,
        })}\n\n',
      );
      return out;
    }
    out.add(
      'event: message_delta\ndata: ${jsonEncode({
        'type': 'message_delta',
        'delta': {'stop_reason': _stopReason ?? 'end_turn'},
        'usage': {
          'output_tokens': outputTokens,
          'cache_read_input_tokens': cachedInputTokens,
          'cache_creation_input_tokens': cacheWriteTokens,
          'input_tokens': _noCacheTokens >= 0
              ? _noCacheTokens
              : (inputTokens - cachedInputTokens - cacheWriteTokens < 0
                  ? 0
                  : inputTokens - cachedInputTokens - cacheWriteTokens),
        },
      })}\n\n',
    );
    out.add(
      'event: message_stop\ndata: ${jsonEncode({'type': 'message_stop'})}\n\n',
    );
    return out;
  }
}

/// CC NDJSON → Responses 具名 SSE 事件(每个事件都带递增的 sequence_number)。
class ResponsesSseTranslator {
  ResponsesSseTranslator(this.model, this.responseId, this.created);

  final String model;
  final String responseId;
  final int created;

  String lastCcEvent = '';
  Map<String, dynamic>? upstreamError;

  int inputTokens = 0;
  int outputTokens = 0;
  int cachedInputTokens = 0;

  int _seq = 0;
  bool _createdSent = false;
  _CurrentItem? _current;
  int _outputIndex = 0;
  final List<Map<String, dynamic>> _doneItems = [];
  Map<String, dynamic>? _usage;
  String? _finishReason;
  bool _sawFinish = false;
  String _textAcc = '';

  String _sse(String type, Map<String, dynamic> data) {
    final payload = <String, dynamic>{'type': type, 'sequence_number': _seq++};
    payload.addAll(data);
    return 'event: $type\ndata: ${jsonEncode(payload)}\n\n';
  }

  bool get started => _createdSent;

  /// 是否真的产出过 output item(#54 之后 created/in_progress 恒发,零输出
  /// 防护不能再拿 started 当判据)。
  bool get hasOutput => _outputIndex > 0 || _doneItems.isNotEmpty;

  Map<String, dynamic> _baseResponse(String status, List<Map<String, dynamic>> output) {
    return {
      'id': responseId,
      'object': 'response',
      'created_at': created,
      'status': status,
      'output': output,
      'output_text': '',
      'model': model,
      'error': null,
      'incomplete_details': null,
      'parallel_tool_calls': true,
      'previous_response_id': null,
      'store': false,
      'tools': <dynamic>[],
      'metadata': {},
    };
  }

  /// 提前发 created/in_progress(不带内容):上游 200 后立刻推,首字静默期
  /// 15~40s 期间客户端持续有字节,不会被中间层/客户端首字节超时掐掉。
  List<String> start() {
    if (_createdSent) return <String>[];
    _createdSent = true;
    return [
      _sse('response.created', {'response': _baseResponse('in_progress', const [])}),
      _sse('response.in_progress', {'response': _baseResponse('in_progress', const [])}),
    ];
  }

  List<String> _closeItem() {
    if (_current == null) return <String>[];
    final out = <String>[];
    final item = _current!.item;
    final idx = _current!.index;
    if (_current!.kind == 'message') {
      out.add(_sse('response.output_text.done', {
        'item_id': item['id'],
        'output_index': idx,
        'content_index': 0,
        'text': _current!.textBuf,
        'logprobs': <dynamic>[],
      }));
      out.add(_sse('response.content_part.done', {
        'item_id': item['id'],
        'output_index': idx,
        'content_index': 0,
        'part': {
          'type': 'output_text',
          'text': _current!.textBuf,
          'annotations': <dynamic>[],
        },
      }));
      item['content'] = [
        {
          'type': 'output_text',
          'text': _current!.textBuf,
          'annotations': <dynamic>[],
        },
      ];
      item['status'] = 'completed';
    } else if (_current!.kind == 'function_call') {
      out.add(_sse('response.function_call_arguments.done', {
        'item_id': item['id'],
        'output_index': idx,
        'arguments': item['arguments'],
      }));
      item['status'] = 'completed';
    } else if (_current!.kind == 'reasoning') {
      out.add(_sse('response.reasoning_summary_text.done', {
        'item_id': item['id'],
        'output_index': idx,
        'summary_index': 0,
        'text': _current!.textBuf,
      }));
      out.add(_sse('response.reasoning_summary_part.done', {
        'item_id': item['id'],
        'output_index': idx,
        'summary_index': 0,
        'part': {'type': 'summary_text', 'text': _current!.textBuf},
      }));
      item['summary'] = [
        {'type': 'summary_text', 'text': _current!.textBuf},
      ];
      item['status'] = 'completed';
    }
    out.add(_sse('response.output_item.done', {'output_index': idx, 'item': item}));
    _doneItems.add(item);
    _current = null;
    return out;
  }

  List<String> _openItem(String kind, Map<String, dynamic> item) {
    final out = _closeItem();
    _current = _CurrentItem(kind, _outputIndex++, item, '');
    out.add(_sse('response.output_item.added', {
      'output_index': _current!.index,
      'item': item,
    }));
    if (kind == 'message') {
      out.add(_sse('response.content_part.added', {
        'item_id': item['id'],
        'output_index': _current!.index,
        'content_index': 0,
        'part': {
          'type': 'output_text',
          'text': '',
          'annotations': <dynamic>[],
        },
      }));
    } else if (kind == 'reasoning') {
      out.add(_sse('response.reasoning_summary_part.added', {
        'item_id': item['id'],
        'output_index': _current!.index,
        'summary_index': 0,
        'part': {'type': 'summary_text', 'text': ''},
      }));
    }
    return out;
  }

  List<String> parseLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed == '[DONE]' || trimmed.startsWith(':')) {
      return <String>[];
    }
    Map<String, dynamic> event;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return <String>[];
      event = decoded;
    } catch (_) {
      return <String>[];
    }
    final type = event['type'];
    if (type is! String) return <String>[];
    lastCcEvent = type;

    final out = <String>[];
    switch (type) {
      case 'text-start':
      case 'reasoning-start':
      case 'start':
      case 'start-step':
        break;

      case 'text-delta':
        final text = (event['text'] ?? event['delta'] ?? '').toString();
        if (text.isEmpty) break;
        if (!_createdSent) out.addAll(start());
        if (_current == null || _current!.kind != 'message') {
          out.addAll(_openItem('message', {
            'type': 'message',
            'id': newResponsesId('msg_'),
            'status': 'in_progress',
            'role': 'assistant',
            'content': <dynamic>[],
          }));
        }
        _current!.textBuf += text;
        _textAcc += text;
        out.add(_sse('response.output_text.delta', {
          'item_id': _current!.item['id'],
          'output_index': _current!.index,
          'content_index': 0,
          'delta': text,
          'logprobs': <dynamic>[],
        }));
        break;

      case 'reasoning-delta':
        final text = (event['text'] ?? '').toString();
        if (text.isEmpty) break;
        if (!_createdSent) out.addAll(start());
        if (_current == null || _current!.kind != 'reasoning') {
          out.addAll(_openItem('reasoning', {
            'type': 'reasoning',
            'id': newResponsesId('rs_'),
            'summary': <dynamic>[],
            'status': 'in_progress',
          }));
        }
        _current!.textBuf += text;
        out.add(_sse('response.reasoning_summary_text.delta', {
          'item_id': _current!.item['id'],
          'output_index': _current!.index,
          'summary_index': 0,
          'delta': text,
        }));
        break;

      case 'tool-call':
        if (!_createdSent) out.addAll(start());
        final callId = (event['toolCallId'] ?? '').toString().isNotEmpty
            ? event['toolCallId'].toString()
            : newResponsesId('call_');
        final rawInput = event['input'];
        final args = rawInput is String ? rawInput : jsonEncode(rawInput ?? {});
        out.addAll(_openItem('function_call', {
          'type': 'function_call',
          'id': newResponsesId('fc_'),
          'call_id': callId,
          'name': (event['toolName'] ?? '').toString(),
          'arguments': '',
          'status': 'in_progress',
        }));
        _current!.item['arguments'] = args;
        out.add(_sse('response.function_call_arguments.delta', {
          'item_id': _current!.item['id'],
          'output_index': _current!.index,
          'delta': args,
        }));
        break;

      case 'finish':
        _sawFinish = true;
        _finishReason = event['finishReason'] != null
            ? mapFinishReason(event['finishReason'])
            : null;
        final u = event['totalUsage'] ?? event['usage'];
        if (u is Map) {
          normalizeUsage(Map<String, dynamic>.from(u));
          _usage = Map<String, dynamic>.from(u);
          inputTokens = (u['inputTokens'] as num?)?.toInt() ?? 0;
          outputTokens = (u['outputTokens'] as num?)?.toInt() ?? 0;
          cachedInputTokens = (u['cachedInputTokens'] as num?)?.toInt() ?? 0;
        }
        break;

      case 'error':
        final mapped = mapCcEventError(event);
        upstreamError = {
          'status': mapped.status,
          'code': mapped.code,
          'body': mapped.body,
        };
        break;

      default:
        break;
    }
    return out;
  }

  List<String> finish() {
    if (!_createdSent) return <String>[];
    final out = _closeItem();
    final incomplete = incompleteUpstreamDetail(_sawFinish, _finishReason);
    if (incomplete != null) {
      final resp = _baseResponse('failed', const []);
      resp['error'] = {
        'code': 'upstream_error',
        'message': incompleteUpstreamError(incomplete).body['error']['message'],
      };
      out.add(_sse('response.failed', {'response': resp}));
      return out;
    }
    final truncated = _finishReason == 'length';
    final paused = _finishReason == 'pause_turn';
    final resp = _baseResponse(
      truncated || paused ? 'incomplete' : 'completed',
      List<Map<String, dynamic>>.from(_doneItems),
    );
    resp['output_text'] = _textAcc;
    resp['incomplete_details'] = truncated
        ? {'reason': 'max_output_tokens'}
        : paused
            ? {'reason': 'pause_turn'}
            : null;
    resp['usage'] = buildResponsesUsage(_usage, outputTokens);
    out.add(_sse(
        truncated || paused ? 'response.incomplete' : 'response.completed',
        {'response': resp}));
    return out;
  }

  List<String> fail(String message) {
    if (!_createdSent) return <String>[];
    final resp = _baseResponse('failed', const []);
    resp['error'] = {
      'code': 'upstream_error',
      'message': message.isEmpty ? 'Upstream error' : message,
    };
    return [
      _sse('response.failed', {'response': resp}),
    ];
  }

  String errorEvent(String message) =>
      _sse('error', {'code': null, 'message': message, 'param': null});
}

class _CurrentItem {
  _CurrentItem(this.kind, this.index, this.item, this.textBuf);

  final String kind;
  final int index;
  final Map<String, dynamic> item;
  String textBuf;
}