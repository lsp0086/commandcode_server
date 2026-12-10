import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// 分区卡片:标题 + 说明 + 右侧操作 + 内容。
class SectionCard extends StatelessWidget {
  const SectionCard({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
    required this.child,
    this.padding = const EdgeInsets.all(AppTheme.s16),
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(AppTheme.r14),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppTheme.s16,
              AppTheme.s16,
              AppTheme.s12,
              AppTheme.s8,
            ),
            child: Row(
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(width: AppTheme.s8),
                  Expanded(
                    child: Text(
                      subtitle!,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondary,
                      ),
                    ),
                  ),
                ],
                ?trailing,
              ],
            ),
          ),
          Padding(padding: padding, child: child),
        ],
      ),
    );
  }
}

/// 统计磁贴。
class StatTile extends StatelessWidget {
  const StatTile({
    super.key,
    required this.label,
    required this.value,
    this.color = AppTheme.textPrimary,
    this.icon,
  });

  final String label;
  final String value;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 168,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(AppTheme.r14),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: AppTheme.textSecondary),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppTheme.textSecondary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            value,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// 状态徽标(小圆角)。
class Pill extends StatelessWidget {
  const Pill(this.text, {super.key, this.color = AppTheme.textSecondary});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// 状态点 + 文案(用于 Key 池行)。
class StatusDot extends StatelessWidget {
  const StatusDot({super.key, required this.color, required this.label});

  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(color: color, fontSize: 12)),
      ],
    );
  }
}

/// 等宽文本 + 复制按钮。
class MonoValue extends StatelessWidget {
  const MonoValue(this.text, {super.key, this.fontSize = 12});

  final String text;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: SelectableText(
            text,
            style: TextStyle(
              fontFamily: AppTheme.mono,
              fontSize: fontSize,
              color: AppTheme.textPrimary,
            ),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.copy, size: 15),
          color: AppTheme.textSecondary,
          splashRadius: 18,
          tooltip: '复制',
          onPressed: () => Clipboard.setData(ClipboardData(text: text)),
        ),
      ],
    );
  }
}

/// 代码块(暗底等宽)。
class CodeBlock extends StatelessWidget {
  const CodeBlock(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppTheme.s12),
      decoration: BoxDecoration(
        color: AppTheme.bg,
        borderRadius: BorderRadius.circular(AppTheme.r10),
        border: Border.all(color: AppTheme.border),
      ),
      child: SelectableText(
        text,
        style: const TextStyle(
          fontFamily: AppTheme.mono,
          fontSize: 11.5,
          height: 1.5,
          color: AppTheme.textSecondary,
        ),
      ),
    );
  }
}

/// 可搜索的模型选择器。
/// 说明:DropdownMenu 的内置菜单在长列表下会反复回跳(循环滚动),
/// 且不支持搜索;这里改为点击后弹出「搜索对话框」,自行控制菜单,
/// 既消除弹跳,也支持关键字过滤和自定义 id 输入。
class ModelPicker extends StatelessWidget {
  const ModelPicker({
    super.key,
    required this.label,
    required this.models,
    required this.value,
    required this.onChanged,
    this.hint = '点击选择模型',
    this.emptyHint = '模型列表为空 — 先在「模型列表」里点「拉取模型」',
    this.allowCustom = true,
  });

  /// 字段左侧小标签,如「真实模型」「目标 A」。
  final String label;
  final List<String> models;
  final String? value;
  final ValueChanged<String?> onChanged;
  final String hint;
  final String emptyHint;

  /// 允许手动输入列表里不存在的模型 id。
  final bool allowCustom;

  Future<void> _open(BuildContext context) async {
    final picked = await showDialog<String>(
      context: context,
      builder: (_) => _ModelSearchDialog(
        label: label,
        models: models,
        currentValue: value,
        emptyHint: emptyHint,
        allowCustom: allowCustom,
      ),
    );
    if (picked != null && picked.isNotEmpty) onChanged(picked);
  }

