import 'dart:convert';

/// CC 上游状态码 → 下游错误映射(未列出的按 502 upstream_error)。
/// 与 proxy.mjs 的 CC_STATUS_MAP 一致。
const Map<int, Map<String, Object>> ccStatusMap = {
  400: {'status': 400, 'type': 'invalid_request_error'},
  401: {'status': 401, 'type': 'authentication_error'},
  402: {'status': 429, 'type': 'rate_limit_error'}, // payment required → rate limit
  403: {'status': 401, 'type': 'authentication_error'},
  404: {'status': 404, 'type': 'not_found_error'},
  422: {'status': 400, 'type': 'invalid_request_error'},
  429: {'status': 429, 'type': 'rate_limit_error'},
  500: {'status': 502, 'type': 'upstream_error'},
  502: {'status': 502, 'type': 'upstream_error'},
  503: {'status': 503, 'type': 'temporarily_unavailable'},
  // 网关超时:保留 504(可重试语义),不再回退成 502,便于 IDE/客户端识别重试。
  504: {'status': 504, 'type': 'upstream_error'},
};

/// 归一化后的 finishReason 语义(对齐 CLI 的 normalizeStopReason2 /
/// isNetworkFailureFinish):
///   tool_use | tool-calls | tool_calls → tool_calls
///   length | max_tokens | max_output_tokens | model_context_window_exceeded → length
///   error | network/connection/upstream-error → upstream_error
///   pause_turn 原样保留;未知值原样返回。
String mapFinishReason(dynamic reason) {
  final r = (reason ?? '').toString().trim().toLowerCase();
  if (r.isEmpty) return 'stop';
  if (r == 'tool-calls' || r == 'tool_calls' || r == 'tool_use') {
    return 'tool_calls';
  }
  if (r == 'length' ||
      r == 'max_tokens' ||
      r == 'max_output_tokens' ||
      r == 'model_context_window_exceeded') {
    return 'length';
  }
  if (r == 'error' || RegExp(r'^(?:network|connection|upstream)[-_\s]?error$').hasMatch(r)) {
    return 'upstream_error';
  }
  return r;
}

const Set<String> openaiFinishReasons = {
  'stop', 'length', 'tool_calls', 'content_filter', 'function_call',
};

/// 内部规范化取值 → 可透出的 OpenAI finish_reason(必须全函数:
/// 任何非标准值原样透出都会让严格客户端把整条流判成反序列化失败)。
/// · upstream_error 保留原值(流尾按可重试 502 上报);
/// · pause_turn 折成 length(如实表达「输出不完整」);
/// · 其余不认识的值折成 stop。
String toOpenAiFinishReason(String finishReason) {
  if (finishReason == 'pause_turn') return 'length';
  if (finishReason == 'upstream_error') return finishReason;
  if (openaiFinishReasons.contains(finishReason)) return finishReason;
  return 'stop';
}

/// finishReason → Anthropic stop_reason。
String mapAnthropicStopReason(String finishReason) {
  switch (finishReason) {
    case 'tool_calls':
      return 'tool_use';
    case 'length':
      return 'max_tokens';
    case 'stop':
      return 'end_turn';
    case 'pause_turn': // Anthropic 原生枚举,必须原样透出
    case 'refusal':
      return finishReason;
    default:
      return 'end_turn';
  }
}

/// normalizeUsage:outputTokens=0 → 清零 input/cached(防异常计费)。
void normalizeUsage(Map<String, dynamic> u) {
  final ot = u['outputTokens'];
  final n = ot is num ? ot.toInt() : int.tryParse('${ot ?? ''}');
  if (n == null || n == 0) {
    u['inputTokens'] = 0;
    u['cachedInputTokens'] = 0;
  }
}

/// CC 的 inputTokens 是「总数」(含缓存命中),Anthropic 的 input_tokens 只计
/// 非缓存部分 —— 直接把总数当 input_tokens 会让下游把两者相加得到约两倍。
/// CC 实际已算好 inputTokenDetails.noCacheTokens;缺失时回退减法。
int anthropicInputTokens(Map<String, dynamic> usage, [int? noCacheOverride]) {
  if (noCacheOverride != null && noCacheOverride >= 0) return noCacheOverride;
  final details = usage['inputTokenDetails'];
  if (details is Map) {
    final noCache = details['noCacheTokens'];
    if (noCache is num && noCache >= 0) return noCache.toInt();
  }
  final cacheRead = (usage['cachedInputTokens'] as num?)?.toInt() ??
      (details is Map ? (details['cacheReadTokens'] as num?)?.toInt() : null) ??
      0;
  final cacheWrite = details is Map
      ? ((details['cacheWriteTokens'] as num?)?.toInt() ?? 0)
      : 0;
  final total = (usage['inputTokens'] as num?)?.toInt() ?? 0;
  final v = total - cacheRead - cacheWrite;
  return v < 0 ? 0 : v;
}

