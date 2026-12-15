import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 官方 Free 模型目录:运行时抓取 https://commandcode.ai/docs/plans/go 的
/// 页面内容,从模型表里解析带 Free 徽标的行与 Context 列,回答
/// 「哪些模型免费、上下文多长」。Provider API 只回传模型 id,不含价格 /
/// 上下文,所以以官方页面为准;抓取失败时退回内置兜底目录。
class CcFreeCatalog {
  CcFreeCatalog._();

  static const String sourceUrl = 'https://commandcode.ai/docs/plans/go';

  /// 页面目录缓存时长:免费模型轮换不频繁,6 小时内不重复抓取。
  static const Duration ttl = Duration(hours: 6);

  /// 内置兜底目录(页面抓取失败时用),按 2026-12-13 页面内容维护。
  /// [keys] 是 id / 名称归一化键(见 [modelKey]),[contextK] 为上下文窗口。
  static const List<({List<String> keys, int? contextK})> fallback = [
    (keys: ['subqsavant14'], contextK: 4200), // SubQ Savant 1.4 · 4.2M
    (keys: ['museember11'], contextK: 1000), // Muse Ember 1.1 · 1M
    (keys: ['cruxalpha'], contextK: 1000), // Crux Alpha · 1M
    // Beam 1.0 Contributor · 1M
    (keys: ['beam10contributor', 'beamcontributor'], contextK: 1000),
    (keys: ['flintv11', 'flint11'], contextK: 262), // Flint 1.1 · 262K
    (keys: ['glyphcluster'], contextK: 256), // Glyph Cluster · 256K
  ];

  static List<({List<String> keys, int? contextK})> _entries = fallback;
  static DateTime? _fetchedAt;

  /// 当前目录:动态抓取成功时为页面解析结果,否则为 [fallback]。
  static List<({List<String> keys, int? contextK})> get entries => _entries;

  /// 当前目录是否来自官方页面(而不是内置兜底)。
  static bool get fromPage => _fetchedAt != null;

  static bool get isFresh {
    final t = _fetchedAt;
    if (t == null) return false;
    return DateTime.now().difference(t) < ttl;
  }

