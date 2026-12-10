import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 设备指纹:形态与哈希逐字对齐官方 CLI(command-code@1.53.1,1.54.0 复核未变)。
///
/// 唯一区别是「信号值」:CLI 读真实机器(注册表 / ioreg / machine-id、网卡 MAC、
/// os.userInfo、git config),这里按 apiKey 确定性地伪造一组逼真值。
/// 指纹必须由 apiKey 派生而不是随机:它代表「这个账号对应的那台设备」—— 重启、
/// 多实例、session 过期重建后,上游都应看到同一台设备,换指纹本身就是可疑信号。
/// 也不能退化成「按 key 取哈希桶选设备」:桶方案熵上限就是桶大小,多 key 必然
/// 碰撞,而上游 device_fingerprints 表对 (userId, thumbmark) 建了唯一索引。
class CcFingerprint {
  CcFingerprint._();

  // CPU 型号与核数对应表(仅 Windows x64)。
  // ⚠️ components.cpuCount 必须是 threads(逻辑处理器数),对齐 CLI 的 os.cpus().length。
  static const List<Map<String, Object>> cpus = [
    {'model': '12th Gen Intel(R) Core(TM) i7-12650H', 'cores': 10, 'threads': 16},
    {'model': '12th Gen Intel(R) Core(TM) i5-12400F', 'cores': 6, 'threads': 12},
    {'model': '13th Gen Intel(R) Core(TM) i9-12900K', 'cores': 16, 'threads': 24},
    {'model': '13th Gen Intel(R) Core(TM) i7-13700K', 'cores': 16, 'threads': 24},
    {'model': '13th Gen Intel(R) Core(TM) i5-13600K', 'cores': 14, 'threads': 20},
    {'model': '13th Gen Intel(R) Core(TM) i9-13900K', 'cores': 24, 'threads': 32},
    {'model': 'Intel(R) Core(TM) Ultra 7 155H', 'cores': 16, 'threads': 22},
    {'model': 'Intel(R) Core(TM) Ultra 9 285H', 'cores': 16, 'threads': 16},
    {'model': 'Intel(R) Core(TM) i9-14900K', 'cores': 24, 'threads': 32},
    {'model': 'Intel(R) Core(TM) i7-14700K', 'cores': 20, 'threads': 28},
    {'model': 'AMD Ryzen 7 7800X3D', 'cores': 8, 'threads': 16},
    {'model': 'AMD Ryzen 9 7950X', 'cores': 16, 'threads': 32},
    {'model': 'AMD Ryzen 5 7600', 'cores': 6, 'threads': 12},
    {'model': 'AMD Ryzen 9 7900X', 'cores': 12, 'threads': 24},
    {'model': 'AMD Ryzen 7 5800X3D', 'cores': 8, 'threads': 16},
  ];

  static const List<int> mems = [8, 16, 24, 32, 48, 64];

  static const List<String> tzs = [
    'America/New_York', 'America/Chicago', 'America/Los_Angeles', 'America/Toronto',
    'Europe/London', 'Europe/Berlin', 'Europe/Paris', 'Europe/Moscow',
    'Asia/Shanghai', 'Asia/Tokyo', 'Asia/Singapore', 'Asia/Seoul', 'Asia/Hong_Kong',
    'Australia/Sydney', 'Pacific/Auckland',
  ];

  static const List<int> macCountRange = [2, 3, 4, 5]; // 2~5 个 MAC

  static const List<String> osUsers = [
    'dev', 'user', 'admin', 'coder', 'engineer', 'work',
  ];

  static const List<String> mailDomains = [
    'gmail.com', 'outlook.com', 'qq.com', '163.com',
  ];

  /// CLI 的根盐(buildMachineFingerprint 常量 sb)。
  static const String fpSalt = 'command-code:device-fingerprint:v1';

  /// 设备档案:指纹 / config.environment / config.workingDir / x-project-slug /
  /// lifecycle.os 共用同一份,避免自相矛盾,也不把宿主机真实信息交给上游。
  static const String platform = 'win32';
  static const String arch = 'x64';
  static const String osRelease = '10.0.22631';
  static const bool isContainer = false;

  /// 伪造的项目目录:与 x-project-slug 同源(slug = slugify(workingDir))。
  static String defaultProjectDir = r'C:\Users\dev\projects\app';

  /// 伪造信号的派生源。salt 可成批更换所有 key 的设备身份(真实 key 动不了,
  /// 这是逃生口);哈希阶段用 CLI 的固定盐 fpSalt,salt 只影响「伪造出哪台机器」。
  static List<int> fpDigest(String apiKey, String field, String salt) {
    final h = sha256.convert(utf8.encode('$salt\u0000$apiKey\u0000$field'));
    return h.bytes;
  }

