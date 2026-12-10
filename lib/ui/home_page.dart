import 'package:flutter/material.dart';

import '../services/app_controller.dart';
import 'pages/keys_page.dart';
import 'pages/logs_page.dart';
import 'pages/models_page.dart';
import 'pages/service_page.dart';
import 'theme.dart';
import 'widgets.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller});

  final AppController controller;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _tab = 0;

  static const _tabs = ['服务', '密钥', '模型', '日志'];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        children: [
          // 侧边导航
          Container(
            width: 200,
            decoration: const BoxDecoration(
              color: AppTheme.surface,
              border: Border(right: BorderSide(color: AppTheme.border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: AppTheme.s20),
                const Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: AppTheme.s16,
                    vertical: AppTheme.s8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.bolt,
                        color: AppTheme.accent,
                        size: 20,
                      ),
                      SizedBox(width: AppTheme.s8),
                      Text(
                        'CC 本地代理',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppTheme.s12),
                for (var i = 0; i < _tabs.length; i++)
                  _NavItem(
                    label: _tabs[i],
                    icon: switch (i) {
                      0 => Icons.dns_outlined,
                      1 => Icons.key_outlined,
                      2 => Icons.auto_awesome_outlined,
                      _ => Icons.article_outlined,
                    },
                    selected: _tab == i,
                    onTap: () => setState(() => _tab = i),
                  ),
                const Spacer(),
                const Divider(height: 1),
                const SizedBox(height: AppTheme.s12),
                _SideStatus(controller: widget.controller),
                const SizedBox(height: AppTheme.s16),
              ],
            ),
          ),
          // 主区
          Expanded(
            child: Column(
              children: [
                _TopBar(controller: widget.controller, tabName: _tabs[_tab]),
                const Divider(height: 1),
                Expanded(
                  child: switch (_tab) {
                    0 => ServicePage(controller: widget.controller),
                    1 => KeysPage(controller: widget.controller),
                    2 => ModelsPage(controller: widget.controller),
                    _ => LogsPage(controller: widget.controller),
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppTheme.s8,
        vertical: 2,
      ),
      child: Material(
        color: selected ? AppTheme.accentSoft : Colors.transparent,
        borderRadius: BorderRadius.circular(AppTheme.r10),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppTheme.r10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppTheme.s12,
              vertical: 10,
            ),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 16,
                  color: selected ? AppTheme.accent : AppTheme.textSecondary,
                ),
                const SizedBox(width: AppTheme.s8),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected ? AppTheme.textPrimary : AppTheme.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SideStatus extends StatelessWidget {
  const _SideStatus({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final running = controller.serviceRunning;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppTheme.s16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: running ? AppTheme.ok : AppTheme.textMuted,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: AppTheme.s8),
                  Text(
                    running ? '运行中' : '已停止',
                    style: TextStyle(
                      fontSize: 12,
                      color: running ? AppTheme.ok : AppTheme.textSecondary,
                    ),
                  ),
                ],
              ),
              if (running) ...[
                const SizedBox(height: AppTheme.s4),
                Text(
                  controller.address,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: AppTheme.mono,
                    fontSize: 11,
                    color: AppTheme.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.controller, required this.tabName});

  final AppController controller;
  final String tabName;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: AppTheme.s20),
      child: Row(
        children: [
          Text(
            tabName,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
          ),
          const Spacer(),
          AnimatedBuilder(
            animation: controller,
            builder: (context, _) => Row(
              children: [
                Pill(
                  '${controller.keysCount} Key',
                  color: controller.keysCount == 0
                      ? AppTheme.danger
                      : AppTheme.textSecondary,
                ),
                const SizedBox(width: AppTheme.s8),
                Pill(
                  controller.serviceRunning ? '服务中' : '未启动',
                  color: controller.serviceRunning
                      ? AppTheme.ok
                      : AppTheme.textSecondary,
                ),
                const SizedBox(width: AppTheme.s12),
                FilledButton.icon(
                  onPressed: () {
                    if (controller.serviceRunning) {
                      controller.stopService();
                    } else {
                      controller.startService();
                    }
                  },
                  icon: Icon(
                    controller.serviceRunning ? Icons.stop : Icons.play_arrow,
                    size: 16,
                  ),
                  label: Text(controller.serviceRunning ? '停止服务' : '启动服务'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}