import 'package:flutter/material.dart';

import '../../core/log_store.dart';
import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

/// 日志页:实时运行日志(内存环 + 落盘 ~/.commandcode_server/proxy.log)。
/// UI 定时器每秒 notifyListeners,新日志 1s 内上屏。
class LogsPage extends StatelessWidget {
  const LogsPage({super.key, required this.controller});

  final AppController controller;

  static Color _colorFor(LogLevel level) => switch (level) {
    LogLevel.info => AppTheme.textSecondary,
    LogLevel.warn => AppTheme.warn,
    LogLevel.error => AppTheme.danger,
    LogLevel.success => AppTheme.ok,
  };

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final entries = controller.log.entries.reversed.toList();
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppTheme.s20,
                vertical: AppTheme.s8,
              ),
              child: Row(
                children: [
                  Text(
                    '${entries.length} 条',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  OutlinedButton.icon(
                    onPressed: controller.log.clear,
                    icon: const Icon(Icons.delete_outline, size: 15),
                    label: const Text('清空'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: entries.isEmpty
                  ? const EmptyState('暂无日志', icon: Icons.article_outlined)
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