/// CC 400/上游 HTTP 错误 → 下游错误(透传上游 error.code)。
({int status, String? code, Map<String, dynamic> body, int? retryAfter})
mapCcError(int ccStatus, String? ccBody) {
  final mapped = ccStatusMap[ccStatus] ?? const {'status': 502, 'type': 'upstream_error'};
  var message = 'CC API error ($ccStatus)';
  String? code;

  if (ccBody != null && ccBody.isNotEmpty) {
    try {
      final parsed = jsonDecode(ccBody);
      if (parsed is Map) {
        final err = parsed['error'];
        message = (err is Map ? (err['message'] ?? parsed['message']) : parsed['message'])
                ?.toString() ??
            message;
        code = (err is Map ? err['code'] : parsed['code'])?.toString();
      }
    } catch (_) {
      message = ccBody.length > 200 ? ccBody.substring(0, 200) : ccBody;
    }
  }

  if (ccStatus == 429) {
    return (
      status: 429,
      code: code,
      body: {
        'error': {
          'message': message,
          'type': 'rate_limit_error',
          'code': ?code,
        },
        'retry_after': 30,
      },
      retryAfter: 30,
    );
  }

  return (
    status: (mapped['status'] as num).toInt(),
    code: code,
    body: {
      'error': {
        'message': message,
        'type': mapped['type'],
        'code': ?code,
      },
    },
    retryAfter: null,
  );
}

/// 从错误体(下游映射后的 body / 上游原始 JSON)提取错误消息。
String? errorMessageOf(Object? body) {
  if (body is! Map) return null;
  final err = body['error'];
  return ((err is Map ? err['message'] : null) ?? body['message'])?.toString();
}

/// 从原始响应体字节提取错误消息(JSON 解析失败返回 null)。
String? errorMessageFromBytes(List<int>? bytes) {
  if (bytes == null || bytes.isEmpty) return null;
  try {
    return errorMessageOf(jsonDecode(utf8.decode(bytes, allowMalformed: true)));
  } catch (_) {
    return null;
  }
}

/// 429 消息是否为 CommandCode 的「limits」用量限制(free 模型配额用尽)。
/// 口径:消息(不区分大小写)含 limit / limits 字样。
bool isLimitsMessage(String? message) {
  return (message ?? '').toLowerCase().contains('limit');
}

/// CommandCode 的限流窗口只有三种,与 `GET /v1/billing/credits` 的
/// `windowLimits` 完全对应:**fiveHour(5 小时 / 上限 $3)、weekly(周 / $6)、
/// daily(免费模型日配额)**。**没有月度窗口**——每月额度过期是用
/// `monthlyCredits` 余额扣到零后回 400 insufficient credits,不是 429。
///
/// 所以冷却上限就是 [weekly] 的 7 天;任何「30 天 / 月配额」推断都是错的。
enum CcRateLimitWindow { fiveHour, daily, weekly }

/// 各窗口的默认冷却(拿不到 reset 时间时用)。整体冷却另有 7 天硬上限
/// (见 [ccRateLimitMaxCooldown]),所以任何窗口都不会把 Key 关到「月」级。
Duration ccRateLimitWindowDefault(CcRateLimitWindow w) => switch (w) {
  CcRateLimitWindow.fiveHour => const Duration(hours: 5),
  CcRateLimitWindow.daily => const Duration(hours: 24),
  CcRateLimitWindow.weekly => const Duration(days: 7),
};

/// 429 冷却的绝对上限:CC 最长窗口就是 weekly 的 7 天。
const Duration ccRateLimitMaxCooldown = Duration(days: 7);

String ccRateLimitWindowLabel(CcRateLimitWindow w) => switch (w) {
  CcRateLimitWindow.fiveHour => '5-hour',
  CcRateLimitWindow.daily => 'daily',
  CcRateLimitWindow.weekly => 'weekly',
};

