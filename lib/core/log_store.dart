import 'dart:async';
import 'dart:io';

import 'app_paths.dart';

enum LogLevel { info, warn, error, success }

class LogEntry {
  LogEntry(this.time, this.level, this.message);

  final DateTime time;
  final LogLevel level;
  final String message;

  String get timeText =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}';

  String get levelText => switch (level) {
    LogLevel.info => 'INFO',
    LogLevel.warn => 'WARN',
    LogLevel.error => 'ERROR',
    LogLevel.success => 'OK',
  };
}

/// 内存日志 + 追加写文件(best effort),上限 1000 条。
class LogStore {
  LogStore({this.maxEntries = 1000});

  final int maxEntries;
  final List<LogEntry> entries = [];
  final _controller = StreamController<LogEntry>.broadcast();
  bool _fileReady = false;
  bool _fileBroken = false;

  Stream<LogEntry> get stream => _controller.stream;

  void add(String message, {LogLevel level = LogLevel.info}) {
    final entry = LogEntry(DateTime.now(), level, message);
    entries.add(entry);
    if (entries.length > maxEntries) {
      entries.removeRange(0, entries.length - maxEntries);
    }
    _controller.add(entry);
    // 微任务异步打印:stdout 是慢管道时,同步 print 会阻塞请求线程
    scheduleMicrotask(() {
      // ignore: avoid_print
      print('${entry.timeText} [${entry.levelText}] ${entry.message}');
    });
    _appendFile(entry);
  }

  void info(String m) => add(m, level: LogLevel.info);
  void warn(String m) => add(m, level: LogLevel.warn);
  void error(String m) => add(m, level: LogLevel.error);
  void success(String m) => add(m, level: LogLevel.success);

  void clear() => entries.clear();

  // 文件写必须串行:并发 writeAsString(append) 会互相覆盖/截断——
  // 主流程与审计/保活并发写日志时曾吞掉整条 WARN 行、留下半行残片。
  Future<void> _fileQueue = Future<void>.value();

  void _appendFile(LogEntry e) {
    if (_fileBroken) return;
    _fileQueue = _fileQueue
        .then((_) => _writeLogEntry(e))
        .catchError((_) {});
  }

  Future<void> _writeLogEntry(LogEntry e) async {
    if (_fileBroken) return;
    if (!_fileReady) {
      _fileReady = true;
      await AppPaths.ensureDataDirs();
    }
    try {
      final file = File(AppPaths.logFile);
      await file.writeAsString(
        '${e.time.toIso8601String()} [${e.levelText}] ${e.message}\n',
        mode: FileMode.append,
      );
    } catch (err) {
      // 文件不可写:只提示一次,后续降级为内存 + 控制台,不再静默
      _fileBroken = true;
      // ignore: avoid_print
      print('日志文件写入失败(${AppPaths.logFile}): $err — 已降级为仅控制台输出');
    }
  }

  Future<void> dispose() async {
    // 收尾前排空在途写入,避免退出时丢最后几条日志。
    await _fileQueue;
    await _controller.close();
  }
}