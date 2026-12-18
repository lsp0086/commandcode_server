import 'package:flutter/material.dart';

import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

/// 服务页:接入地址 / 固定 Key / 运行统计 / 重试与并发参数 / 高级选项。
class ServicePage extends StatefulWidget {
  const ServicePage({super.key, required this.controller});

  final AppController controller;

  @override
  State<ServicePage> createState() => _ServicePageState();
}

class _ServicePageState extends State<ServicePage> {
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _apiKey;
  late final TextEditingController _maxAttempts;
  late final TextEditingController _retryInterval;
  late final TextEditingController _concurrency;
  late final TextEditingController _perKey;
  late final TextEditingController _streamIdle;
  late final TextEditingController _nonStreamIdle;
  late final TextEditingController _preResponseTimeout;
  late final TextEditingController _fingerprintSalt;
  late final TextEditingController _deviceProjectDir;
  late final TextEditingController _upstreamProxy;
  bool _advanced = false;

  @override
  void initState() {
    super.initState();
    final c = widget.controller.config;
    _host = TextEditingController(text: c.host);
    _port = TextEditingController(text: '${c.port}');
    _apiKey = TextEditingController(text: c.apiKey);
    _maxAttempts = TextEditingController(text: '${c.maxAttempts}');
    _retryInterval = TextEditingController(text: '${c.retryIntervalSeconds}');
    _concurrency = TextEditingController(text: '${c.maxConcurrentRequests}');
    _perKey = TextEditingController(text: '${c.maxInFlightPerKey}');
    _streamIdle = TextEditingController(text: '${c.streamIdleSeconds}');
    _nonStreamIdle = TextEditingController(text: '${c.nonStreamIdleSeconds}');
    _preResponseTimeout = TextEditingController(
      text: '${c.preResponseTimeoutSeconds}',
    );
    _fingerprintSalt = TextEditingController(text: c.fingerprintSalt);
    _deviceProjectDir = TextEditingController(text: c.deviceProjectDir);
    _upstreamProxy = TextEditingController(text: c.upstreamProxy);
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _apiKey.dispose();
    _maxAttempts.dispose();
    _retryInterval.dispose();
    _concurrency.dispose();
    _perKey.dispose();
    _streamIdle.dispose();
    _nonStreamIdle.dispose();
    _preResponseTimeout.dispose();
    _fingerprintSalt.dispose();
    _deviceProjectDir.dispose();
    _upstreamProxy.dispose();
    super.dispose();
  }

  int? _intOf(TextEditingController c) => int.tryParse(c.text.trim());

  Future<void> _saveBasic() async {
    await widget.controller.updateConfig(
      host: _host.text.trim().isEmpty ? null : _host.text.trim(),
      port: _intOf(_port),
      apiKey: _apiKey.text.trim().isEmpty ? null : _apiKey.text.trim(),
      maxAttempts: _intOf(_maxAttempts),
      retryIntervalSeconds: _intOf(_retryInterval),
      maxConcurrentRequests: _intOf(_concurrency),
      maxInFlightPerKey: _intOf(_perKey),
      streamIdleSeconds: _intOf(_streamIdle),
      nonStreamIdleSeconds: _intOf(_nonStreamIdle),
      preResponseTimeoutSeconds: _intOf(_preResponseTimeout),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已保存(端口/监听地址改动需重启服务生效)')),
    );
  }