/// 解析 429 的窗口与冷却。
///
/// 优先读上游的结构化字段(与官方 CLI 的 parseWindowLimitError 同口径):
///   `{"error":{"code":"RATE_LIMITED","message":"...",
///     "rateLimit":{"window":"fiveHour|weekly|daily","reset":<unix 秒>}}}`
/// 结构化字段缺失时才退回消息文案,且**只认 weekly / daily**,其余一律按
/// 5 小时窗口——绝不按 “month” 之类的字面推断 30 天(历史 bug:消息里出现
/// ``monthly credits`` 这种文案会被误判成 30 天冷却,把好 Key 关了一整月)。
///
/// [retryAfter] 比窗口默认值更长时以它为准(说明这波限流比默认窗口更久),
/// 但任何情况下都不超过 7 天硬上限。
({
  CcRateLimitWindow window,
  Duration cooldown,
  DateTime? resetAt,
})
ccRateLimitOf({
  String? message,
  Map<String, dynamic>? body,
  Duration? retryAfter,
  DateTime? now,
}) {
  final at = now ?? DateTime.now();
  final msg = (message ?? '').toLowerCase();

  final rateLimit = _rateLimitMapOf(body);
  final window =
      _windowOfLabel(rateLimit?['window']) ??
      (msg.contains('weekly')
          ? CcRateLimitWindow.weekly
          : msg.contains('daily')
              ? CcRateLimitWindow.daily
              : CcRateLimitWindow.fiveHour);

  final cap = ccRateLimitWindowDefault(window);
  Duration cooldown = cap;

  final resetAt = _resetAtOf(rateLimit?['reset'], msg);
  if (resetAt != null) {
    final untilReset = resetAt.difference(at);
    if (untilReset > Duration.zero) cooldown = untilReset;
  }
  // 上游 Retry-After 更长时以它为准(说明这波限流比默认窗口还久),
  // 但绝不超过 7 天硬上限。
  if (retryAfter != null && retryAfter > cooldown) cooldown = retryAfter;
  if (cooldown < const Duration(minutes: 1)) {
    cooldown = const Duration(minutes: 1);
  }
  if (cooldown > ccRateLimitMaxCooldown) cooldown = ccRateLimitMaxCooldown;

  return (window: window, cooldown: cooldown, resetAt: resetAt);
}

/// 兼容旧调用点的简化入口(只关心冷却时长)。
Duration ccRateLimitCooldown({
  String? message,
  Duration? retryAfter,
  Map<String, dynamic>? body,
}) {
  return ccRateLimitOf(
    message: message,
    body: body,
    retryAfter: retryAfter,
  ).cooldown;
}

Map<String, dynamic>? _rateLimitMapOf(Map<String, dynamic>? body) {
  if (body == null) return null;
  final err = body['error'];
  final fromErr = err is Map ? err['rateLimit'] : null;
  final direct = body['rateLimit'];
  final m = fromErr ?? direct;
  return m is Map ? Map<String, dynamic>.from(m) : null;
}

CcRateLimitWindow? _windowOfLabel(Object? label) {
  switch ((label ?? '').toString().toLowerCase()) {
    case 'fivehour':
    case 'five_hour':
    case '5-hour':
    case '5h':
      return CcRateLimitWindow.fiveHour;
    case 'daily':
      return CcRateLimitWindow.daily;
    case 'weekly':
    case 'week':
      return CcRateLimitWindow.weekly;
  }
  return null;
}

/// reset:上游给 unix 秒(`rateLimit.reset`),或消息里的
/// ``resets at 2026-12-30T11:16:02.000Z``。
DateTime? _resetAtOf(Object? rawReset, String msg) {
  if (rawReset is num) {
    final v = rawReset.toDouble();
    if (v > 0) {
      // 10 位是秒,13 位是毫秒
      final ms = v > 1e12 ? v.round() : (v * 1000).round();
      return DateTime.fromMillisecondsSinceEpoch(ms);
    }
  }
  final m = RegExp(
    r'resets? at (\d{4}-\d{2}-\d{2}T[\d:.]+Z)',
    caseSensitive: false,
  ).firstMatch(msg);
  final iso = m?.group(1);
  return iso == null ? null : DateTime.tryParse(iso)?.toLocal();
}

