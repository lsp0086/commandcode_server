import 'package:flutter/material.dart';

import '../../core/log_store.dart';
import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

/// 日志页:实时运行日志(内存环 + 落盘 ~/.commandcode_server/proxy.log)。
/// UI 定时器每秒 notifyListeners,新日志 1s 内上屏。
/// 支持按级别筛选 + 关键字搜索(不区分大小写,匹配内容/级别/时间)。
class LogsPage extends StatefulWidget {
  const LogsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  final _queryController = TextEditingController();
  String _query = '';
  final Set<LogLevel> _levels = Set.of(LogLevel.values);

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  static Color _colorFor(LogLevel level) => switch (level) {
    LogLevel.info => AppTheme.textSecondary,
    LogLevel.warn => AppTheme.warn,
    LogLevel.error => AppTheme.danger,
    LogLevel.success => AppTheme.ok,
  };

  bool get _hasFilter =>
      _query.isNotEmpty || _levels.length != LogLevel.values.length;

  void _resetFilter() {
    _queryController.clear();
    setState(() {
      _query = '';
      _levels.addAll(LogLevel.values);
    });
  }

  List<LogEntry> _applyFilter(List<LogEntry> entries) {
    final ql = _query.toLowerCase();
    return entries.where((e) {
      if (!_levels.contains(e.level)) return false;
      if (ql.isEmpty) return true;
      return e.message.toLowerCase().contains(ql) ||
          e.levelText.toLowerCase().contains(ql) ||
          e.timeText.contains(ql);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final all = widget.controller.log.entries.reversed.toList();
        final entries = _applyFilter(all);
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppTheme.s20,
                AppTheme.s8,
                AppTheme.s20,
                AppTheme.s8,
              ),
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _queryController,
                          decoration: InputDecoration(
                            hintText: '搜索日志 …',
                            prefixIcon: const Icon(Icons.search, size: 16),
                            suffixIcon: _query.isEmpty
                                ? null
                                : IconButton(
                                    icon: const Icon(Icons.close, size: 15),
                                    tooltip: '清除搜索',
                                    onPressed: () {
                                      _queryController.clear();
                                      setState(() => _query = '');
                                    },
                                  ),
                          ),
                          onChanged: (v) =>
                              setState(() => _query = v.trim()),
                        ),
                      ),
                      const SizedBox(width: AppTheme.s8),
                      OutlinedButton.icon(
                        onPressed: widget.controller.log.clear,
                        icon: const Icon(Icons.delete_outline, size: 15),
                        label: const Text('清空'),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s8),
                  Row(
                    children: [
                      for (final level in LogLevel.values)
                        Padding(
                          padding: const EdgeInsets.only(right: AppTheme.s8),
                          child: FilterChip(
                            label: Text(
                              LogEntry(
                                DateTime.now(),
                                level,
                                '',
                              ).levelText,
                              style: const TextStyle(fontSize: 11),
                            ),
                            selected: _levels.contains(level),
                            onSelected: (selected) {
                              setState(() {
                                if (selected) {
                                  _levels.add(level);
                                } else {
                                  _levels.remove(level);
                                }
                              });
                            },
                          ),
                        ),
                      const Spacer(),
                      Text(
                        _hasFilter
                            ? '${entries.length}/${all.length} 条'
                            : '${all.length} 条',
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.textSecondary,
                        ),
                      ),
                      if (_hasFilter)
                        TextButton(
                          onPressed: _resetFilter,
                          child: const Text('重置筛选'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: all.isEmpty
                  ? const EmptyState('暂无日志', icon: Icons.article_outlined)
                  : entries.isEmpty
                  ? const EmptyState(
                      '没有匹配的日志 — 换个关键字或重置筛选',
                      icon: Icons.search_off_outlined,
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.all(AppTheme.s16),
                      itemCount: entries.length,
                      itemBuilder: (context, i) {
                        final e = entries[i];
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                e.timeText,
                                style: const TextStyle(
                                  fontFamily: AppTheme.mono,
                                  fontSize: 11,
                                  color: AppTheme.textMuted,
                                ),
                              ),
                              const SizedBox(width: AppTheme.s8),
                              SizedBox(
                                width: 44,
                                child: Text(
                                  e.levelText,
                                  style: TextStyle(
                                    fontFamily: AppTheme.mono,
                                    fontSize: 11,
                                    color: _colorFor(e.level),
                                  ),
                                ),
                              ),
                              const SizedBox(width: AppTheme.s8),
                              Expanded(
                                child: SelectableText(
                                  e.message,
                                  style: const TextStyle(
                                    fontFamily: AppTheme.mono,
                                    fontSize: 11,
                                    height: 1.45,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }
}
