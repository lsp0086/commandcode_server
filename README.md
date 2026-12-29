# commandcode_server

Command Code 本地代理服务(Flutter 桌面应用,macOS / Windows / Linux)——
[commandcode-proxy](https://github.com/MAXeaglet/commandcode-proxy) 的可视化版本:
把一堆 Command Code API Key(`user_` 开头)放进界面里的 Key 输入框,应用在本地起一个
**OpenAI / Anthropic / Responses 三协议兼容的固定地址服务**,任何软件只要填死地址和
固定 Key 就能用。

- **协议完整复刻 Node 版**:OpenAI Chat Completions + Anthropic Messages +
  OpenAI Responses(Codex 等),流式/非流式、工具调用、多模态图片输入、
  reasoning_effort、CC 9 键信封、设备指纹派生、lifecycle/session、版本漂移告警。
- **Key 池自动轮换重试**(参考 `nim_server` 的重试逻辑):5xx / 超时 / 网络错误换 Key
  重试到耗尽;**池中只有 1 个 Key 时 429 直接失败**(换无可换,重试只会再吃一次限流);
  多 Key 时 429 强制换 Key 重试(冷却按 CC 的 5 小时 / daily / weekly 窗口,最长 7 天,
  **只挡付费模型**);401/403 冷却 10 分钟;额度类 400(insufficient credits 等)
  冷却 30 分钟并换 Key;请求级 4xx 直接失败,不再空转重试。
- **可视化**:服务 / 密钥 / 模型 / 日志四个页签;肉眼可见的 Key 输入框、
  模型拉取、Switch 模型切换(一个别名两个目标,拨动即切换)、别名表、
  每 Key 的状态与冷却倒计时、运行统计、实时日志。
- **默认端口 8001**,固定 Key 首次启动自动生成(界面可改可复制)。

## 快速开始

```bash
flutter pub get
flutter run -d macos      # 或 windows / linux
```

在「密钥」页粘贴 `user_` 开头的 Command Code Key(每行一个),回「服务」页点「启动服务」。

无界面模式(服务器 / Docker / CI):

```bash
dart run bin/serve.dart --port 8001 --keys user_xxx,user_yyy
# Key 也可用环境变量:CC_KEYS="user_a user_b"
```

## 客户端接入(固定地址 + 固定 Key)

| 项 | 值 |
| --- | --- |
| Base URL | `http://127.0.0.1:8001/v1`(Anthropic SDK 去掉末尾 `/v1`) |
| API Key | 界面「服务」页显示的固定 Key(`sk-cc-...`,可修改) |

```bash
curl http://127.0.0.1:8001/v1/chat/completions \
  -H "Authorization: Bearer sk-cc-你的固定Key" \
  -H "Content-Type: application/json" \
  -d '{"model":"deepseek/deepseek-v4-flash","messages":[{"role":"user","content":"hi"}]}'
```

接口:`POST /v1/chat/completions`、`POST /v1/messages`、`POST /v1/responses`、
`GET /v1/models`、`GET /local/stats`、`GET /local/virtual-models`、`GET /health`(免鉴权)。
除 `/health` 外都需要 `Authorization: Bearer <固定Key>`。

## 配置(~/.commandcode_server/config.json)

| 字段 | 默认 | 说明 |
|---|---|---|
| `host` / `port` | `127.0.0.1` / `8001` | 监听地址与端口 |
| `apiKey` | 随机生成 | 对客户端暴露的固定 Key |
| `keys` | `[]` | Command Code Key 池(`user_` 开头,界面录入) |
| `maxAttempts` | `10` | 每请求最大尝试次数 |
| `retryIntervalSeconds` | `1` | 重试间隔 |
| `switchKeyOnRetry` | `true` | 重试时换 Key(关闭后仅 429 仍强制换;单 Key 时 429 直接失败) |
| `maxConcurrentRequests` | `64` | 并发上限(超限排队 20s 后回 429) |
| `maxInFlightPerKey` | `1` | 单 Key 并发 |
| `streamIdleSeconds` / `nonStreamIdleSeconds` | `30` / `90` | 流式:静默告警阈值 —— 上游静默超过它只记日志 + 继续每 5s 保活等待(联网搜索 / 长思考可达数分钟),连续静默超过硬上限(默认 `10×`,限制在 15~60 分钟)才回 429;非流式:超过即回 429 |
| `cliMode` / `cliSessionMode` | `agent` / `interactive` | CC 信封 mode / lifecycle mode |
| `emptySystemPlaceholder` | `true` | 无 system prompt 时发空格占位,阻止上游注入约 7.5K token 默认提示词 |
| `zdr` | `false` | 给 CC 上游请求附加 `x-cmd-zdr: 1` |
| `fingerprintSalt` | `""` | 设备指纹盐(成批更换所有 Key 的设备身份) |
| `deviceProjectDir` | `""` | 伪装的项目目录(留空用内置 Windows 路径) |
| `upstreamProxy` | `""` | 发往 CC 上游的 HTTP 代理(`http://127.0.0.1:7890`;**dart:io 不支持代理鉴权**) |
| `virtualModels` / `switchAlias` / `switchOptions` / `switchActiveIndex` | 见界面 | 虚拟模型表与 Switch 模型 |

## 重试策略(与 Node 版的差异)

| 场景 | 行为 |
|---|---|
| 2xx | 流式透传给客户端 |
| **429,池中 1 个 Key** | **直接失败**(429 + 上游错误体透传),不重试 |
| 429,多 Key | 标记冷却并**强制换 Key** 重试。冷却取上游 `error.rateLimit.window` + `.reset`(5 小时 / daily / weekly,最长 7 天),缺失时按文案只认 weekly/daily,其余回 5 小时;**冷却只挡付费模型,免费模型照用** |
| 401/403 | 冷却 10 分钟(整个 Key 停用),按设置换 Key 重试 |
| 400 额度/套餐类 | `insufficient credits` / `Premium credits exhausted` / `Model not in plan` → 冷却 30 分钟并换 Key;池里没有可用 Key 时立即失败 |
| 其余 4xx(400/404/422) | **立即失败**(请求本身有问题,换 Key 一定复现),不冷却、不打满重试 |
| 5xx / 超时 / 网络错误 | 按设置换 Key 重试 |

## 反检测(与 Node 版逐字段对齐)

- **设备指纹**:每 Key 首次请求前 `POST /v1/fingerprint/record`,信号值
  (MachineGuid 形状 / MAC / `DESKTOP-xxxxxx` 主机名 / git 邮箱)由 API Key
  **确定性派生**(sha256),并按 CLI 算法哈希 —— 同一 Key 永远报告同一台设备。
- **Lifecycle**:Key 初始化时并行 `POST /v1/lifecycle-events`
  (`cli_session_exists`),与生成请求共用 `User-Agent: cli`。
- **Session ID**:客户端带 session header 时优先;否则按请求内容确定性派生
  (sha1 → UUID)。信封 `threadId` 仅在合法 UUID 时插入。
- **版本号**:`x-command-code-version` 报实际实现的协议版本(1.96.2);
  启动时查 npm registry,**漂移只告警、不自动改**。
- **CLI 信封**:9 键(config / memory / taste / skills / permissionMode /
  threadId / mode / promptCache / params),`x-cli-environment: production`、
  `x-project-slug`、`x-taste-learning`、`traceparent` 全量对齐。

## 测试

```bash
dart test          # core 单测 + 假上游端到端(含单 Key 429 直失败)
```

## 应用图标

- **设计源**:`assets/icon/app_icon.svg` —— 深色圆角底 + 蓝色闪电 + CC 字样,
  配色取自 `lib/ui/theme.dart`。
- **主图**:`assets/icon/app_icon.png`(1024×1024,PIL 从等价参数栅格化)。
- 重新生成平台图标:

```bash
# macOS + Windows(从主图)
dart run flutter_launcher_icons
# Linux(自动内嵌,幂等)
dart run tool/embed_linux_icon.dart
```

## 免责声明

本项目仅供**学习和研究**使用,与 Command Code 无任何关联。Key 只在本机流转,
不会上传;请遵守 Command Code 服务条款,调用频率与正常 CLI 使用保持一致。