// 无界面模式:服务器 / Docker / CI 直接跑代理。
//
//   dart run bin/serve.dart --port 8001 --keys user_xxx,user_yyy
//   dart run bin/serve.dart --port 8001 --keys user_xxx --api-key sk-cc-test
//
// Key 也可用环境变量:CC_KEYS="user_a user_b"(逗号/空格分隔)。
// 其余参数默认与 config.json 一致;无界面模式不读界面配置,全部走参数/默认值。
import 'dart:async';
import 'dart:io';

import 'package:commandcode_server/core/cc_envelope.dart';
import 'package:commandcode_server/core/cc_upstream.dart';
import 'package:commandcode_server/core/key_pool.dart';
import 'package:commandcode_server/core/log_store.dart';
import 'package:commandcode_server/core/proxy_server.dart';

Future<void> main(List<String> args) async {
  final opts = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a.startsWith('--') && i + 1 < args.length) {
      opts[a.substring(2)] = args[i + 1];
      i++;
    }
  }

  final log = LogStore();
  final pool = KeyPool();

  final envKeys = Platform.environment['CC_KEYS'] ?? '';
  final rawKeys = <String>[
    ...(opts['keys'] ?? '').split(RegExp(r'[,\s]+')),
    ...envKeys.split(RegExp(r'[,\s]+')),
  ].where((k) => k.isNotEmpty).toList();
  for (final k in rawKeys) {
    if (KeyPool.isPlausibleKey(k)) {
      pool.add(KeyInfo(k, source: 'cli'));
    } else {
      log.warn('跳过非法 Key(须以 user_ 开头): $k');
    }
  }
  if (pool.keys.isEmpty) {
    log.error('没有可用 Key:用 --keys user_xxx 或环境变量 CC_KEYS 传入');
    exit(64);
  }
  log.success('已加载 ${pool.length} 个 Key');

  final device = DeviceProfile(projectDir: opts['device-project-dir']);
  final upstream = CcUpstream(
    pool: pool,
    device: device,
    maxAttempts: int.tryParse(opts['max-attempts'] ?? '') ?? 10,
    retryInterval: Duration(
      seconds: int.tryParse(opts['retry-interval'] ?? '') ?? 1,
    ),
    switchKeyOnRetry: (opts['switch-key'] ?? 'true') != 'false',
    maxInFlightPerKey: int.tryParse(opts['per-key'] ?? '') ?? 1,
    fingerprintSalt: opts['fingerprint-salt'] ?? '',
    cliMode: opts['cli-mode'] ?? CcDefaults.cliMode,
    cliSessionMode: opts['cli-session-mode'] ?? CcDefaults.cliSessionMode,
    zdr: (opts['zdr'] ?? 'false') == 'true',
    upstreamProxy: opts['upstream-proxy'] ?? '',
    onAttempt: (attempt, max, msg) => log.info('重试 $attempt/$max: $msg'),
  );
  upstream.configureClient();

  final server = ProxyServer(
    host: opts['host'] ?? '127.0.0.1',
    port: int.tryParse(opts['port'] ?? '') ?? 8001,
    apiKey: opts['api-key'] ?? 'sk-cc-local',
    pool: pool,
    upstream: upstream,
    log: log,
    device: device,
    maxConcurrentRequests: int.tryParse(opts['concurrency'] ?? '') ?? 64,
    streamIdleTimeout: Duration(
      seconds: int.tryParse(opts['stream-idle'] ?? '') ?? 30,
    ),
    nonStreamIdleTimeout: Duration(
      seconds: int.tryParse(opts['nonstream-idle'] ?? '') ?? 90,
    ),
    modelsProvider: () async {
      final key = pool.keys.isNotEmpty ? pool.keys.first.key : null;
      return upstream.fetchModels(key);
    },
  );

  await server.start();
  log.info('客户端接入: ${server.address}  固定 Key: ${server.apiKey}');
  log.info('协议版本 ${CcDefaults.protocolVersion}(npm 有更新只告警,不自动改)');
  unawaited(upstream.checkProtocolDrift((level, msg) {
    if (level == 'warn') {
      log.warn(msg);
    } else {
      log.info(msg);
    }
  }));

  // 优雅退出
  ProcessSignal.sigterm.watch().listen((_) async {
    log.info('收到 SIGTERM,停止服务');
    await server.stop();
    upstream.close();
    exit(0);
  });
  ProcessSignal.sigint.watch().listen((_) async {
    log.info('收到 SIGINT,停止服务');
    await server.stop();
    upstream.close();
    exit(0);
  });
}