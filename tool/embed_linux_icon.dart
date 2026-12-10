// Linux 端启动器图标自动接线脚本。
//
// 背景:flutter_launcher_icons(截至 0.13/0.14)不支持 Linux,常见做法是手工往
// my_application.cc 里贴 PNG C 数组、或手写 CMake 的 GResource 规则——每开一个
// 新项目都要重新手工声明一次。本脚本把这件事彻底自动化:
//   1. 主图 PNG 以 C 数组形式生成 linux/runner/resources/app_icon.h;
//   2. 幂等地向 linux/runner/my_application.cc 写入 include 与 set_icon 代码
//      (带 [app-icon:*] 标记,重复执行 / 更换图标都不会重复插入或残留旧块);
//   3. 顺手复制一份 PNG 到 resources/,供后续 .desktop / 打包使用。
//
// 设计取舍:图标以 C 数组内嵌进可执行文件,不依赖运行时路径推导,也不需要
// GResource 工具链,构建树 / 安装后行为一致。代价是可执行文件增加约 100KB。
//
// 用法(项目根目录):
//   dart run tool/embed_linux_icon.dart
//   dart run tool/embed_linux_icon.dart --icon assets/icon/app_icon.png
//
// 说明:本文件零第三方依赖,可整体复制到任何 Flutter 桌面项目中使用。
// ignore_for_file: avoid_print

import 'dart:io';

const _markerBegin = '// [app-icon:begin]';
const _markerEnd = '// [app-icon:end]';

const _includeLines = <String>[
  '#include <gdk-pixbuf/gdk-pixbuf.h>',
  '#include <gio/gio.h>',
  '#include "resources/app_icon.h"',
];

/// 插入到 my_application.cc 的图标加载代码块(带标记,便于幂等重写)。
/// 首行即标记(无前导换行),由调用方自行拼接换行。
String _iconBlock(String warningMsg) =>
    '''$_markerBegin 由 tool/embed_linux_icon.dart 自动生成,请勿手工修改。
{
  GInputStream* icon_stream = g_memory_input_stream_new_from_data(
      app_icon_png, sizeof(app_icon_png), nullptr);
  GdkPixbuf* icon = gdk_pixbuf_new_from_stream(icon_stream, nullptr, nullptr);
  if (icon != nullptr) {
    gtk_window_set_icon(window, icon);
    g_object_unref(icon);
  } else {
    g_warning("$warningMsg");
  }
  g_object_unref(icon_stream);
}
$_markerEnd''';

/// PNG 字节 → C 数组(每行 16 字节,便于阅读与 diff)。
String _toCArray(List<int> bytes) {
  final out = StringBuffer()
    ..writeln('// 本文件由 tool/embed_linux_icon.dart 自动生成,请勿手工编辑。')
    ..writeln('// 重新生成:dart run tool/embed_linux_icon.dart')
    ..writeln('static const unsigned char app_icon_png[] = {');
  for (var i = 0; i < bytes.length; i += 16) {
    final end = (i + 16 < bytes.length) ? i + 16 : bytes.length;
    final row = List<String>.generate(
        end - i, (k) => '0x${bytes[i + k].toRadixString(16).padLeft(2, '0')}');
    out.writeln('  ${row.join(', ')},');
  }
  out.writeln('};');
  return out.toString();
}

/// 幂等替换 / 插入 [app-icon:*] 代码块;返回新内容,null 表示未找到插入锚点。
String? _applyIconBlock(String content, String block) {
  // 块插入在函数体内,统一加 2 空格缩进与上下文对齐。
  final indented = block.split('\n').map((l) => l.isEmpty ? l : '  $l').join('\n');
  final begin = content.indexOf(_markerBegin);
  if (begin != -1) {
    // 已有旧块:按整行边界替换(含旧缩进),避免残留空行或错位缩进。
    final end = content.indexOf(_markerEnd, begin);
    if (end == -1) {
      throw StateError('找到 $_markerBegin 但未找到 $_markerEnd,请手工清理');
    }
    final lineStart = content.lastIndexOf('\n', begin) + 1;
    var lineEnd = content.indexOf('\n', end + _markerEnd.length);
    lineEnd = lineEnd == -1 ? content.length : lineEnd + 1;
    return content.replaceRange(lineStart, lineEnd, '$indented\n');
  }
  // 锚点优先:default_size 行;其次 FlDartProject 行(容错用户改过窗口尺寸)。
  const anchors = <String>[
    'gtk_window_set_default_size(',
    'fl_dart_project_new(',
  ];
  for (final anchor in anchors) {
    final found = content.indexOf(anchor);
    if (found != -1) {
      final lineEnd = content.indexOf('\n', found);
      if (lineEnd != -1) {
        return '${content.substring(0, lineEnd + 1)}$indented\n'
            '${content.substring(lineEnd + 1)}';
      }
    }
  }
  return null;
}

/// 缺失的 include 行插入到 generated_plugin_registrant 之后。
String _applyIncludes(String content) {
  final missing =
      _includeLines.where((l) => !content.contains(l)).toList(growable: false);
  if (missing.isEmpty) return content;
  final anchor = '#include "flutter/generated_plugin_registrant.h"';
  final at = content.indexOf(anchor);
  if (at == -1) throw StateError('my_application.cc 缺少 $anchor,请检查模板');
  final lineEnd = content.indexOf('\n', at);
  final insert = '\n${missing.join('\n')}';
  return content.replaceRange(lineEnd, lineEnd + 1, '$insert\n');
}

void main(List<String> args) {
  final scriptPath = Platform.script.toFilePath();
  final root = Directory(scriptPath).parent.parent.path;
  var iconArg = 'assets/icon/app_icon.png';
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--icon' && i + 1 < args.length) {
      iconArg = args[i + 1];
    }
  }

  final iconFile = File('$root/$iconArg');
  final ccFile = File('$root/linux/runner/my_application.cc');
  final resourcesDir = Directory('$root/linux/runner/resources');
  final headerFile = File('$root/linux/runner/resources/app_icon.h');

  if (!iconFile.existsSync()) {
    stderr.writeln('✗ 主图不存在: $iconArg(先设计 SVG 并栅格化为 PNG)');
    exit(1);
  }
  if (!ccFile.existsSync()) {
    stderr.writeln('✗ 未找到 linux/runner/my_application.cc(非桌面项目?)');
    exit(1);
  }

  final bytes = iconFile.readAsBytesSync();
  if (bytes.length > 0x7fffffff) {
    stderr.writeln('✗ 图标过大');
    exit(1);
  }

  // 1) 生成 C 数组头文件 + 复制一份 PNG 备用
  resourcesDir.createSync(recursive: true);
  headerFile.writeAsStringSync(_toCArray(bytes));
  File('$root/linux/runner/resources/app_icon.png')
      .writeAsBytesSync(bytes);

  // 2) 幂等接线 my_application.cc
  var cc = ccFile.readAsStringSync();
  cc = _applyIncludes(cc);
  cc = _applyIconBlock(cc, _iconBlock('commandcode_server: failed to load app icon')) ??
      (throw StateError('未找到插入锚点(my_application.cc 结构不符?)'));
  ccFile.writeAsStringSync(cc);

  final lines = _toCArray(bytes).split('\n').length;
  print('✓ 生成 $headerFile(约 $lines 行)');
  print('✓ 更新 linux/runner/my_application.cc(include + set_icon,幂等)');
  print('• Linux 图标 ${bytes.length} 字节已内嵌,重跑本脚本即可换图标');
}