  Future<void> _saveAdvanced() async {
    await widget.controller.updateConfig(
      fingerprintSalt: _fingerprintSalt.text.trim(),
      deviceProjectDir: _deviceProjectDir.text.trim(),
      upstreamProxy: _upstreamProxy.text.trim(),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('高级选项已保存')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final stats = c.serverStats;
        return ListView(
          padding: const EdgeInsets.all(AppTheme.s20),
          children: [
            // 接入信息
            SectionCard(
              title: '客户端接入',
              subtitle: '第三方软件填固定地址 + 固定 Key,上游 Key 由池内轮换',
              trailing: Pill(
                c.serviceRunning ? '运行中' : '未启动',
                color: c.serviceRunning ? AppTheme.ok : AppTheme.textSecondary,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Base URL',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  MonoValue(c.address),
                  const SizedBox(height: 2),
                  const Text(
                    '(Anthropic SDK 请去掉末尾 /v1)',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textMuted,
                    ),
                  ),
                  const Text(
                    '固定 API Key',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  MonoValue(c.config.apiKey),
                  const SizedBox(height: AppTheme.s8),
                  CodeBlock(
                    'curl ${c.address}/chat/completions \\\n'
                    '  -H "Authorization: Bearer ${c.config.apiKey}" \\\n'
                    '  -H "Content-Type: application/json" \\\n'
                    '  -d \'{"model":"${c.config.switchTarget}","messages":[{"role":"user","content":"hi"}]}\'',
                  ),
                  const SizedBox(height: AppTheme.s4),
                  const Text(
                    '支持 POST /v1/chat/completions、/v1/messages、/v1/responses,'
                    'GET /v1/models;CC Key 以 user_ 开头,在「密钥」页录入。',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppTheme.s16),

            // 运行统计
            SectionCard(
              title: '运行统计',
              subtitle: stats == null ? '服务未启动' : '运行 ${stats['uptimeSeconds']}s',
              child: Wrap(
                spacing: AppTheme.s8,
                runSpacing: AppTheme.s8,
                children: [
                  StatTile(
                    label: '请求总数',
                    value: '${(stats?['requests']['total']) ?? 0}',
                    icon: Icons.move_to_inbox_outlined,
                  ),
                  StatTile(
                    label: '成功',
                    value: '${(stats?['requests']['success']) ?? 0}',
                    color: AppTheme.ok,
                    icon: Icons.check_circle_outline,
                  ),
                  StatTile(
                    label: '失败',
                    value: '${(stats?['requests']['failed']) ?? 0}',
                    color: AppTheme.danger,
                    icon: Icons.error_outline,
                  ),
                  StatTile(
                    label: '发生过重试',
                    value: '${(stats?['requests']['retried']) ?? 0}',
                    color: AppTheme.warn,
                    icon: Icons.replay,
                  ),
                  StatTile(
                    label: '模型自动切换(429·今日)',
                    value: '${(stats?['requests']['modelSwitches']) ?? 0}',
                    color: AppTheme.warn,
                    icon: Icons.swap_horiz,
                  ),
                  StatTile(
                    label: '流式请求',
                    value: '${(stats?['requests']['stream']) ?? 0}',
                    icon: Icons.stream_outlined,
                  ),
                  StatTile(
                    label: '心跳保活',
                    value: '${(stats?['requests']['keepalive']) ?? 0}',
                    icon: Icons.favorite_outline,
                  ),
                  StatTile(
                    label: '并发(在途/上限)',
                    value: '${(stats?['concurrency']['active']) ?? 0}'
                        '/${(stats?['concurrency']['max']) ?? 0}',
                    icon: Icons.speed_outlined,
                  ),
                  StatTile(
                    label: 'Key 池(可用/总数)',
                    value: '${(stats?['keys']['available']) ?? c.keysCount}'
                        '/${(stats?['keys']['total']) ?? c.keysCount}',
                    icon: Icons.key_outlined,
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppTheme.s16),

            // 重试与并发
            SectionCard(
              title: '重试与并发',
              subtitle: '非 2xx 全部重试到耗尽;单 Key 时 429 直接失败',
              trailing: TextButton(onPressed: _saveBasic, child: const Text('保存')),
              child: Column(
                children: [
                  Row(
                    children: [
                      _numField('监听端口', _port, width: 110),
                      const SizedBox(width: AppTheme.s12),
                      _numField('监听地址', _host, width: 180),
                      const SizedBox(width: AppTheme.s12),
                      _numField('固定 Key', _apiKey, width: 220),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s12),
                  Row(
                    children: [
                      _numField('最大尝试次数', _maxAttempts, width: 130),
                      const SizedBox(width: AppTheme.s12),
                      _numField('重试间隔(秒)', _retryInterval, width: 130),
                      const SizedBox(width: AppTheme.s12),
                      _numField('并发上限', _concurrency, width: 120),
                      const SizedBox(width: AppTheme.s12),
                      _numField('单 Key 并发', _perKey, width: 120),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s12),
                  Row(
                    children: [
                      _numField('流式静默阈值(秒)', _streamIdle, width: 160),
                      const SizedBox(width: AppTheme.s12),
                      _numField('非流式空闲超时(秒)', _nonStreamIdle, width: 180),
                      const SizedBox(width: AppTheme.s12),
                      _numField(
                        '流式建连总时限(秒,0=不限)',
                        _preResponseTimeout,
                        width: 190,
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s12),
                  Wrap(
                    spacing: AppTheme.s20,
                    runSpacing: AppTheme.s4,
                    children: [
                      _switchRow(
                        '重试时换 Key',
                        c.config.switchKeyOnRetry,
                        '关闭后仅 429 仍强制换 Key;单 Key 时 429 直接失败',
                        (v) => c.updateConfig(switchKeyOnRetry: v),
                      ),
                      _switchRow(
                        '空 system 占位',
                        c.config.emptySystemPlaceholder,
                        '阻止上游注入约 7.5K token 默认提示词',
                        (v) => c.updateConfig(emptySystemPlaceholder: v),
                      ),
                      _switchRow(
                        'ZDR 路由',
                        c.config.zdr,
                        '给 CC 上游请求附加 x-cmd-zdr: 1',
                        (v) => c.updateConfig(zdr: v),
                      ),
                      _switchRow(
                        '自动续流',
                        c.config.autoContinueStream,
                        '收尾不再问用户,改由 AI 连审 3 轮',
                        (v) => c.updateConfig(autoContinueStream: v),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppTheme.s16),

            // 高级
            SectionCard(
              title: '高级(反检测 / 上游代理)',
              subtitle: '设备指纹由 Key 确定性派生;盐可成批更换身份',
              trailing: TextButton(
                onPressed: () => setState(() => _advanced = !_advanced),
                child: Text(_advanced ? '收起' : '展开'),
              ),
              child: _advanced
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: AppTheme.s12,
                          runSpacing: AppTheme.s12,
                          children: [
                            SizedBox(
                              width: 240,
                              child: DropdownMenu<String>(
                                initialSelection: c.config.cliMode,
                                label: const Text('信封 mode'),
                                dropdownMenuEntries: const [
                                  DropdownMenuEntry(value: 'agent', label: 'agent'),
                                  DropdownMenuEntry(value: 'learning', label: 'learning'),
                                  DropdownMenuEntry(value: 'vision', label: 'vision'),
                                  DropdownMenuEntry(value: 'compact', label: 'compact'),
                                ],
                                onSelected: (v) =>
                                    c.updateConfig(cliMode: v ?? 'agent'),
                              ),
                            ),
                            SizedBox(
                              width: 240,
                              child: DropdownMenu<String>(
                                initialSelection: c.config.cliSessionMode,
                                label: const Text('lifecycle mode'),
                                dropdownMenuEntries: const [
                                  DropdownMenuEntry(
                                    value: 'interactive',
                                    label: 'interactive',
                                  ),
                                  DropdownMenuEntry(
                                    value: 'non-interactive',
                                    label: 'non-interactive',
                                  ),
                                ],
                                onSelected: (v) => c.updateConfig(
                                  cliSessionMode: v ?? 'interactive',
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: AppTheme.s8),
                        const Text(
                          '一般保持默认:信封 mode = agent,lifecycle = interactive;'
                          '一次性 CLI 脚本可改 non-interactive。',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppTheme.textMuted,
                          ),
                        ),
                        const SizedBox(height: AppTheme.s12),
                        TextField(
                          controller: _fingerprintSalt,
                          decoration: const InputDecoration(
                            labelText: '设备指纹盐(fingerprintSalt)',
                            hintText: '留空 = 纯按 Key 派生',
                          ),
                        ),
                        const SizedBox(height: AppTheme.s12),
                        TextField(
                          controller: _deviceProjectDir,
                          decoration: const InputDecoration(
                            labelText: '伪装项目目录(deviceProjectDir)',
                            hintText: r'留空 = C:\Users\dev\projects\app',
                          ),
                        ),
                        const SizedBox(height: AppTheme.s12),
                        TextField(
                          controller: _upstreamProxy,
                          decoration: const InputDecoration(
                            labelText: '上游代理(CC_UPSTREAM_PROXY)',
                            hintText: 'http://127.0.0.1:7890(dart:io 不支持代理鉴权)',
                          ),
                        ),
                        const SizedBox(height: AppTheme.s12),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: FilledButton(
                            onPressed: _saveAdvanced,
                            child: const Text('保存高级选项'),
                          ),
                        ),
                      ],
                    )
                  : const Text(
                      '展开后可配置信封 mode、lifecycle mode、设备指纹盐、'
                      '伪装项目目录与上游 HTTP 代理。',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondary,
                      ),
                    ),
            ),
          ],
        );
      },
    );
  }

  Widget _numField(String label, TextEditingController controller, {double width = 130}) {
    return SizedBox(
      width: width,
      child: TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: label, isDense: true),
      ),
    );
  }

  Widget _switchRow(
    String label,
    bool value,
    String subtitle,
    ValueChanged<bool> onChanged,
  ) {
    return SizedBox(
      width: 260,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: const TextStyle(fontSize: 12)),
                Text(
                  subtitle,
                  style: const TextStyle(
                    fontSize: 10,
                    color: AppTheme.textMuted,
                  ),
                ),
              ],
            ),
          ),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}