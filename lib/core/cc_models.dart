import 'cc_free_catalog.dart';

/// 模型目录:硬编码兜底列表 + Provider API 动态拉取的缓存参数。
class CcModels {
  CcModels._();

  /// 模型下架兜底:拉取到最新模型列表后,把已配置但已不在列表中的模型
  /// 替换为其他可用模型,避免第二天上游下架(free 模型轮换尤其常见)后
  /// 别名一直指向不存在的模型。
  ///
  /// 规则:
  ///   · free 模型(如 `meta/xxx:free`)下架 → 优先换成列表里未使用的其他
  ///     free,且优先上下文最长的(见 [CcFreeCatalog]);
  ///   · CommandFree 别名的任何候选/目标下架 → 同样走 free 兜底;
  ///   · 其他非 free 模型保持原配置(避免误改用户自定义 id);
  ///   · 没有可用的 free 时保留原值(不做破坏性删除)。
  ///
  /// 返回替换记录,供调用方写日志并持久化配置。
  static List<({String alias, String from, String to})> reconcileMissingModels({
    required Iterable<String> availableIds,
    required Map<String, String> virtualModels,
    required Map<String, List<String>> switchOptionsByAlias,
    required Map<String, int> switchActiveByAlias,
    String commandFreeAlias = 'CommandFree',
  }) {
    final available = availableIds.toSet();
    if (available.isEmpty) return const [];
    final freePool = available.where(CcFreeCatalog.isFree).toList();
    final changes = <({String alias, String from, String to})>[];

    bool replaceable(String alias, String model) =>
        CcFreeCatalog.isFree(model) || alias == commandFreeAlias;

    /// 优先未在该别名候选中使用的 free;全被占用时允许复用,
    /// 保证不会继续指向已下架的模型。
    /// 多个 free 可选时按官方 Free 页面的上下文窗口从长到短排:
    /// 256K/262K 的短上下文 free 在长对话里容易触发上游上下文超限,
    /// 优先 1M/4.2M 的;上下文未知的按原列表顺序垫底。
    String? pickFree(Iterable<String> exclude) {
      final order = <String, int>{
        for (var i = 0; i < freePool.length; i++) freePool[i]: i,
      };
      final sorted = [...freePool]..sort((a, b) {
        final byContext = (CcFreeCatalog.contextK(b) ?? -1).compareTo(
          CcFreeCatalog.contextK(a) ?? -1,
        );
        return byContext != 0 ? byContext : order[a]!.compareTo(order[b]!);
      });
      String? fallback;
      for (final id in sorted) {
        fallback ??= id;
        if (!exclude.contains(id)) return id;
      }
      return fallback;
    }

    // 1) 可切换别名的候选列表:原位替换下架模型,保持 A/B 顺序
    for (final alias in switchOptionsByAlias.keys.toList()) {
      final options = switchOptionsByAlias[alias];
      if (options == null || options.isEmpty) continue;
      var changed = false;
      for (var i = 0; i < options.length; i++) {
        final old = options[i];
        if (old.isEmpty || available.contains(old)) continue;
        if (!replaceable(alias, old)) continue;
        final replacement = pickFree(options);
        if (replacement == null) continue;
        options[i] = replacement;
        changed = true;
        changes.add((alias: alias, from: old, to: replacement));
      }
      if (changed) {
        final idx = (switchActiveByAlias[alias] ?? 0).clamp(0, options.length - 1);
        switchActiveByAlias[alias] = idx;
        virtualModels[alias] = options[idx];
      }
    }

    // 2) 单目标别名(没有候选列表):直接指向 free 的下架目标同样兜底
    for (final alias in virtualModels.keys.toList()) {
      if (switchOptionsByAlias.containsKey(alias)) continue;
      final old = virtualModels[alias] ?? '';
      if (old.isEmpty || available.contains(old)) continue;
      if (!replaceable(alias, old)) continue;
      final replacement = pickFree(const []);
      if (replacement == null) continue;
      virtualModels[alias] = replacement;
      changes.add((alias: alias, from: old, to: replacement));
    }
    return changes;
  }

  /// 动态模型列表缓存时长(与 Node 版一致,5min)。
  static const int cacheMs = 5 * 60 * 1000;

  /// Provider API 拉取失败时的兜底列表(与 proxy.mjs 的 MODELS 一致)。
  static const List<CcModel> fallback = [
    // Anthropic
    CcModel(id: 'claude-sonnet-4-6'),
    CcModel(id: 'claude-opus-4-8'),
    CcModel(id: 'claude-opus-4-7'),
    CcModel(id: 'claude-haiku-4-5-20251001'),
    // OpenAI
    CcModel(id: 'gpt-5.5'),
    CcModel(id: 'gpt-5.4'),
    CcModel(id: 'gpt-5.4-mini'),
    CcModel(id: 'gpt-5.3-codex'),
    // DeepSeek
    CcModel(id: 'deepseek/deepseek-v4-pro'),
    CcModel(id: 'deepseek/deepseek-v4-flash'),
    // Kimi
    CcModel(id: 'moonshotai/Kimi-K2.6'),
    CcModel(id: 'moonshotai/Kimi-K2.5'),
    // GLM
    CcModel(id: 'zai-org/GLM-5.1'),
    CcModel(id: 'zai-org/GLM-5'),
    // MiniMax
    CcModel(id: 'MiniMaxAI/MiniMax-M3'),
    CcModel(id: 'MiniMaxAI/MiniMax-M2.7'),
    CcModel(id: 'MiniMaxAI/MiniMax-M2.5'),
    // Qwen
    CcModel(id: 'Qwen/Qwen3.6-Max-Preview'),
    CcModel(id: 'Qwen/Qwen3.6-Plus'),
    CcModel(id: 'Qwen/Qwen3.7-Max'),
    // Step
    CcModel(id: 'stepfun/Step-3.7-Flash'),
    CcModel(id: 'stepfun/Step-3.5-Flash'),
    // Xiaomi
    CcModel(id: 'xiaomi/mimo-v2.5-pro'),
    CcModel(id: 'xiaomi/mimo-v2.5'),
    // Gemini
    CcModel(id: 'google/gemini-3.5-flash'),
    CcModel(id: 'google/gemini-3.1-flash-lite'),
  ];
}

class CcModel {
  const CcModel({required this.id});

  final String id;

  Map<String, dynamic> toJson(int created) => {
    'id': id,
    'object': 'model',
    'created': created,
    'owned_by': 'command-code',
  };
}