  /// 从候选池确定性地挑一项:打分取最大(Buffer.compare 语义)。
  /// 以后往池里加候选只影响「新候选恰好胜出」的那部分 key。
  static int fpPickIndex(
    String apiKey,
    String field,
    List<String> labels,
    String salt,
  ) {
    var bestIdx = 0;
    List<int>? bestScore;
    for (var i = 0; i < labels.length; i++) {
      final score = fpDigest(apiKey, '$field\u0000${labels[i]}', salt);
      if (bestScore == null || _bytesGreater(score, bestScore)) {
        bestScore = score;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  static bool _bytesGreater(List<int> a, List<int> b) {
    final n = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < n; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return a.length > b.length;
  }

  /// CLI 的 hashSignal:sha256(FP_SALT + "\0" + value.toLowerCase())。
  /// 空值返回 null(JSON 里被丢掉)。
  static String? fingerprintHash(String? value) {
    final v = (value ?? '').trim();
    if (v.isEmpty) return null;
    return sha256.convert(utf8.encode('$fpSalt\u0000${v.toLowerCase()}')).toString();
  }

  static String _hex(List<int> bytes, int count) {
    final sb = StringBuffer();
    for (var i = 0; i < count && i < bytes.length; i++) {
      sb.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// 生成某 key 的设备档案(与 proxy.mjs 的 generateFingerprint 逐字段对齐)。
  static Map<String, dynamic> generate(String apiKey, {String salt = ''}) {
    final cpu = cpus[fpPickIndex(apiKey, 'cpu', cpus.map((c) => '${c['model']}|${c['cores']}').toList(), salt)];
    final memGiB = mems[fpPickIndex(apiKey, 'mem', mems.map((e) => '$e').toList(), salt)];
    final tz = tzs[fpPickIndex(apiKey, 'timezone', tzs, salt)];
    final macCount = macCountRange[fpPickIndex(apiKey, 'macCount', macCountRange.map((e) => '$e').toList(), salt)];
    final osUser = osUsers[fpPickIndex(apiKey, 'osUser', osUsers, salt)];
    final mailDomain = mailDomains[fpPickIndex(apiKey, 'mailDomain', mailDomains, salt)];

    // Windows MachineGuid 形状:8-4-4-4-12
    final mid = _hex(fpDigest(apiKey, 'machineId', salt), 16);
    final machineId = '${mid.substring(0, 8)}-${mid.substring(8, 12)}-${mid.substring(12, 16)}-${mid.substring(16, 20)}-${mid.substring(20, 32)}';

    final macs = <String>[];
    for (var i = 0; i < macCount; i++) {
      final b = fpDigest(apiKey, 'mac$i', salt);
      final bytes = b.sublist(0, 6);
      macs.add(bytes.map((x) => x.toRadixString(16).padLeft(2, '0')).join(':'));
    }
    macs.sort(); // CLI 对 MAC 去重后排序

    final hostname = 'DESKTOP-${_hex(fpDigest(apiKey, 'hostname', salt), 4).toUpperCase()}';
    final gitEmail = '$osUser.${_hex(fpDigest(apiKey, 'gitEmail', salt), 3)}@$mailDomain';

    final machineIdHash = fingerprintHash(machineId);
    final macHashes = macs.map(fingerprintHash).whereType<String>().toList();
    final osUserHash = fingerprintHash(osUser);
    final hostnameHash = fingerprintHash(hostname);
    final gitEmailHash = fingerprintHash(gitEmail);

    // CLI 的 thumbmark:主盐 + "\0machine\0" + join([machineId, macs.join(",")])
    final thumbSeedParts = <String>[];
    thumbSeedParts.addAll([machineId.trim()]);
    thumbSeedParts.add(macs.join(','));
    // machineId 非空时不再拼 hostname / cpuModel(与 proxy.mjs 的 filter(Boolean) 等价)
    final thumbSeed = thumbSeedParts.where((s) => s.isNotEmpty).join('|');
    final thumbmark = sha256
        .convert(utf8.encode('$fpSalt\u0000machine\u0000${thumbSeed.isEmpty ? 'unknown' : thumbSeed}'))
        .toString();

    return {
      'thumbmark': thumbmark,
      'components': {
        'machineIdHash': machineIdHash,
        'macHashes': macHashes,
        'osUserHash': osUserHash,
        'hostnameHash': hostnameHash,
        'gitEmailHash': gitEmailHash,
        'platform': platform,
        'arch': arch,
        'osRelease': osRelease,
        'cpuModel': cpu['model'],
        'cpuCount': cpu['threads'], // 逻辑处理器数
        'memGiB': memGiB,
        'isContainer': isContainer,
        'timezone': tz,
        'runtime': 'cli',
        'collectorVersion': 1,
      },
    };
  }
}