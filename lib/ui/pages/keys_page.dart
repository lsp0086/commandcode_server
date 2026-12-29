import 'package:flutter/material.dart';

import '../../core/key_pool.dart';
import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

/// 密钥页:肉眼可见的 Key 录入框 + Key 池状态(冷却倒计时 / 成功 / 429 计数)。
class KeysPage extends StatefulWidget {
  const KeysPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<KeysPage> createState() => _KeysPageState();
}

class _KeysPageState extends State<KeysPage> {
  final _textController = TextEditingController();
  String? _hint;

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final text = _textController.text.trim();
    if (text.isEmpty) return;
    final result = await widget.controller.addKeysFromText(text);
    if (result.invalid.isNotEmpty) {
      setState(() {
        _hint = '已添加 ${result.added} 个;跳过 ${result.skipped} 行'
            '(CC Key 须以 user_ 开头,例如:${result.invalid.first})';
      });
      return;
    }
    setState(() => _hint = '已添加 ${result.added} 个 Key');
    _textController.clear();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        return ListView(
          padding: const EdgeInsets.all(AppTheme.s20),
          children: [
            SectionCard(
              title: '录入 Command Code Key',
              subtitle: '每行一个,须以 user_ 开头;# 开头为注释',
              trailing: TextButton.icon(
                onPressed: c.clearKeys,
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text('清空'),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: _textController,
                    maxLines: 6,
                    style: const TextStyle(
                      fontFamily: AppTheme.mono,
                      fontSize: 12,
                    ),
                    decoration: const InputDecoration(
                      hintText: 'user_xxxxxxxxxxxxxxxx\nuser_yyyyyyyyyyyyyyyy',
                    ),
                  ),
                  const SizedBox(height: AppTheme.s12),
                  Row(
                    children: [
                      FilledButton.icon(
                        onPressed: _add,
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('添加到 Key 池'),
                      ),
                      const SizedBox(width: AppTheme.s12),
                      if (_hint != null)
                        Expanded(
                          child: Text(
                            _hint!,
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppTheme.textSecondary,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppTheme.s16),
            SectionCard(
              title: 'Key 池',
              subtitle: '429 按 CC 窗口冷却(5 小时 / daily 1 天 / weekly 7 天,'
                  '优先取上游 rateLimit.reset,最长 7 天;只挡付费模型,不牵连免费模型)'
                  '/ 401·403 冷却 10 分钟 / 额度类 400 冷却 30 分钟;'
                  '仅 1 个 Key 时 429 直接失败',
              trailing: TextButton.icon(
                onPressed: c.pool.blockedCount > 0 ||
                        c.pool.keys.any((k) => k.rateLimited > 0)
                    ? c.resetRateLimits
                    : null,
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('重置 429 记录'),
              ),
              child: c.pool.keys.isEmpty
                  ? const EmptyState('还没有录入 Key — 在上方输入框粘贴 user_ 开头的 Key')
                  : Column(
                      children: [
                        for (final k in c.pool.keys) _KeyRow(
                          key: ValueKey(k.key),
                          info: k,
                          single: c.pool.isSingleKey,
                          onRemove: () => c.removeKey(k.key),
                        ),
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _KeyRow extends StatelessWidget {
  const _KeyRow({
    super.key,
    required this.info,
    required this.single,
    required this.onRemove,
  });

  final KeyInfo info;
  final bool single;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final blocked = info.isBlocked;
    final color = blocked ? AppTheme.warn : AppTheme.ok;
    final status = blocked
        ? '冷却 ${_formatCooldown(info.cooldownSeconds)}'
        : info.inFlight > 0
            ? '在途 ${info.inFlight}'
            : '空闲';
    return Container(
      margin: const EdgeInsets.only(bottom: AppTheme.s8),
      padding: const EdgeInsets.symmetric(
        horizontal: AppTheme.s12,
        vertical: 10,
      ),
      decoration: BoxDecoration(
        color: AppTheme.surfaceAlt,
        borderRadius: BorderRadius.circular(AppTheme.r10),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(
        children: [
          StatusDot(color: color, label: status),
          const SizedBox(width: AppTheme.s12),
          Text(
            info.masked,
            style: const TextStyle(
              fontFamily: AppTheme.mono,
              fontSize: 12,
            ),
          ),
          if (single) ...[
            const SizedBox(width: AppTheme.s8),
            const Pill('单 Key · 429 直失败', color: AppTheme.warn),
          ],
          const Spacer(),
          _Counter('OK', info.ok, AppTheme.ok),
          const SizedBox(width: AppTheme.s12),
          _Counter('429', info.rateLimited, AppTheme.warn),
          const SizedBox(width: AppTheme.s12),
          _Counter('401', info.authError, AppTheme.danger),
          const SizedBox(width: AppTheme.s12),
          _Counter('ERR', info.otherError, AppTheme.danger),
          const SizedBox(width: AppTheme.s12),
          IconButton(
            icon: const Icon(Icons.close, size: 15),
            color: AppTheme.textSecondary,
            splashRadius: 16,
            tooltip: '移除',
            onPressed: onRemove,
          ),
        ],
      ),
    );
  }
}

/// 冷却秒数 → 人类可读(5 小时级冷却用秒展示不直观)。
String _formatCooldown(int seconds) {
  if (seconds >= 3600) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    return m > 0 ? '${h}h${m}m' : '${h}h';
  }
  if (seconds >= 60) {
    final m = seconds ~/ 60;
    final s = seconds % 60;
    return s > 0 ? '${m}m${s}s' : '${m}m';
  }
  return '${seconds}s';
}

class _Counter extends StatelessWidget {
  const _Counter(this.label, this.value, this.color);

  final String label;
  final int value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 10, color: AppTheme.textMuted),
        ),
        const SizedBox(width: 3),
        Text(
          '$value',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: value > 0 ? color : AppTheme.textMuted,
          ),
        ),
      ],
    );
  }
}