// Command Code Key 池:界面录入 `user_` 开头的 Key,按轮询 + 冷却调度。
//
// 冷却语义(参考 nim_server 的 Key 池,适配 CC 上游):
//   - 429 限流 → 按 CC 的窗口冷却(只有 5 小时 / daily / weekly 三种,
//     最长 7 天;窗口与时长由调用方用 ccRateLimitOf 从 rateLimit 结构化
//     字段解析后传入,**不存在 30 天 / 月配额冷却**);
//   - 400 insufficient credits / premium credits exhausted / Model not in plan
//     → 该 Key 的额度或套餐问题,冷却 30 分钟(补额度后可手动重置);
//   - 401/403 → 冷却 10 分钟(Key 可能失效);
//   - 其余错误只计数,不冷却。
//   界面提供「重置 429 记录」按钮(resetRateLimits)手动解除全部冷却。
//
// 重试决策(CC 上游特性)在上游客户端里做:池中只有 1 个 Key 时,
// 429 直接失败(换无可换,重试只会再吃一次限流);多 Key 时换 Key 重试。
import 'cc_upstream.dart';

/// 冷却作用域:CC 的「额度」和「窗口」并不是按模型统一生效的。
///   · [all]      整个 Key 停用(鉴权失败等);
///   · [paidOnly] 只挡付费模型:额度耗尽(insufficient credits)、
///                5 小时 / 周消费上限($3 / $6)都属于花钱的那一侧,
///                **免费模型照样能用这把 Key**;
///   · [freeOnly] 只挡免费模型:免费模型自己的日额度(daily 窗口)。
enum KeyBlockScope { all, paidOnly, freeOnly }

/// 由「请求的是不是免费模型」+「是不是 daily 窗口」推出冷却作用域。
///
/// 只有这两种情况挡免费模型:请求本身就是免费模型(免费日额度用光),
/// 或撞了 daily 窗口;其余(5 小时 / weekly 消费上限)只挡付费模型 ——
/// **付费冷却不影响免费模型**。调用点必须统一走这里,避免各处默认不同。
KeyBlockScope keyBlockScopeFor({
  required bool freeModel,
  bool dailyWindow = false,
}) => freeModel || dailyWindow
    ? KeyBlockScope.freeOnly
    : KeyBlockScope.paidOnly;

/// 单个 Key 的状态与统计。
class KeyInfo extends KeyInfoLike {
  KeyInfo(super.key, {this.source = 'ui'});

  final String source;

  int ok = 0;
  int rateLimited = 0; // 429
  int authError = 0; // 401/403
  int otherError = 0; // 5xx / 网络错误
  int creditsExhausted = 0; // 400 额度/套餐类(insufficient credits 等)

  DateTime? blockedUntil;

  /// 冷却原因(界面/日志展示):'429 weekly' / '额度不足' / '401/403' 等。
  String? blockedReason;

  /// 冷却作用域,见 [KeyBlockScope]。
  KeyBlockScope blockedScope = KeyBlockScope.all;

  /// 正在处理中的上游请求数(并发调度用:acquire 优先挑空闲的 Key,
  /// 请求结束由 KeyPool.release 递减)。
  int inFlight = 0;

  bool get _hasCooldown {
    final t = blockedUntil;
    return t != null && t.isAfter(DateTime.now());
  }

  /// 是否冷却中(按「付费模型」口径;界面与统计用它)。
  bool get isBlocked => isBlockedFor(freeModel: false);

  /// 该 Key 对指定类型模型是否处于冷却。
  bool isBlockedFor({required bool freeModel}) {
    if (!_hasCooldown) return false;
    return switch (blockedScope) {
      KeyBlockScope.all => true,
      KeyBlockScope.paidOnly => !freeModel,
      KeyBlockScope.freeOnly => freeModel,
    };
  }

  /// 是否存在任何冷却(不分作用域,界面展示倒计时用)。
  bool get isCoolingDown => _hasCooldown;

  int get cooldownSeconds {
    if (!_hasCooldown) return 0;
    return blockedUntil!.difference(DateTime.now()).inSeconds + 1;
  }

  /// 日志/界面展示用的脱敏:仅保留前缀与末 4 位。
  @override
  String get masked {
    if (key.length <= 12) return '***';
    return '${key.substring(0, 8)}...${key.substring(key.length - 4)}';
  }