/// 上游用 400 表达的三类「Key 级」错误(官方 CLI 的 classifySubmitError
/// 同样把它们从普通校验错误里摘出来,归为 terminal):
///
///   · `Insufficient credits` —— 该 Key 账户额度不足以跑这个模型;
///   · `Premium credits exhausted` —— 高级额度用尽;
///   · `Model not in plan: X` —— 该 Key 的套餐不含这个模型。
///
/// 共同点:同一 Key 重试必然复现,只有换 Key 才可能成功;所以既不能像
/// 普通 4xx 那样原样当「请求错」重试到耗尽,也不能把 Key 当无过错放过。
enum CcKeyLevelError { insufficientCredits, premiumCreditsExhausted, modelNotInPlan }

CcKeyLevelError? ccKeyLevelErrorOf(String? message) {
  final msg = (message ?? '').toLowerCase();
  if (msg.contains('insufficient credits')) return CcKeyLevelError.insufficientCredits;
  if (msg.contains('premium credits exhausted')) {
    return CcKeyLevelError.premiumCreditsExhausted;
  }
  if (msg.contains('model not in plan')) return CcKeyLevelError.modelNotInPlan;
  return null;
}

/// 额度类 Key 级错误(不含 model-not-in-plan:那是套餐缺模型,不是没钱)。
bool isCreditsError(CcKeyLevelError? e) =>
    e == CcKeyLevelError.insufficientCredits ||
    e == CcKeyLevelError.premiumCreditsExhausted;

/// 上游「历史 assistant 消息缺 reasoning_content」校验错误。
///
/// thinking 模型要求:请求历史里每条 assistant 消息都带回 reasoning_content,
/// 否则整轮 400:
///   Missing required parameter: 'messages[N].reasoning_content'. ...
/// 客户端(IDE)回传历史时常把思考内容丢掉,命中后可用占位补齐再重发。
bool isMissingReasoningContentError(Map<String, dynamic>? body) {
  if (body == null) return false;
  final err = body['error'];
  final msg = (err is Map ? err['message'] : null)?.toString() ?? '';
  return msg.contains('reasoning_content') &&
      (msg.contains('Missing required parameter') ||
          msg.contains('needs the reasoning of every earlier assistant message'));
}

/// CC 流内 error 事件 → 下游错误。上游 error 事件可能自带 statusCode /
/// isRetryable,以及 `<NNN>` 前缀的 message —— 丢了 statusCode 会把 429/503
/// 这类「该退避重试」的信号抹平成 502。
({
  int status,
  String? code,
  int? reportedStatus,
  Map<String, dynamic> body,
})
mapCcEventError(Map<String, dynamic> event) {
  final err = event['error'];
  final message = (err is Map ? err['message'] : null) ?? event['message'] ?? 'Unknown CC error';
  final code = (err is Map ? err['code'] : null) ?? event['code'];
  final msg = message.toString();

  final statusMatch = RegExp(r'^<(\d{3})>').firstMatch(msg);
  int? reportedStatus = statusMatch != null ? int.parse(statusMatch.group(1)!) : null;
  if (reportedStatus == null && err is Map && err['statusCode'] is int) {
    reportedStatus = err['statusCode'] as int;
  }
  final ccStatus = reportedStatus ?? 502;
  final mapped = ccStatusMap[ccStatus] ?? const {'status': 502, 'type': 'upstream_error'};

  if ((mapped['status'] as num).toInt() == 429) {
    return (
      status: 429,
      code: code?.toString(),
      reportedStatus: reportedStatus,
      body: {
        'error': {
          'message': msg,
          'type': 'rate_limit_error',
          'code': ?code,
        },
        'retry_after': 30,
      },
    );
  }

  return (
    status: (mapped['status'] as num).toInt(),
    code: code?.toString(),
    reportedStatus: reportedStatus,
    body: {
      'error': {
        'message': msg,
        'type': mapped['type'],
        'code': ?code,
      },
    },
  );
}

/// 上游「没有正常走完」的两种情形:流里没有 finish 事件,或 provider 报
/// 连接失败族。返回 null 表示正常结束。
String? incompleteUpstreamDetail(bool sawFinish, String? finishReason) {
  if (!sawFinish) return 'no finish event';
  if (finishReason == 'upstream_error') {
    return 'provider reported an upstream connection failure';
  }
  return null;
}

({int status, Map<String, dynamic> body, int retryAfter}) incompleteUpstreamError(
  String detail,
) {
  return (
    status: 502,
    body: {
      'error': {
        'message':
            'Upstream stream ended without a completion finish ($detail) — response was truncated',
        'type': 'upstream_error',
      },
      'retry_after': 10,
    },
    retryAfter: 10,
  );
}