  @override
  Widget build(BuildContext context) {
    final hasValue = value != null && value!.isNotEmpty;
    return InkWell(
      onTap: () => _open(context),
      borderRadius: BorderRadius.circular(AppTheme.r10),
      child: Container(
        height: 42,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: AppTheme.surfaceAlt,
          borderRadius: BorderRadius.circular(AppTheme.r10),
          border: Border.all(color: AppTheme.border),
        ),
        child: Row(
          children: [
            Text(
              label,
              style: const TextStyle(
                fontSize: 11,
                color: AppTheme.textSecondary,
              ),
            ),
            const SizedBox(width: AppTheme.s8),
            Expanded(
              child: Text(
                hasValue ? value! : hint,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: AppTheme.mono,
                  fontSize: 12,
                  color: hasValue ? AppTheme.textPrimary : AppTheme.textMuted,
                ),
              ),
            ),
            const Icon(
              Icons.arrow_drop_down,
              size: 18,
              color: AppTheme.textSecondary,
            ),
          ],
        ),
      ),
    );
  }
}

class _ModelSearchDialog extends StatefulWidget {
  const _ModelSearchDialog({
    required this.label,
    required this.models,
    required this.currentValue,
    required this.emptyHint,
    required this.allowCustom,
  });

  final String label;
  final List<String> models;
  final String? currentValue;
  final String emptyHint;
  final bool allowCustom;

  @override
  State<_ModelSearchDialog> createState() => _ModelSearchDialogState();
}

class _ModelSearchDialogState extends State<_ModelSearchDialog> {
  final _queryController = TextEditingController();

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  void _submitFirst(List<String> filtered, bool showCustom) {
    if (filtered.isNotEmpty) {
      Navigator.pop(context, filtered.first);
    } else if (showCustom) {
      Navigator.pop(context, _queryController.text.trim());
    }
  }

  @override
  Widget build(BuildContext context) {
    final query = _queryController.text.trim();
    final ql = query.toLowerCase();
    final filtered = ql.isEmpty
        ? widget.models
        : widget.models.where((m) => m.toLowerCase().contains(ql)).toList();
    final exactHit = widget.models.any((m) => m.toLowerCase() == ql);
    final showCustom = widget.allowCustom && query.isNotEmpty && !exactHit;

    return Dialog(
      backgroundColor: AppTheme.surface,
      insetPadding: const EdgeInsets.all(AppTheme.s20),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.r14),
        side: const BorderSide(color: AppTheme.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 520),
        child: Padding(
          padding: const EdgeInsets.all(AppTheme.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '选择${widget.label}',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Text(
                    '${filtered.length}/${widget.models.length}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppTheme.textMuted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppTheme.s12),
              TextField(
                controller: _queryController,
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: '搜索模型 id …',
                  prefixIcon: Icon(Icons.search, size: 16),
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submitFirst(filtered, showCustom),
              ),
              const SizedBox(height: AppTheme.s12),
              if (widget.models.isEmpty)
                EmptyState(widget.emptyHint)
              else ...[
                if (showCustom)
                  _optionTile(
                    '使用自定义 "$query"',
                    icon: Icons.add,
                    onTap: () => Navigator.pop(context, query),
                  ),
                if (filtered.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Center(
                      child: Text(
                        '没有匹配的模型',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppTheme.textMuted,
                        ),
                      ),
                    ),
                  ),
                Flexible(
                  child: ListView.builder(
                    itemCount: filtered.length,
                    itemBuilder: (_, i) => _optionTile(
                      filtered[i],
                      mono: true,
                      selected: filtered[i] == widget.currentValue,
                      onTap: () => Navigator.pop(context, filtered[i]),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _optionTile(
    String title, {
    bool mono = false,
    bool selected = false,
    IconData icon = Icons.circle_outlined,
    required VoidCallback onTap,
  }) {
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      selected: selected,
      selectedTileColor: AppTheme.accentSoft,
      leading: Icon(
        selected ? Icons.check_circle : icon,
        size: 16,
        color: selected ? AppTheme.accent : AppTheme.textMuted,
      ),
      title: Text(
        title,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontFamily: mono ? AppTheme.mono : null,
          fontSize: 12,
          color: AppTheme.textPrimary,
        ),
      ),
      onTap: onTap,
    );
  }
}

/// 空状态提示。
class EmptyState extends StatelessWidget {
  const EmptyState(this.text, {super.key, this.icon = Icons.inbox_outlined});

  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 36, color: AppTheme.textMuted),
            const SizedBox(height: AppTheme.s12),
            Text(
              text,
              textAlign: TextAlign.center,
              style: const TextStyle(color: AppTheme.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}