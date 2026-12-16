import 'package:flutter/material.dart';

import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

/// 模型页:拉取模型列表、Switch 模型(一个别名在两个目标间切换)、
/// 别名表(任意 别名 → 真实模型,客户端固定填别名即可在程序里换模型)。
class ModelsPage extends StatefulWidget {
  const ModelsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<ModelsPage> createState() => _ModelsPageState();
}

class _ModelsPageState extends State<ModelsPage> {
  String _query = '';
  final _aliasController = TextEditingController();
  String? _aliasTarget;

  @override
  void dispose() {
    _aliasController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final filtered = c.models
            .where((m) => m.id.toLowerCase().contains(_query.toLowerCase()))
            .toList();
        final switchOpts = c.config.optionsOf(c.config.switchAlias);
        final switchActive = c.config.activeIndexOf(c.config.switchAlias);
        return ListView(
          padding: const EdgeInsets.all(AppTheme.s20),
          children: [
            // Switch 模型
            SectionCard(
              title: 'Switch 模型',
              subtitle: '客户端固定填别名,拨动开关即在两个目标间切换',
              trailing: FilledButton.icon(
                onPressed: c.flipSwitch,
                icon: const Icon(Icons.swap_horiz, size: 16),
                label: Text(
                  c.config.isSwitchable(c.config.switchAlias)
                      ? '切换到 ${switchOpts[(switchActive + 1) % switchOpts.length]}'
                      : '切换',
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text('别名', style: TextStyle(fontSize: 12)),
                      const SizedBox(width: AppTheme.s8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: AppTheme.surfaceAlt,
                          borderRadius: BorderRadius.circular(AppTheme.r10),
                          border: Border.all(color: AppTheme.border),
                        ),
                        child: Text(
                          c.config.switchAlias,
                          style: const TextStyle(
                            fontFamily: AppTheme.mono,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const SizedBox(width: AppTheme.s16),
                      const Text('当前指向', style: TextStyle(fontSize: 12)),
                      const SizedBox(width: AppTheme.s8),
                      Expanded(
                        child: Text(
                          c.config.switchTarget.isEmpty
                              ? '(未设置)'
                              : c.config.switchTarget,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: AppTheme.mono,
                            fontSize: 12,
                            color: AppTheme.accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s12),
                  Row(
                    children: [
                      for (var i = 0; i < switchOpts.length; i++)
                        Padding(
                          padding: const EdgeInsets.only(right: AppTheme.s8),
                          child: ChoiceChip(
                            label: Text(
                              '${i == 0 ? 'A' : 'B'}: ${switchOpts[i]}',
                              style: const TextStyle(fontSize: 12),
                            ),
                            selected: switchActive == i,
                            onSelected: (_) => c.setSwitchOptions(
                              c.config.switchAlias,
                              switchOpts,
                              i,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s4),
                  const Text(
                    'A / B 两个下拉框各选一个真实模型(可搜索);'
                    '客户端把 model 固定填成上面的别名,点「切换」即在 A / B 间翻转。',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textMuted,
                    ),
                  ),
                  const SizedBox(height: AppTheme.s4),
                  // 标注:429 自动换模型仅对 CommandFree 生效(逻辑见
                  // proxy_server.dart 的 _forwardWithModelFallback)
                  const Text(
                    '标注:所有已登记 ≥2 个候选的别名均生效 —— 上游返回 429 时'
                    '自动在已设定的候选模型间切换并记录(日志 + 运行统计);候选全部 429 或'
                    '重试次数超限后才向客户端返回失败。单目标别名保持原有失败行为。'
                    '模型记录每天凌晨 12:00(00:00)自动重置。'
                    '已配置的模型若在后续拉取中下架(尤其 free),'
                    '会自动替换为列表里的其他 free 模型(优先上下文最长的)。',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.warn,
                    ),
                  ),
                  const SizedBox(height: AppTheme.s12),
                  _SwitchOptionPickers(controller: c),
                ],
              ),
            ),
            const SizedBox(height: AppTheme.s16),

            // 虚拟模型(别名表)
            SectionCard(
              title: '虚拟模型',
              subtitle: '别名 → 真实模型;请求体 model 命中别名时代理改写后转发',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _aliasController,
                          decoration: const InputDecoration(
                            hintText: '别名,如 fast-model',
                          ),
                          onChanged: (_) => setState(() {}),
                        ),
                      ),
                      const SizedBox(width: AppTheme.s8),
                      const Text('→', style: TextStyle(fontSize: 14)),
                      const SizedBox(width: AppTheme.s8),
                      Expanded(
                        child: ModelPicker(
                          label: '真实模型',
                          models: c.models.map((m) => m.id).toList(),
                          value: _aliasTarget,
                          hint: '选择 / 搜索真实模型',
                          emptyHint:
                              '模型列表为空 — 先在下方「模型列表」点「拉取模型」',
                          onChanged: (v) => setState(() => _aliasTarget = v),
                        ),
                      ),
                      const SizedBox(width: AppTheme.s8),
                      FilledButton(
                        onPressed: () {
                          final alias = _aliasController.text.trim();
                          final target = _aliasTarget;
                          if (alias.isEmpty || target == null) return;
                          c.setVirtualModel(alias, target);
                          _aliasController.clear();
                          setState(() {
                            _aliasTarget = null;
                          });
                        },
                        child: const Text('添加'),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s8),
                  const Text(
                    '「别名」=客户端里要填的模型名(字母 / 数字 / - / _,不能与列表里的重复);'
                    '「真实模型」在已拉取的模型里搜索,也可输入自定义 id。'
                    '任意别名都可点右侧 ♢ 按钮加多个候选,变成可切换模型。',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textMuted,
                    ),
                  ),
                  const SizedBox(height: AppTheme.s12),
                  if (c.config.virtualModels.isEmpty)
                    const Text(
                      '暂无别名。Switch 别名会自动出现在这里。',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondary,
                      ),
                    )
                  else
                    for (final entry in c.config.virtualModels.entries)
                      Container(
                        margin: const EdgeInsets.only(bottom: 6),
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppTheme.s12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AppTheme.surfaceAlt,
                          borderRadius: BorderRadius.circular(AppTheme.r10),
                          border: Border.all(color: AppTheme.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  entry.key,
                                  style: const TextStyle(
                                    fontFamily: AppTheme.mono,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(width: AppTheme.s8),
                                const Icon(
                                  Icons.arrow_forward,
                                  size: 12,
                                  color: AppTheme.textMuted,
                                ),
                                const SizedBox(width: AppTheme.s8),
                                Expanded(
                                  child: Text(
                                    entry.value,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontFamily: AppTheme.mono,
                                      fontSize: 12,
                                      color: AppTheme.accent,
                                    ),
                                  ),
                                ),
                                if (c.config.isSwitchable(entry.key))
                                  IconButton(
                                    icon: const Icon(
                                      Icons.swap_horiz,
                                      size: 14,
                                    ),
                                    color: AppTheme.accent,
                                    splashRadius: 14,
                                    tooltip: '切换到下一个目标',
                                    onPressed: () =>
                                        c.flipSwitch(entry.key),
                                  ),
                                IconButton(
                                  icon: const Icon(Icons.tune, size: 14),
                                  color: AppTheme.textSecondary,
                                  splashRadius: 14,
                                  tooltip: '切换目标管理(增删候选)',
                                  onPressed: () => showDialog(
                                    context: context,
                                    builder: (_) => _SwitchTargetsDialog(
                                      controller: c,
                                      alias: entry.key,
                                    ),
                                  ),
                                ),
                                if (entry.key != c.config.switchAlias)
                                  IconButton(
                                    icon: const Icon(Icons.close, size: 14),
                                    color: AppTheme.textSecondary,
                                    splashRadius: 14,
                                    tooltip: '删除',
                                    onPressed: () =>
                                        c.removeVirtualModel(entry.key),
                                  ),
                              ],
                            ),
                            if (c.config.isSwitchable(entry.key))
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Wrap(
                                  spacing: AppTheme.s8,
                                  runSpacing: AppTheme.s4,
                                  children: [
                                    for (var i = 0;
                                        i < c.config.optionsOf(entry.key).length;
                                        i++)
                                      ChoiceChip(
                                        label: Text(
                                          c.config.optionsOf(entry.key)[i],
                                          style: const TextStyle(
                                            fontSize: 11,
                                          ),
                                        ),
                                        selected:
                                            c.config.activeIndexOf(entry.key) ==
                                            i,
                                        onSelected: (_) => c.setSwitchOptions(
                                          entry.key,
                                          c.config.optionsOf(entry.key),
                                          i,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                ],
              ),
            ),
            const SizedBox(height: AppTheme.s16),

            // 模型列表
            SectionCard(
              title: '模型列表',
              subtitle: c.modelsRefreshedAt == null
                  ? '尚未拉取'
                  : '已刷新 ${c.modelsRefreshedAt!.toIso8601String().substring(0, 19)}'
                      ' (${c.models.length} 个)',
              trailing: OutlinedButton.icon(
                onPressed: c.modelsLoading ? null : () => c.refreshModels(force: true),
                icon: c.modelsLoading
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.download_outlined, size: 16),
                label: const Text('拉取模型'),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (c.modelsError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppTheme.s8),
                      child: Text(
                        c.modelsError!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.warn,
                        ),
                      ),
                    ),
                  TextField(
                    decoration: const InputDecoration(
                      hintText: '搜索模型 …',
                      prefixIcon: Icon(Icons.search, size: 16),
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                  const SizedBox(height: AppTheme.s12),
                  if (filtered.isEmpty)
                    const EmptyState('没有匹配的模型 — 先点「拉取模型」')
                  else
                    Wrap(
                      spacing: AppTheme.s8,
                      runSpacing: AppTheme.s8,
                      children: [
                        for (final m in filtered)
                          ActionChip(
                            label: Text(
                              m.id,
                              style: const TextStyle(fontSize: 12),
                            ),
                            avatar: const Icon(
                              Icons.add,
                              size: 14,
                              color: AppTheme.accent,
                            ),
                            onPressed: () {
                              _aliasController.text = m.id;
                              _aliasTarget = m.id;
                              setState(() {});
                            },
                          ),
                      ],
                    ),
                  const SizedBox(height: AppTheme.s8),
                  const Text(
                    '点模型 id 可快速填入上面的「别名/目标」。',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textMuted,
                    ),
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

/// Switch 的 A/B 目标选择器(从已拉取的模型里选)。
class _SwitchOptionPickers extends StatelessWidget {
  const _SwitchOptionPickers({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final options = controller.config.switchOptions;
    if (controller.models.isEmpty) {
      return const Text(
        '先拉取模型列表后才能选择 Switch 目标。',
        style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
      );
    }
    final modelIds = controller.models.map((m) => m.id).toList();
    return Row(
      children: [
        for (var i = 0; i < options.length; i++)
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(right: i == 0 ? AppTheme.s8 : 0),
              child: ModelPicker(
                label: '目标 ${i == 0 ? 'A' : 'B'}',
                models: modelIds,
                value: options[i],
                hint: '选择真实模型',
                onChanged: (v) {
                  if (v == null || v.isEmpty) return;
                  final next = [...options];
                  next[i] = v;
                  controller.setSwitchOptions(
                    controller.config.switchAlias,
                    next,
                    controller.config.activeIndexOf(
                      controller.config.switchAlias,
                    ),
                  );
                },
              ),
            ),
          ),
      ],
    );
  }
}

/// 单个别名的切换候选管理:增删候选、切换、取消切换属性。
/// 任意虚拟模型别名(不止 Switch 别名)都能通过它变成可切换模型。
class _SwitchTargetsDialog extends StatefulWidget {
  const _SwitchTargetsDialog({required this.controller, required this.alias});

  final AppController controller;
  final String alias;

  @override
  State<_SwitchTargetsDialog> createState() => _SwitchTargetsDialogState();
}

class _SwitchTargetsDialogState extends State<_SwitchTargetsDialog> {
  String? _pending;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final alias = widget.alias;
        final options = c.config.optionsOf(alias);
        final parked = c.config.activeIndexOf(alias);
        return Dialog(
          backgroundColor: AppTheme.surface,
          insetPadding: const EdgeInsets.all(AppTheme.s20),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.r14),
            side: const BorderSide(color: AppTheme.border),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460, maxHeight: 520),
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
                          alias,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: AppTheme.mono,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Text(
                        '${options.length} 个候选',
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.textMuted,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s4),
                  Text(
                    '当前指向:${c.config.virtualModels[alias] ?? '(未设置)'}',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: AppTheme.mono,
                      fontSize: 12,
                      color: AppTheme.accent,
                    ),
                  ),
                  const SizedBox(height: AppTheme.s12),
                  if (options.isEmpty)
                    const Text(
                      '还没有候选目标。先在下面添加第 1 个,再加 1 个即可切换。',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondary,
                      ),
                    )
                  else
                    Flexible(
                      child: ListView.builder(
                        itemCount: options.length,
                        itemBuilder: (_, i) => ListTile(
                          dense: true,
                          selected: i == parked,
                          selectedTileColor: AppTheme.accentSoft,
                          leading: Icon(
                            i == parked
                                ? Icons.check_circle
                                : Icons.circle_outlined,
                            size: 16,
                            color: i == parked
                                ? AppTheme.accent
                                : AppTheme.textMuted,
                          ),
                          title: Text(
                            '${i == 0 ? 'A' : String.fromCharCode(65 + i)}: ${options[i]}',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: AppTheme.mono,
                              fontSize: 12,
                            ),
                          ),
                          trailing: options.length > 1
                              ? IconButton(
                                  icon: const Icon(Icons.close, size: 14),
                                  color: AppTheme.textSecondary,
                                  splashRadius: 14,
                                  tooltip: '删除该候选',
                                  onPressed: () => c.removeSwitchTarget(
                                    alias,
                                    options[i],
                                  ),
                                )
                              : null,
                          onTap: () => c.setSwitchOptions(alias, options, i),
                        ),
                      ),
                    ),
                  const SizedBox(height: AppTheme.s12),
                  Row(
                    children: [
                      Expanded(
                        child: ModelPicker(
                          label: '新增候选',
                          models: c.models.map((m) => m.id).toList(),
                          value: _pending,
                          hint: '选择 / 搜索模型',
                          emptyHint: '模型列表为空 — 先回模型页点「拉取模型」',
                          onChanged: (v) => setState(() => _pending = v),
                        ),
                      ),
                      const SizedBox(width: AppTheme.s8),
                      FilledButton(
                        onPressed: _pending == null || _pending!.isEmpty
                            ? null
                            : () {
                                c.addSwitchTarget(alias, _pending!);
                                setState(() => _pending = null);
                              },
                        child: const Text('添加'),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s16),
                  Row(
                    children: [
                      FilledButton.icon(
                        onPressed: c.config.isSwitchable(alias)
                            ? () => c.flipSwitch(alias)
                            : null,
                        icon: const Icon(Icons.swap_horiz, size: 16),
                        label: const Text('切换'),
                      ),
                      const SizedBox(width: AppTheme.s8),
                      if (options.isNotEmpty)
                        OutlinedButton(
                          onPressed: () {
                            c.clearSwitchAlias(alias);
                            Navigator.pop(context);
                          },
                          child: const Text('取消切换'),
                        ),
                      const Spacer(),
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('完成'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}