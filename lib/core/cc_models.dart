/// 模型目录:硬编码兜底列表 + Provider API 动态拉取的缓存参数。
class CcModels {
  CcModels._();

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