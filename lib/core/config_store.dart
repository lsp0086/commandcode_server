import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'app_paths.dart';

/// 应用配置,持久化在 ~/.commandcode_server/config.json。
/// 默认监听端口 **8001**(用户指定),对客户端暴露固定 API Key。
class AppConfig {
  AppConfig({
    this.host = '127.0.0.1',
    this.port = 8001,
    String? apiKey,
    this.keys = const <String>[],
    this.maxAttempts = 10,
    this.retryIntervalSeconds = 1,
    this.switchKeyOnRetry = true,
    this.maxConcurrentRequests = 64,
    this.maxInFlightPerKey = 1,
    this.streamIdleSeconds = 30,
    this.nonStreamIdleSeconds = 90,
    this.preResponseTimeoutSeconds = 900,
    this.autoRefreshModels = true,
    this.refreshIntervalSeconds = 60,
    Map<String, String>? virtualModelsInit,
    this.switchAlias = 'CommandFree',
    List<String>? switchOptionsInit,
    int switchActiveIndexInit = 0,
    this.emptySystemPlaceholder = true,
    this.autoContinueStream = false,
    this.cliMode = 'agent',
    this.cliSessionMode = 'interactive',
    this.zdr = false,
    this.fingerprintSalt = '',
    this.deviceProjectDir = '',
    this.upstreamProxy = '',
  }) : apiKey = apiKey ?? _randomApiKey(),
       virtualModels = virtualModelsInit ?? <String, String>{} {
    // 切换候选按别名登记;默认只给 Switch 别名一份 A/B 候选
    switchOptionsByAlias[switchAlias] =
        switchOptionsInit ??
        ['deepseek/deepseek-v4-flash', 'xiaomi/mimo-v2.5'];
    switchActiveByAlias[switchAlias] = switchActiveIndexInit;
    // 保证 Switch 别名始终有指向(自定义表未包含该别名时补默认目标)
    virtualModels[switchAlias] ??=
        switchOptionsByAlias[switchAlias]![switchActiveByAlias[switchAlias]!];
  }

  String host;
  int port;

  /// 对客户端暴露的固定 API Key(客户端软件里统一填它)。
  String apiKey;

  /// Command Code Key 池(`user_` 开头,界面录入,持久化在本机)。
  List<String> keys;

  /// 每个请求最多尝试的次数(非 2xx 响应 / 网络异常都会重试)。
  int maxAttempts;

  /// 两次尝试之间的等待秒数(0 = 立即重试)。
  int retryIntervalSeconds;

  /// 重试时是否切换 Key(默认切换)。关闭后仅 429 限流仍强制换 Key;
  /// **池中只有 1 个 Key 时 429 直接失败**(换无可换)。
  bool switchKeyOnRetry;

  /// 并发上限:同时向上游转发的最大请求数。
  int maxConcurrentRequests;

  /// 同一个 Key 最多同时服务的请求数(把并发负载摊到更多 Key 上)。
  int maxInFlightPerKey;

  /// 流式:上游静默告警阈值(超过只记日志 + 保活等待,不直接断流);
  /// 非流式:上游读空闲超时(超过即回 429)。都只计「等下一个 chunk」。
  int streamIdleSeconds;
  int nonStreamIdleSeconds;

  /// 流式请求「建连前」阶段(等上游首个响应头)的总时限兜底(秒):
  /// 超过即中止换 Key/换模型重试并按流内错误收尾;0 = 不限。
  /// 该阶段 SSE 已建立并持续发保活,此值主要防 retryInterval 等
  /// 病态配置把请求挂上几个小时。
  int preResponseTimeoutSeconds;

  bool autoRefreshModels;
  int refreshIntervalSeconds;

  /// 虚拟模型表:别名 → 真实模型 id(命中时代理改写成真实模型再转发)。
  Map<String, String> virtualModels;

  /// Switch 模型:一个别名在两个目标之间切换(界面开关即翻转)。
  String switchAlias;

  /// 切换候选:别名 → 候选真实模型列表(任意虚拟模型别名都可登记;
  /// 列表 ≥2 个即视为「可切换」,界面点「切换」即在候选间翻转)。
  Map<String, List<String>> switchOptionsByAlias = <String, List<String>>{};

  /// 各可切换别名当前停靠的候选下标。
  Map<String, int> switchActiveByAlias = <String, int>{};

  /// 兼容旧字段:读写 switchAlias 专属的候选列表 / 当前下标。
  List<String> get switchOptions =>
      switchOptionsByAlias[switchAlias] ?? const <String>[];
  set switchOptions(List<String> v) =>
      switchOptionsByAlias[switchAlias] = List<String>.from(v);