  Map<String, dynamic> toJson() => {
    'key': key,
    'ok': ok,
    'rateLimited': rateLimited,
    'authError': authError,
    'otherError': otherError,
    'creditsExhausted': creditsExhausted,
    'blockedUntil': blockedUntil?.toIso8601String(),
    'blockedReason': blockedReason,
    'blockedScope': blockedScope.name,
  };
}

class KeyPool implements KeyPoolRef {
  KeyPool({
    this.rateLimitCooldown = const Duration(hours: 5),
    this.creditsCooldown = const Duration(minutes: 30),
  });

  final Duration rateLimitCooldown;

  /// 额度耗尽类 400 的冷却(补额度后可手动重置,故不宜过长)。
  final Duration creditsCooldown;

  /// 429 冷却硬上限:CC 只有 5 小时 / daily / weekly 三种窗口,最长 7 天。
  static const Duration maxRateLimitCooldown = Duration(days: 7);

  final List<KeyInfo> keys = [];

  int _cursor = 0;
  int _acquireCount = 0;

  /// 清空后用给定列表整体替换(UI 录入入口)。
  void replaceAll(Iterable<KeyInfo> newKeys) {
    keys
      ..clear()
      ..addAll(newKeys);
    _cursor = 0;
  }

  void add(KeyInfo k) {
    if (keys.any((e) => e.key == k.key)) return;
    keys.add(k);
  }

  bool remove(String key) {
    final before = keys.length;
    keys.removeWhere((e) => e.key == key);
    _cursor = 0;
    return keys.length != before;
  }

  void clear() {
    keys.clear();
    _cursor = 0;
  }

  int get length => keys.length;

  /// 池中是否只有 0/1 个 Key —— 单 Key 时 429 直接失败(见类注释)。
  @override
  bool get isSingleKey => keys.length <= 1;

  /// 轮换取一个 Key。优先级(与 nim_server 一致):
  ///  1. 对本次模型类型未冷却 且 在途数 < maxInFlightPerKey;
  ///  2. 未冷却但在途已满:取在途最少的(Key 少、并发高时仍放行);
  ///  3. 全部冷却:取最快恢复的,并列时在途少的优先(仍放行,由上游决定)。
  ///
  /// [forFreeModel] 为 true 时按免费模型口径判断冷却:额度耗尽 / 付费窗口
  /// 限流(paidOnly)的 Key 对免费模型仍然可用。
  @override
  KeyInfo? acquire({int maxInFlightPerKey = 1, bool forFreeModel = false}) {
    if (keys.isEmpty) return null;
    final n = keys.length;
    KeyInfo? busiest;
    for (var i = 0; i < n; i++) {
      final idx = (_cursor + i) % n;
      final k = keys[idx];
      if (k.isBlockedFor(freeModel: forFreeModel)) continue;
      if (k.inFlight < maxInFlightPerKey) {
        _cursor = (idx + 1) % n;
        k.inFlight++;
        _acquireCount++;
        return k;
      }
      if (busiest == null || k.inFlight < busiest.inFlight) {
        busiest = k;
      }
    }
    if (busiest != null) {
      _cursor = (keys.indexOf(busiest) + 1) % n;
      busiest.inFlight++;
      _acquireCount++;
      return busiest;
    }
    // 全部冷却:取最快恢复的。只读扫描、不排序共享列表。
    DateTime until(KeyInfo k) => k.blockedUntil ?? DateTime(2000);
    KeyInfo? soonest;
    for (final k in keys) {
      if (soonest == null) {
        soonest = k;
        continue;
      }
      final a = until(k);
      final b = until(soonest);
      if (a.isBefore(b) || (a == b && k.inFlight < soonest.inFlight)) {
        soonest = k;
      }
    }
    soonest!.inFlight++;
    _acquireCount++;
    return soonest;
  }

  /// 请求结束(无论成功/失败)时调用,递减在途计数。
  @override
  void release(KeyInfo k) {
    if (k.inFlight > 0) k.inFlight--;
  }

  @override
  void markOk(KeyInfo k) {
    k.ok++;
    k.blockedUntil = null;
    k.blockedReason = null;
  }

