import 'dart:io';

/// 应用私有数据目录 (~/.commandcode_server)，配置 / 日志 / 模型缓存都放在这里。
/// Key 由界面录入并持久化在本机 config.json,不会离开你的机器。
class AppPaths {
  AppPaths._();

  static String get _home {
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.current.path;
    return home;
  }

  static String get homeDir => _home;

  /// 数据根目录
  static final String dataDir = '$_home/.commandcode_server';

  /// 配置文件
  static final String configFile = '$dataDir/config.json';

  /// 日志文件
  static final String logFile = '$dataDir/proxy.log';

  /// 模型缓存
  static final String modelsCacheFile = '$dataDir/models_cache.json';

  static Future<void> ensureDataDirs() async {
    try {
      final dir = Directory(dataDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
    } catch (_) {
      // 只读文件系统等场景下忽略,功能降级为内存日志
    }
  }

  /// 按平台打开目录,供界面"打开目录"按钮使用。
  static Future<bool> openDir(String path) async {
    if (!await Directory(path).exists()) return false;
    try {
      if (Platform.isMacOS) {
        await Process.start('open', [path], mode: ProcessStartMode.detached);
      } else if (Platform.isWindows) {
        await Process.start('explorer', [
          path,
        ], mode: ProcessStartMode.detached);
      } else {
        await Process.start('xdg-open', [
          path,
        ], mode: ProcessStartMode.detached);
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}