  int get switchActiveIndex => switchActiveByAlias[switchAlias] ?? 0;
  set switchActiveIndex(int v) => switchActiveByAlias[switchAlias] = v;

  /// 某别名的切换候选列表(未登记返回空)。
  List<String> optionsOf(String alias) => switchOptionsByAlias[alias] ?? const [];

  /// 某别名当前停靠的候选下标。
  int activeIndexOf(String alias) => switchActiveByAlias[alias] ?? 0;

  /// 别名是否有 ≥2 个候选(可切换)。
  bool isSwitchable(String alias) => optionsOf(alias).length >= 2;

  /// 无 system prompt 时发空格占位,阻止 CC 上游注入约 7.5K token 默认提示词。
  bool emptySystemPlaceholder;

  /// 自动续流:流式收尾不再弹用户确认(假审批),改由 AI 连审 3 轮;
  /// 任一轮判未完成直接续跑拼接,三轮全过才返回审计收尾。
  bool autoContinueStream;

  /// 信封 mode(agent / learning / custom-agent / ...)。
  String cliMode;

  /// lifecycle metadata 的 mode(interactive / non-interactive)。
  String cliSessionMode;

  /// 请求 Command Code 使用 ZDR-only 路由。
  bool zdr;

  /// 设备指纹盐:成批更换所有 Key 的设备身份。
  String fingerprintSalt;

  /// 伪装的项目目录(空则用内置 Windows 路径)。
  String deviceProjectDir;

  /// 上游 HTTP 代理(仅 http:// CONNECT,dart:io 不支持代理鉴权)。
  String upstreamProxy;

  String get switchTarget => virtualModels[switchAlias] ?? '';

  set switchTarget(String model) => virtualModels[switchAlias] = model;

  /// 翻转指定别名(默认 switchAlias)在当前候选间的停靠位置。
  void flipSwitch([String? alias]) {
    final a = alias ?? switchAlias;
    final options = switchOptionsByAlias[a];
    if (options == null || options.length < 2) return;
    final idx = (switchActiveByAlias[a]! + 1) % options.length;
    switchActiveByAlias[a] = idx;
    virtualModels[a] = options[idx];
  }