  /// 429 限流:冷却时长由调用方按窗口算好(最长 7 天)。[window] 只用于
  /// 界面/日志展示,便于事后核对「到底是什么窗口」;[scope] 决定这波限流
  /// 挡住的是付费模型还是免费模型。
  @override
  void markRateLimited(
    KeyInfo k, {
    Duration? retryAfter,
    String? window,
    KeyBlockScope scope = KeyBlockScope.paidOnly,
  }) {
    k.rateLimited++;
    var d = retryAfter ?? rateLimitCooldown;
    if (d > maxRateLimitCooldown) d = maxRateLimitCooldown;
    k.blockedUntil = DateTime.now().add(d);
    k.blockedScope = scope;
    final suffix = switch (scope) {
      KeyBlockScope.all => '',
      KeyBlockScope.paidOnly => '(仅付费)',
      KeyBlockScope.freeOnly => '(仅免费)',
    };
    k.blockedReason = '${window == null ? '429' : '429 $window'}$suffix';
  }

  /// 额度 / 套餐类 400(insufficient credits 等):该 Key 重试必复现,
  /// 先冷却到额度可能补充的时间点,池里换别的 Key 继续。
  /// 作用域是 [KeyBlockScope.paidOnly] —— 额度只影响付费模型,免费模型
  /// 不扣 credits,同一把 Key 仍然可用。
  @override
  void markCreditsExhausted(
    KeyInfo k, {
    Duration? retryAfter,
    String reason = '额度不足',
  }) {
    k.creditsExhausted++;
    k.blockedUntil = DateTime.now().add(retryAfter ?? creditsCooldown);
    k.blockedScope = KeyBlockScope.paidOnly;
    k.blockedReason = reason;
  }

  /// 重置全部 Key 的 429 / 额度记录:解除冷却标记 + 计数清零。
  /// 返回受影响(原先处于冷却或有过 429 / 额度错误)的 Key 数。
  int resetRateLimits() {
    var n = 0;
    for (final k in keys) {
      if (k.blockedUntil != null ||
          k.rateLimited > 0 ||
          k.creditsExhausted > 0) {
        n++;
      }
      k.blockedUntil = null;
      k.blockedReason = null;
      k.blockedScope = KeyBlockScope.all;
      k.rateLimited = 0;
      k.creditsExhausted = 0;
    }
    return n;
  }

  @override
  void markAuthError(KeyInfo k) {
    k.authError++;
    // Key 可能失效,冷却 10 分钟再说
    k.blockedUntil = DateTime.now().add(const Duration(minutes: 10));
    k.blockedScope = KeyBlockScope.all;
    k.blockedReason = '401/403';
  }

  @override
  void markError(KeyInfo k) {
    k.otherError++;
  }

  int get blockedCount => keys.where((k) => k.isBlocked).length;

  /// 未处于冷却、可立刻用于该类型模型的 Key 数量。
  @override
  int availableFor({required bool freeModel}) =>
      keys.where((k) => !k.isBlockedFor(freeModel: freeModel)).length;

  /// 兼容旧口径(按付费模型算)。
  int get availableCount => availableFor(freeModel: false);

  /// 界面录入解析:每行一个 Key,`#` 开头为注释。
  /// 返回 (新增数, 跳过数, 非法行示例)。
  static ({int added, int skipped, List<String> invalid}) parseInput(
    String text,
  ) {
    var added = 0;
    var skipped = 0;
    final invalid = <String>[];
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      if (!isPlausibleKey(line)) {
        skipped++;
        if (invalid.length < 5) {
          invalid.add(line.length > 24 ? '${line.substring(0, 24)}…' : line);
        }
        continue;
      }
      added++;
    }
    return (added: added, skipped: skipped, invalid: invalid);
  }

  /// CC Key 形态:`user_` 前缀 + 至少 4 位 [A-Za-z0-9_-]。
  /// (getApiKey 的上游正则同样是 user_[a-zA-Z0-9_-]+,这里略微放宽长度下限。)
  static bool isPlausibleKey(String k) {
    return RegExp(r'^user_[A-Za-z0-9_-]{4,}$').hasMatch(k);
  }

  Map<String, dynamic> stats() => {
    'total': keys.length,
    'blocked': blockedCount,
    'available': keys.length - blockedCount,
    'acquireCount': _acquireCount,
    'inFlight': keys.fold(0, (s, k) => s + k.inFlight),
    'totalOk': keys.fold(0, (s, k) => s + k.ok),
    'total429': keys.fold(0, (s, k) => s + k.rateLimited),
    'totalAuth': keys.fold(0, (s, k) => s + k.authError),
    'totalErr': keys.fold(0, (s, k) => s + k.otherError),
    'totalCredits': keys.fold(0, (s, k) => s + k.creditsExhausted),
  };
}