import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/cc_envelope.dart';
import '../core/cc_free_catalog.dart';
import '../core/cc_models.dart';
import '../core/cc_upstream.dart';
import '../core/config_store.dart';
import '../core/key_pool.dart';
import '../core/log_store.dart';
import '../core/proxy_server.dart';

/// 应用中枢:加载配置 / Key 池,启停代理服务,定时拉取模型清单。
class AppController extends ChangeNotifier {
  AppController() {
    log = LogStore();
    pool = KeyPool();
  }

  late final LogStore log;
  late final KeyPool pool;
  late AppConfig config;
  late CcUpstream upstream;
  late DeviceProfile device;
  ProxyServer? server;

  Timer? _refreshTimer;
  Timer? _uiTimer;

  List<CcModel> models = const [];
  bool modelsLoading = false;
  String? modelsError;
  DateTime? modelsRefreshedAt;

  bool get serviceRunning => server?.isRunning ?? false;
  String get address =>
      server?.address ?? 'http://${config.host}:${config.port}/v1';
  int get keysCount => pool.length;

  bool get _modelsFresh {
    final t = modelsRefreshedAt;
    if (t == null) return false;
    return DateTime.now().difference(t).inSeconds < config.refreshIntervalSeconds;
  }

  Future<void> init() async {
    config = await AppConfig.load();
    device = DeviceProfile(projectDir: config.deviceProjectDir);
    upstream = CcUpstream(
      pool: pool,
      device: device,
      maxAttempts: config.maxAttempts,
      retryInterval: Duration(seconds: config.retryIntervalSeconds),
      switchKeyOnRetry: config.switchKeyOnRetry,
      maxInFlightPerKey: config.maxInFlightPerKey,
      fingerprintSalt: config.fingerprintSalt,
      cliMode: config.cliMode,
      cliSessionMode: config.cliSessionMode,
      zdr: config.zdr,
      upstreamProxy: config.upstreamProxy,
      onAttempt: (attempt, max, msg) =>
          log.info('重试 $attempt/$max: $msg'),
    );
    upstream.configureClient();

    // Key 池:界面录入持久化在 config.json
    pool.replaceAll(
      config.keys
          .where(KeyPool.isPlausibleKey)
          .map((k) => KeyInfo(k, source: 'config'))
          .toList(),
    );

    server = ProxyServer(
      host: config.host,
      port: config.port,
      apiKey: config.apiKey,
      pool: pool,
      upstream: upstream,
      log: log,
      device: device,
      modelsProvider: _modelsForServer,
      maxConcurrentRequests: config.maxConcurrentRequests,
      streamIdleTimeout: Duration(seconds: config.streamIdleSeconds),
      nonStreamIdleTimeout: Duration(seconds: config.nonStreamIdleSeconds),
      preResponseTimeout: config.preResponseTimeoutSeconds > 0
          ? Duration(seconds: config.preResponseTimeoutSeconds)
          : null,
      emptySystemPlaceholder: config.emptySystemPlaceholder,
      autoContinueStream: config.autoContinueStream,
      cliMode: config.cliMode,
      virtualModels: config.virtualModels,
      // CommandFree 遇 429 自动换模型:候选表 / 停靠下标与配置共享引用,
      // 切换后立即持久化并刷新界面
      switchOptionsByAlias: config.switchOptionsByAlias,
      switchActiveByAlias: config.switchActiveByAlias,
      onModelSwitched: (alias, from, to) {
        unawaited(config.save());
        notifyListeners();
      },
    );

    log.info('commandcode_server 初始化完成 (协议版本 ${CcDefaults.protocolVersion})');
    if (pool.keys.isEmpty) {
      log.warn('Key 池为空:请在「密钥」页录入 Command Code Key (user_ 开头)');
    } else {
      log.success('已加载 ${pool.length} 个 Key');
    }

    // 协议漂移检测(只告警,不自动改版本号)
    unawaited(upstream.checkProtocolDrift((level, msg) {
      if (level == 'warn') {
        log.warn(msg);
      } else {
        log.info(msg);
      }
    }));

    // 界面秒级刷新(Key 冷却倒计时等)
    _uiTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => notifyListeners(),
    );
    _scheduleRefreshTimer();
  }

  Future<List<CcModel>> _modelsForServer() async {
    if (_modelsFresh && models.isNotEmpty) return models;
    return _fetchModels();
  }

  Future<List<CcModel>> _fetchModels() async {
    final key = pool.keys.isNotEmpty ? pool.keys.first.key : null;
    final result = await upstream.fetchModels(key);
    // free 判定 / 上下文排序以官方 Free 页面为准(运行时抓取,6 小时缓存);
    // 抓取失败沿用上次目录或退回内置兜底,不影响模型列表本身。
    final catalog = await upstream.refreshFreeCatalog();
    if (catalog.fetched) {
      if (catalog.ok) {
        log.info('官方 Free 目录已更新:${CcFreeCatalog.entries.length} 个免费模型');
      } else if (CcFreeCatalog.fromPage) {
        log.warn('官方 Free 目录刷新失败,沿用上次获取的目录');
      } else {
        log.warn('官方 Free 目录抓取失败,使用内置兜底目录');
      }
    }
    // 只在拿到真实动态列表时做下架兜底:第一天配置的模型第二天被上游下架
    // (free 模型轮换尤其常见)时,自动替换成列表里的其他 free 模型。
    if (upstream.lastModelsFetchDynamic) {
      final changes = CcModels.reconcileMissingModels(
        availableIds: result.map((m) => m.id),
        virtualModels: config.virtualModels,
        switchOptionsByAlias: config.switchOptionsByAlias,
        switchActiveByAlias: config.switchActiveByAlias,
        commandFreeAlias: ProxyServer.commandFreeAlias,
      );
      if (changes.isNotEmpty) {
        for (final c in changes) {
          log.warn('模型下架兜底:${c.alias} 的 ${c.from} 已不在最新列表,'
              '自动替换为 ${c.to}');
        }
        await config.save();
        notifyListeners();
      }
    }
    return result;
  }

  Future<void> refreshModels({bool force = false}) async {
    if (modelsLoading) return;
    if (!force && _modelsFresh) return;
    modelsLoading = true;
    modelsError = null;
    notifyListeners();
    try {
      final result = await _fetchModels();
      final firstKey = pool.keys.isNotEmpty ? pool.keys.first.key : null;
      // 拉不到动态列表时 fetchModels 已回退硬编码列表;这里按结果刷新
      models = result;
      modelsRefreshedAt = DateTime.now();
      log.success('模型列表已刷新 (${models.length} 个)');
      if (firstKey == null) {
        modelsError = '未录入 Key,展示的是内置兜底模型列表';
      }
    } catch (e) {
      modelsError = '拉取失败: $e';
      log.warn('模型拉取失败: $e');
    } finally {
      modelsLoading = false;
      notifyListeners();
    }
  }

  // ── Key 池管理(界面录入) ─────────────────────────

  /// 解析多行文本并追加到池中。返回 (新增数, 跳过数, 非法示例)。
  Future<({int added, int skipped, List<String> invalid})> addKeysFromText(
    String text,
  ) async {
    final parsed = KeyPool.parseInput(text);
    final valid = <String>[];
    for (final line in text.split('\n')) {
      final k = line.trim();
      if (k.isEmpty || k.startsWith('#')) continue;
      if (KeyPool.isPlausibleKey(k) && !config.keys.contains(k)) {
        valid.add(k);
      }
    }
    if (valid.isNotEmpty) {
      config.keys = [...config.keys, ...valid];
      pool.replaceAll(
        config.keys.map((k) => KeyInfo(k, source: 'config')).toList(),
      );
      await config.save();
    }
    log.success('已添加 ${valid.length} 个 Key(跳过 ${parsed.skipped} 行)');
    notifyListeners();
    if (serviceRunning && models.isEmpty) {
      unawaited(refreshModels(force: true));
    }
    return (
      added: valid.length,
      skipped: parsed.skipped,
      invalid: parsed.invalid,
    );
  }

  Future<void> removeKey(String key) async {
    config.keys = config.keys.where((k) => k != key).toList();
    pool.remove(key);
    await config.save();
    log.info('已移除 Key ${KeyInfo(key).masked}');
    notifyListeners();
  }

  Future<void> clearKeys() async {
    config.keys = <String>[];
    pool.clear();
    await config.save();
    log.warn('已清空 Key 池');
    notifyListeners();
  }

  /// 重置全部 Key 的 429 记录:解除冷却标记 + 429 计数清零,
  /// 并清除 free 模型的 limits 标记(次日刷新探测随之停止)。
  void resetRateLimits() {
    final n = pool.resetRateLimits();
    server?.clearFreeModelLimits();
    log.info('已重置 $n 个 Key 的 429 记录(冷却解除、计数清零)');
    notifyListeners();
  }

  // ── 服务启停 ─────────────────────────────────────

  Future<void> startService() async {
    if (serviceRunning) {
      log.info('启动请求被忽略:服务已在运行 (${server!.address})');
      return;
    }
    if (pool.keys.isEmpty) {
      log.error('无法启动:Key 池为空,请先录入 Key');
      return;
    }
    try {
      _applyConfigToServer();
      await server!.start();
      log.info('客户端接入地址: ${server!.address}  固定 Key: ${config.apiKey}');
      _scheduleRefreshTimer();
      notifyListeners();
      if (models.isEmpty) {
        unawaited(refreshModels(force: true));
      }
    } catch (e) {
      log.error('启动失败: $e');
    }
  }

  Future<void> stopService() async {
    if (!serviceRunning) return;
    await server!.stop();
    _refreshTimer?.cancel();
    notifyListeners();
  }

  /// 把当前配置同步到运行中的服务(界面改动即时生效)。
  void _applyConfigToServer() {
    final s = server;
    if (s == null) return;
    s.host = config.host;
    s.port = config.port;
    s.apiKey = config.apiKey;
    s.maxConcurrentRequests = config.maxConcurrentRequests;
    s.streamIdleTimeout = Duration(seconds: config.streamIdleSeconds);
    s.nonStreamIdleTimeout = Duration(seconds: config.nonStreamIdleSeconds);
    s.preResponseTimeout = config.preResponseTimeoutSeconds > 0
        ? Duration(seconds: config.preResponseTimeoutSeconds)
        : null;
    s.emptySystemPlaceholder = config.emptySystemPlaceholder;
    s.autoContinueStream = config.autoContinueStream;
    s.cliMode = config.cliMode;
    upstream.maxAttempts = config.maxAttempts;
    upstream.retryInterval = Duration(seconds: config.retryIntervalSeconds);
    upstream.switchKeyOnRetry = config.switchKeyOnRetry;
    upstream.maxInFlightPerKey = config.maxInFlightPerKey;
    upstream.fingerprintSalt = config.fingerprintSalt;
    upstream.cliMode = config.cliMode;
    upstream.cliSessionMode = config.cliSessionMode;
    upstream.zdr = config.zdr;
    upstream.upstreamProxy = config.upstreamProxy;
    upstream.configureClient();
  }

  /// 界面改配置后调用:持久化 + 应用到运行中的服务。
  Future<void> updateConfig({
    String? host,
    int? port,
    String? apiKey,
    int? maxAttempts,
    int? retryIntervalSeconds,
    bool? switchKeyOnRetry,
    int? maxConcurrentRequests,
    int? maxInFlightPerKey,
    int? streamIdleSeconds,
    int? nonStreamIdleSeconds,
    int? preResponseTimeoutSeconds,
    bool? autoRefreshModels,
    int? refreshIntervalSeconds,
    bool? emptySystemPlaceholder,
    bool? autoContinueStream,
    String? cliMode,
    String? cliSessionMode,
    bool? zdr,
    String? fingerprintSalt,
    String? deviceProjectDir,
    String? upstreamProxy,
  }) async {
    if (host != null) config.host = host;
    if (port != null) config.port = port;
    if (apiKey != null) config.apiKey = apiKey;
    if (maxAttempts != null) config.maxAttempts = maxAttempts;
    if (retryIntervalSeconds != null) {
      config.retryIntervalSeconds = retryIntervalSeconds;
    }
    if (switchKeyOnRetry != null) {
      config.switchKeyOnRetry = switchKeyOnRetry;
    }
    if (maxConcurrentRequests != null) {
      config.maxConcurrentRequests = maxConcurrentRequests;
    }
    if (maxInFlightPerKey != null) {
      config.maxInFlightPerKey = maxInFlightPerKey;
    }
    if (streamIdleSeconds != null) config.streamIdleSeconds = streamIdleSeconds;
    if (nonStreamIdleSeconds != null) {
      config.nonStreamIdleSeconds = nonStreamIdleSeconds;
    }
    if (preResponseTimeoutSeconds != null) {
      config.preResponseTimeoutSeconds = preResponseTimeoutSeconds;
    }
    if (autoRefreshModels != null) {
      config.autoRefreshModels = autoRefreshModels;
    }
    if (refreshIntervalSeconds != null) {
      config.refreshIntervalSeconds = refreshIntervalSeconds;
    }
    if (emptySystemPlaceholder != null) {
      config.emptySystemPlaceholder = emptySystemPlaceholder;
    }
    if (autoContinueStream != null) {
      config.autoContinueStream = autoContinueStream;
    }
    if (cliMode != null) config.cliMode = cliMode;
    if (cliSessionMode != null) config.cliSessionMode = cliSessionMode;
    if (zdr != null) config.zdr = zdr;
    if (fingerprintSalt != null) config.fingerprintSalt = fingerprintSalt;
    if (deviceProjectDir != null) {
      config.deviceProjectDir = deviceProjectDir;
      device = DeviceProfile(projectDir: deviceProjectDir);
    }
    if (upstreamProxy != null) config.upstreamProxy = upstreamProxy;
    await config.save();
    _applyConfigToServer();
    _scheduleRefreshTimer();
    notifyListeners();
  }

  // ── 虚拟模型 ─────────────────────────────────────

  Future<void> setVirtualModel(String alias, String target) async {
    config.virtualModels[alias] = target;
    // 可切换别名:目标命中候选时同步停靠下标,保证列表高亮一致
    final i = config.optionsOf(alias).indexOf(target);
    if (i >= 0) config.switchActiveByAlias[alias] = i;
    await config.save();
    log.info('虚拟模型 $alias → $target');
    notifyListeners();
  }

  Future<void> removeVirtualModel(String alias) async {
    if (alias == config.switchAlias) return; // Switch 别名不可删
    config.virtualModels.remove(alias);
    config.switchOptionsByAlias.remove(alias);
    config.switchActiveByAlias.remove(alias);
    await config.save();
    notifyListeners();
  }

  /// 翻转指定别名(默认 Switch 别名)在当前候选间的停靠位置。
  Future<void> flipSwitch([String? alias]) async {
    final a = alias ?? config.switchAlias;
    config.flipSwitch(a);
    await config.save();
    log.info('$a 切换到 ${config.virtualModels[a]}');
    notifyListeners();
  }

  /// 登记某别名的切换候选并停靠到 activeIndex(≥1 个即可,
  /// ≥2 个时界面判定为「可切换」)。
  Future<void> setSwitchOptions(
    String alias,
    List<String> options,
    int activeIndex,
  ) async {
    if (options.isEmpty) return;
    config.switchOptionsByAlias[alias] = List<String>.from(options);
    final idx = activeIndex.clamp(0, options.length - 1);
    config.switchActiveByAlias[alias] = idx;
    config.virtualModels[alias] = options[idx];
    await config.save();
    notifyListeners();
  }

  /// 给别名追加一个切换候选(重复则忽略)。
  Future<void> addSwitchTarget(String alias, String target) async {
    final options = [...config.optionsOf(alias)];
    if (options.contains(target)) return;
    options.add(target);
    await setSwitchOptions(alias, options, config.activeIndexOf(alias));
  }

  /// 删除别名的一个切换候选(至少保留 1 个;停靠点换算:删在停靠点前
  /// 则前移,删的正是停靠点则回落到余下第一个)。
  Future<void> removeSwitchTarget(String alias, String target) async {
    final options = config.optionsOf(alias);
    if (options.length <= 1) return;
    final removedAt = options.indexOf(target);
    if (removedAt < 0) return;
    final parked = config.activeIndexOf(alias);
    final nextIdx = removedAt < parked
        ? parked - 1
        : (removedAt == parked
              ? 0
              : parked);
    final next = options.where((t) => t != target).toList();
    await setSwitchOptions(alias, next, nextIdx);
  }

  /// 取消别名的可切换属性(回落为单目标映射,保留当前指向)。
  Future<void> clearSwitchAlias(String alias) async {
    if (config.switchOptionsByAlias.remove(alias) == null) return;
    config.switchActiveByAlias.remove(alias);
    await config.save();
    notifyListeners();
  }

  // ── 定时刷新 ────────────────────────────────────

  void _scheduleRefreshTimer() {
    _refreshTimer?.cancel();
    if (!config.autoRefreshModels || !serviceRunning) return;
    _refreshTimer = Timer.periodic(
      Duration(seconds: config.refreshIntervalSeconds),
      (_) => refreshModels(),
    );
  }

  Map<String, dynamic>? get serverStats => server?.stats();

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _uiTimer?.cancel();
    super.dispose();
  }
}