  static String _randomApiKey() {
    final r = Random.secure();
    final bytes = List<int>.generate(24, (_) => r.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'sk-cc-$hex';
  }

  static Future<AppConfig> load() async {
    final config = AppConfig();
    try {
      final file = File(AppPaths.configFile);
      if (await file.exists()) {
        final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        config.host = json['host'] as String? ?? config.host;
        config.port = (json['port'] as int? ?? config.port).clamp(1, 65535);
        config.apiKey = json['apiKey'] as String? ?? config.apiKey;
        final keys = json['keys'];
        if (keys is List) {
          config.keys = keys.map((e) => e.toString()).toList();
        }
        config.maxAttempts = (json['maxAttempts'] as int? ?? config.maxAttempts).clamp(1, 50);
        config.retryIntervalSeconds =
            (json['retryIntervalSeconds'] as int? ?? config.retryIntervalSeconds).clamp(0, 300);
        config.switchKeyOnRetry = json['switchKeyOnRetry'] as bool? ?? config.switchKeyOnRetry;
        config.maxConcurrentRequests =
            (json['maxConcurrentRequests'] as int? ?? config.maxConcurrentRequests).clamp(1, 2000);
        config.maxInFlightPerKey =
            (json['maxInFlightPerKey'] as int? ?? config.maxInFlightPerKey).clamp(1, 64);
        config.streamIdleSeconds =
            (json['streamIdleSeconds'] as int? ?? config.streamIdleSeconds).clamp(5, 3600);
        config.nonStreamIdleSeconds =
            (json['nonStreamIdleSeconds'] as int? ?? config.nonStreamIdleSeconds).clamp(5, 3600);
        config.preResponseTimeoutSeconds =
            (json['preResponseTimeoutSeconds'] as int? ??
                    config.preResponseTimeoutSeconds)
                .clamp(0, 7200);
        config.autoRefreshModels =
            json['autoRefreshModels'] as bool? ?? config.autoRefreshModels;
        config.refreshIntervalSeconds =
            (json['refreshIntervalSeconds'] as int? ?? config.refreshIntervalSeconds).clamp(10, 3600);
        final vm = json['virtualModels'];
        if (vm is Map) {
          config.virtualModels = vm.map((k, v) => MapEntry(k.toString(), v.toString()));
        }
        config.switchAlias = json['switchAlias'] as String? ?? config.switchAlias;
        // 切换候选:先清掉构造函数里的默认登记(避免自定义 switchAlias
        // 残留默认别名的幽灵条目),再从文件重建
        config.switchOptionsByAlias = {};
        config.switchActiveByAlias = {};
        // 新格式按别名映射;旧格式(switchOptions/switchActiveIndex
        // 仅描述 switchAlias)整体迁移进来
        final soByAlias = json['switchOptionsByAlias'];
        if (soByAlias is Map) {
          config.switchOptionsByAlias = soByAlias.map((k, v) => MapEntry(
            k.toString(),
            (v as List).map((e) => e.toString()).toList(),
          ));
        }
        final saByAlias = json['switchActiveByAlias'];
        if (saByAlias is Map) {
          config.switchActiveByAlias = saByAlias.map(
            (k, v) => MapEntry(k.toString(), v is int ? v : 0),
          );
        }
        final so = json['switchOptions'];
        if (so is List && so.isNotEmpty) {
          config.switchOptionsByAlias[config.switchAlias] =
              so.map((e) => e.toString()).toList();
        }
        final saIdx = json['switchActiveIndex'];
        if (saIdx is int) {
          config.switchActiveByAlias[config.switchAlias] = saIdx;
        }
        // 文件里完全没有切换候选时,给 Switch 别名一份默认 A/B
        if (!config.switchOptionsByAlias.containsKey(config.switchAlias)) {
          config.switchOptionsByAlias[config.switchAlias] = [
            'deepseek/deepseek-v4-flash',
            'xiaomi/mimo-v2.5',
          ];
        }
        config.switchActiveByAlias.putIfAbsent(config.switchAlias, () => 0);
        // 以各别名当前停靠位置自愈虚拟模型表
        for (final e in config.switchOptionsByAlias.entries) {
          final options = e.value;
          if (options.isEmpty) continue;
          final idx = (config.switchActiveByAlias[e.key] ?? 0).clamp(
            0,
            options.length - 1,
          );
          config.switchActiveByAlias[e.key] = idx;
          config.virtualModels[e.key] = options[idx];
        }
        config.emptySystemPlaceholder =
            json['emptySystemPlaceholder'] as bool? ?? config.emptySystemPlaceholder;
        config.autoContinueStream =
            json['autoContinueStream'] as bool? ?? config.autoContinueStream;
        config.cliMode = json['cliMode'] as String? ?? config.cliMode;
        config.cliSessionMode = json['cliSessionMode'] as String? ?? config.cliSessionMode;
        config.zdr = json['zdr'] as bool? ?? config.zdr;
        config.fingerprintSalt = json['fingerprintSalt'] as String? ?? config.fingerprintSalt;
        config.deviceProjectDir = json['deviceProjectDir'] as String? ?? config.deviceProjectDir;
        config.upstreamProxy = json['upstreamProxy'] as String? ?? config.upstreamProxy;
      }
    } catch (_) {
      // 配置损坏时使用默认值
    }
    return config;
  }

  Future<void> save() async {
    await AppPaths.ensureDataDirs();
    final file = File(AppPaths.configFile);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'host': host,
        'port': port,
        'apiKey': apiKey,
        'keys': keys,
        'maxAttempts': maxAttempts,
        'retryIntervalSeconds': retryIntervalSeconds,
        'switchKeyOnRetry': switchKeyOnRetry,
        'maxConcurrentRequests': maxConcurrentRequests,
        'maxInFlightPerKey': maxInFlightPerKey,
        'streamIdleSeconds': streamIdleSeconds,
        'nonStreamIdleSeconds': nonStreamIdleSeconds,
        'preResponseTimeoutSeconds': preResponseTimeoutSeconds,
        'autoRefreshModels': autoRefreshModels,
        'refreshIntervalSeconds': refreshIntervalSeconds,
        'virtualModels': virtualModels,
        'switchAlias': switchAlias,
        'switchOptions': switchOptions,
        'switchActiveIndex': switchActiveIndex,
        'switchOptionsByAlias': switchOptionsByAlias,
        'switchActiveByAlias': switchActiveByAlias,
        'emptySystemPlaceholder': emptySystemPlaceholder,
        'autoContinueStream': autoContinueStream,
        'cliMode': cliMode,
        'cliSessionMode': cliSessionMode,
        'zdr': zdr,
        'fingerprintSalt': fingerprintSalt,
        'deviceProjectDir': deviceProjectDir,
        'upstreamProxy': upstreamProxy,
      }),
    );
  }
}