  /// 抓取并解析官方页面并更新目录。
  /// 返回 ok = 目录是否来自页面(抓取成功或仍是新鲜的页面缓存),
  /// fetched = 本次是否真正发起了抓取(供调用方只在抓取时写日志)。
  static Future<({bool ok, bool fetched})> refresh({
    HttpClient? client,
    bool force = false,
  }) async {
    if (!force && isFresh) return (ok: fromPage, fetched: false);
    final ownClient = client ?? HttpClient();
    try {
      final req = await ownClient
          .getUrl(Uri.parse(sourceUrl))
          .timeout(const Duration(seconds: 10));
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
        'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36',
      );
      req.headers.set(HttpHeaders.acceptHeader, 'text/html');
      final res = await req.close().timeout(const Duration(seconds: 15));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.drain<void>();
        return (ok: false, fetched: true);
      }
      final bytes = await res
          .fold<List<int>>(<int>[], (buf, chunk) => buf..addAll(chunk))
          .timeout(const Duration(seconds: 15));
      final parsed = parseHtml(utf8.decode(bytes, allowMalformed: true));
      if (parsed.isEmpty) return (ok: false, fetched: true);
      _entries = parsed;
      _fetchedAt = DateTime.now();
      return (ok: true, fetched: true);
    } catch (_) {
      return (ok: false, fetched: true);
    } finally {
      if (client == null) ownClient.close(force: true);
    }
  }

  static final RegExp _rowRe = RegExp(
    r'<tr\b[^>]*>([\s\S]*?)</tr>',
    caseSensitive: false,
  );
  static final RegExp _cellRe = RegExp(
    r'<td\b[^>]*>([\s\S]*?)</td>',
    caseSensitive: false,
  );
  static final RegExp _modelLinkRe = RegExp(
    r'<a\b[^>]*href="[^"]*/models/([^"#?]+)"[^>]*>([\s\S]*?)</a>',
    caseSensitive: false,
  );

  /// Free 徽标:只认模型名单元格里指向 deal 详情(pricing-limits#...)的
  /// Free 链接。价格列里显示 "Free"(划线价/活动价)但没有徽标的行不算
  /// 免费 —— 这类是页面上的虚假/脏数据,不能据此确认 free。
  static final RegExp _freeBadgeRe = RegExp(
    r'<a\b[^>]*href="[^"]*pricing-limits#[^"]*"[^>]*>\s*Free\s*</a>',
    caseSensitive: false,
  );

  /// 解析 docs 页面 HTML:取模型表里带 Free 徽标的行,把模型 slug / 名称
  /// 归一化成匹配键,并解析第二列 Context(如 1M / 4.2M / 262K)。
  static List<({List<String> keys, int? contextK})> parseHtml(String html) {
    final out = <({List<String> keys, int? contextK})>[];
    for (final row in _rowRe.allMatches(html)) {
      final body = row.group(1) ?? '';
      final cellsHtml = _cellRe
          .allMatches(body)
          .map((m) => m.group(1) ?? '')
          .toList();
      if (cellsHtml.isEmpty) continue;
      // 只认模型名单元格里的 Free 徽标;价格列/其他列出现 Free 不算
      final modelCell = cellsHtml.first;
      if (!_freeBadgeRe.hasMatch(modelCell)) continue;
      final link = _modelLinkRe.firstMatch(modelCell);
      if (link == null) continue;
      final keys = <String>{
        modelKey(link.group(1) ?? ''),
        modelKey(_text(link.group(2) ?? '')),
      }..removeWhere((k) => k.isEmpty);
      if (keys.isEmpty) continue;
      final cells = cellsHtml.map(_text).toList();
      out.add((
        keys: keys.toList(),
        contextK: cells.length > 1 ? parseContextK(cells[1]) : null,
      ));
    }
    return out;
  }

  static final RegExp _contextRe = RegExp(
    r'([0-9]+(?:\.[0-9]+)?)\s*([KM])',
    caseSensitive: false,
  );

  /// "1M" → 1000,"4.2M" → 4200,"256K" → 256;无法识别返回 null。
  static int? parseContextK(String text) {
    final m = _contextRe.firstMatch(text);
    if (m == null) return null;
    final value = double.tryParse(m.group(1) ?? '') ?? 0;
    final k = m.group(2)!.toUpperCase() == 'M' ? value * 1000 : value;
    return k.round();
  }

  /// 模型 id / 名称归一化键:去掉 `/` 前的厂商标识与结尾 free 标记,再删掉
  /// 所有非字母数字字符。例:`meta/muse-ember-1.1:free`、`muse-ember-1-1-free`
  /// 与 `Muse Ember 1.1` 都归一为 `museember11`。
  static String modelKey(String idOrName) {
    var s = idOrName.toLowerCase();
    final slash = s.lastIndexOf('/');
    if (slash >= 0) s = s.substring(slash + 1);
    s = s.replaceFirst(RegExp(r'([:_.\-]?free)$'), '');
    return s.replaceAll(RegExp(r'[^a-z0-9]'), '');
  }

  /// 模型 id 是否为 free:id 自带 free 标记,或命中官方 Free 目录。
  static bool isFree(String id) {
    final lower = id.toLowerCase();
    if (lower.contains(':free') ||
        lower.endsWith('-free') ||
        lower.endsWith('_free') ||
        lower.endsWith('/free')) {
      return true;
    }
    final key = modelKey(id);
    return _entries.any((e) => e.keys.contains(key));
  }

  /// 已知 free 模型的上下文窗口(K tokens);未知返回 null。
  static int? contextK(String id) {
    final key = modelKey(id);
    for (final e in _entries) {
      if (e.keys.contains(key)) return e.contextK;
    }
    return null;
  }

  static String _text(String html) {
    final s = html.replaceAll(RegExp(r'<[^>]*>'), ' ');
    return _unescape(s).replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _unescape(String s) => s
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');
}
