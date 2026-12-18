// Command Code Key 池:界面录入 `user_` 开头的 Key,按轮询 + 冷却调度。
//
// 冷却语义(参考 nim_server 的 Key 池,适配 CC 上游):
//   - 429 限流 → 按 CommandCode 长周期窗口冷却(普通 5 小时,weekly 7 天,
//     month 30 天;调用方经 ccRateLimitCooldown 判定后传入,不再秒级截断);
//   - 401/403 → 冷却 10 分钟(Key 可能失效);
//   - 其余错误只计数,不冷却。
//   界面提供「重置 429 记录」按钮(resetRateLimits)手动解除冷却。
//
// 重试决策(CC 上游特性)在上游客户端里做:池中只有 1 个 Key 时,
// 429 直接失败(换无可换,重试只会再吃一次限流);多 Key 时换 Key 重试。
import 'cc_upstream.dart';

/// 单个 Key 的状态与统计。
class KeyInfo extends KeyInfoLike {
  KeyInfo(super.key, {this.source = 'ui'});

  final String source;

  int ok = 0;
  int rateLimited = 0; // 429
  int authError = 0; // 401/403
  int otherError = 0; // 5xx / 网络错误

  DateTime? blockedUntil;

  /// 正在处理中的上游请求数(并发调度用:acquire 优先挑空闲的 Key,
  /// 请求结束由 KeyPool.release 递减)。
  int inFlight = 0;

  bool get isBlocked {
    final t = blockedUntil;
    return t != null && t.isAfter(DateTime.now());
  }

  int get cooldownSeconds {
    if (!isBlocked) return 0;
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
    'blockedUntil': blockedUntil?.toIso8601String(),
  };
}

class KeyPool implements KeyPoolRef {
  KeyPool({this.rateLimitCooldown = const Duration(hours: 5)});

  final Duration rateLimitCooldown;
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
  ///  1. 未冷却 且 在途数 < maxInFlightPerKey;
  ///  2. 未冷却但在途已满:取在途最少的(Key 少、并发高时仍放行);
  ///  3. 全部冷却:取最快恢复的,并列时在途少的优先(仍放行,由上游决定)。
  @override
  KeyInfo? acquire({int maxInFlightPerKey = 1}) {
    if (keys.isEmpty) return null;
    final n = keys.length;
    KeyInfo? busiest;
    for (var i = 0; i < n; i++) {
      final idx = (_cursor + i) % n;
      final k = keys[idx];
      if (k.isBlocked) continue;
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
  }

  @override
  void markRateLimited(KeyInfo k, {Duration? retryAfter}) {
    k.rateLimited++;
    k.blockedUntil = DateTime.now().add(retryAfter ?? rateLimitCooldown);
  }

  /// 重置全部 Key 的 429 记录:解除冷却标记 + 429 计数清零。
  /// 返回受影响(原先处于冷却或有过 429)的 Key 数。
  int resetRateLimits() {
    var n = 0;
    for (final k in keys) {
      if (k.blockedUntil != null || k.rateLimited > 0) n++;
      k.blockedUntil = null;
      k.rateLimited = 0;
    }
    return n;
  }

  @override
  void markAuthError(KeyInfo k) {
    k.authError++;
    // Key 可能失效,冷却 10 分钟再说
    k.blockedUntil = DateTime.now().add(const Duration(minutes: 10));
  }

  @override
  void markError(KeyInfo k) {
    k.otherError++;
  }

  int get blockedCount => keys.where((k) => k.isBlocked).length;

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
  };
}