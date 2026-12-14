# AppleMTDeepLX

将本地翻译以 **DeepLX 兼容的 HTTP API** 提供给陪读蛙、沉浸式翻译等客户端。默认使用 **AppleMT**（macOS 系统翻译）；在 Apple 芯片 Mac 上也可启用 **LLMMT**，使用 Hy-MT3 等本地 MLX 模型按风格和术语翻译，或开启兼容 OpenAI 的文本接口。

- 原生实现：SwiftUI + Network.framework + Translation
- 菜单栏常驻（仅在设置窗口打开时短暂显示 Dock 图标）
- 同时兼容 DeepLX `free`、`v1` 与 DeepL 官方 `v2` 三套接口格式
- 并发排队、超时控制、可选鉴权、局域网访问开关
- 内置自动更新（Sparkle，基于 GitHub Releases）

> 开发者：CKylinMC ｜ [已发布版本](https://github.com/CKylinMC/AppleMT2DLXAPI/releases) ｜ Bundle ID：`in.ckyl.applemtdeeplx`

---

## 系统要求

- **macOS 26.0 及以上**（依赖 Translation 框架的无头会话 API）
- AppleMT 首次翻译某语言对时，系统可能提示下载语言包。LLMMT 首次启用需下载约 1 GB 权重。资源就绪后，两种引擎均可离线处理译文。

## 安装与首次启动

1. 将 `AppleMTDeepLX.app` 拖入"应用程序"文件夹（开机自启动需要稳定路径）。
2. 启动应用后，菜单栏出现翻译图标（💬），图标右下角小圆点指示服务状态（绿：运行中，红：已停止），无 Dock 图标。
3. 点击菜单栏图标 → **启动服务**（或在"设置"中打开）。打开设置窗口时 Dock 图标出现，关闭窗口后消失，应用继续驻留菜单栏。
4. 建议先做一次测试翻译，触发并同意系统语言包下载：

```bash
curl -s http://127.0.0.1:10825/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"Hello, world!","target_lang":"ZH"}'
```

成功时返回：

```json
{
  "alternatives": null,
  "code": 200,
  "data": "你好，世界！",
  "id": 1779423094485,
  "method": "Free",
  "source_lang": "EN",
  "target_lang": "ZH"
}
```

## 菜单栏菜单

| 菜单项 | 说明 |
| --- | --- |
| 启动服务 / 关闭服务 | 按当前状态动态显示，切换 HTTP 服务 |
| 复制地址 | 复制 `http://127.0.0.1:<端口>/translate` 到剪贴板 |
| 检查更新… | 检查并安装新版本（基于 GitHub Releases） |
| 设置… | 打开设置窗口（侧栏分页） |
| 退出 | 退出应用（服务随之停止） |

> 关于信息与应用版本号位于设置窗口侧栏最下方，该处也提供一键彻底退出按钮。

## 设置说明

**从 1.x 升级：** AppleMT 默认继续工作，现有端口、密钥、语言规则和客户端连接保持原样。AppleMT 不加载 LLMMT 权重或规则。

| 设置项 | 默认值 | 说明 |
| --- | --- | --- |
| 启动服务 | 关 | 启动/关闭本地 API 服务 |
| 端口 | `10825` | 监听端口（与 DeepLX 官方默认一致） |
| 自动选择端口 | 开 | 端口被占用时自动向上探测空闲端口并回写 |
| 允许局域网访问 | 关 | 关：仅监听本机回环；开：监听 0.0.0.0（建议同时开鉴权） |
| 并发任务数 | `10` | AppleMT 同时在途的翻译批次数；LLMMT 单并发 |
| AppleMT 翻译超时 | `10` 秒 | 排队 + 翻译的总时限，超时返回 429 |
| 同语原样返回 | 开 | 源语言已确定且与目标相同时返回原文 |
| 中文简繁转换 | 关 | 中文到中文时按目标转换简繁，优先于同语原样返回 |
| 启用鉴权 | 关 | 开启后 DeepLX 翻译请求需携带自定义 API 密钥 |
| 开机自启动 | 关 | 基于系统登录项，首次需在系统设置中批准 |
| 自动检查更新 | 开 | 定期经 appcast 检查新版本（可在菜单栏手动检查） |
| 接收测试版更新 | 关 | 开启后订阅 beta 通道的预发布版本 |

### 启用 LLMMT 与管理模型

1. 在「设置 → 翻译」选择 **LLMMT**。首次使用请点「下载模型」，已有 2.0.0 权重会直接自检。等待期间 AppleMT 继续服务。
2. 「浏览和管理模型…」可搜索 Hugging Face 公开模型或直接输入 `组织名/模型名`。默认筛选翻译用 MLX 模型；查找 Qwen 等对话模型时切换到「通用对话」。浏览和下载需要联网；已安装模型可离线使用。
3. 预检查核对架构和文件，本机加载、自检通过后才可使用。可保留多个模型，选中后点「设为默认」。重新下载先验证新文件再替换旧版。切换引擎、恢复内置模型、应用升级均保留已下载文件。仅在确认删除时移除对应模型。

### 风格、规则与缓存

- 菜单栏「翻译风格」和设置页同步切换，新请求立即生效。在「风格与规则…」里可以复制内置提示词，另存为自定义风格。
- 风格、全局提示和命中的条件提示会一起发送。条件支持普通文本和正则，例如 `(?i)parent\s+constraint`。「试译草稿」直接使用当前编辑的规则，展开诊断可看高亮命中、实际提示和因预算省略的条目。
- 指定译文（如 `BlendShape` → `混合形状`）供模型参考。要精确保留 `Agent`、`agents` 等词形，选择「术语表 → 添加术语 → 正则」，填写 `(?i)\bagents?\b`，处理方式选「保留原文」。保护优先于重叠的指定译文，多个保护按列表顺序匹配。
- 仅 LLMMT 的三条 DeepLX 翻译路由默认使用内存缓存。相同原文、顺序、源和目标语言的成功结果保留 2 小时，命中不续期。容量 64 MiB，满后先淘汰最久未使用的条目。规则、风格、默认模型和显式源语言开关变更时清空，退出即清空，也可从菜单栏或设置页手动清空。试译和 Chat 接口始终实时生成。

LLMMT 优先使用客户端指定的目标语；省略或传 `AUTO` 时，跟随运行服务的 Mac 用户的系统首选语言（如简体中文或繁体中文）。AppleMT 的启用语言、默认与强制语言、自动规则和结果处理开关仍只用于 AppleMT。LLMMT 可在已确认中文、只需简繁转换时直接转换，其余有文字段由模型翻译。

- **源语言：**「向模型传递显式源语言」默认关闭。开启后，只有请求明确传入源语言时才会加入模型指令；省略或传 `AUTO` 时由模型判断。
- **术语范围：** 以葡语为例，`PT` 只匹配未指定地区的葡语，`PT-*` 匹配已知地区变体，`PT-PT` 和 `PT-BR` 分别精确匹配。每条命中的术语只占一条提示，列出本段所有不同的命中词面。词条重叠时可以同时加入提示。
- **翻译队列：** 同时执行 1 个请求，最多等待 16 个。排队默认 10 秒，出队后另有 30 秒执行（含预处理、模型载入、推理和重试）。两项均可在 1–60 秒内独立设置。连接重置、读写错误或超时会取消请求。客户端只关闭写方向时，仍会收到已收齐请求的响应。队列满或超时且连接仍在时返回 `429` 和 `Retry-After: 1`。

## API 文档

### OpenAI 兼容文本接口（可选）

选择 LLMMT 并准备好模型，启动服务，在「设置 → OpenAI 接口」开启 Chat Completions。端口和局域网范围与 DeepLX 共用，鉴权独立设置。选择 API Key 后，客户端使用 `Authorization: Bearer <key>`。若允许局域网访问，建议先配置密钥。

- Base URL：`http://127.0.0.1:10825/v1`（按设置页实际端口填写）。
- `GET /v1/models`：查看本机可用模型 ID。请求点名其他模型时，单一推理队列按需切换，DeepLX 默认选择保持不变。
- `POST /v1/chat/completions`：使用仓库名直接调用模型，支持文本多轮、`temperature`、`top_p`、`max_tokens` 或 `max_completion_tokens`。翻译专用模型的通用对话能力有限。
- 在模型 ID 后加 `:translate` 使用规则翻译，取最后一条 user 消息为正文，system/developer 内容为补充要求，可附加 `source_lang` 和 `target_lang`。生成参数沿用应用的翻译策略。
- 默认一次性返回。设置 `stream: true` 开启 SSE；原始推理逐步输出，规则翻译在各段通过格式校验后输出。`stream_options.include_usage` 可请求统计。当前仅支持文本 Chat Completions。

本机免鉴权示例：

```bash
curl -N http://127.0.0.1:10825/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"PageEcho/Hy-MT3-1.8B-MLX-4bit:translate","messages":[{"role":"user","content":"Coding agents are becoming runtimes."}],"target_lang":"ZH","stream":true}'
```

### DeepLX 端点一览

| 端点 | 方法 | 协议 | 说明 |
| --- | --- | --- | --- |
| `/translate` | POST | DeepLX free | 单文本翻译 |
| `/v1/translate` | POST | DeepLX v1 | 与 free 相同格式 |
| `/v2/translate` | POST | DeepL 官方 v2 | 文本数组，JSON 或表单提交 |
| `/` | GET | — | 服务健康信息 |

### 请求参数（三端点通用）

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `text` | string（v2 也接受字符串数组） | 是 | 待翻译文本 |
| `target_lang` | string | AppleMT 未设默认输出时必填 | 目标语言码，如 `DE`、`EN-US`、`ZH`、`ZH-HANT`，或 `auto` |
| `source_lang` | string | 否 | 源语言码；`auto` 或省略时自动检测 |

语言码大小写不敏感。`EN`/`PT` 作目标时分别解析为 `EN-US`/`PT-BR`；`ZH-HANS` 等价于 `ZH`。

### 何时原样返回或转换

以下为 AppleMT 的规则。LLMMT 同样保留纯符号、数组顺序与空文本校验，并按上述独立语言策略处理有文字的段落。

- **数字、符号、空白、表情**：非空字符串只要没有 Unicode 字母，就原样返回。v2 每一项单独判断，结果保持输入顺序；`""` 沿用空文本校验。
- **同语**：请求指定、检测确认或管理员强制设定的源语言与目标相同时，默认返回原文。关闭同语直出或源语言来自回退时，沿用已有的默认输出回退与翻译流程。
- **中文简繁**：在「设置 → 翻译」开启「中文简繁转换」，`ZH` / `ZH-HANS` 输出简体，`ZH-HANT` 输出繁体。本地转换无需 Apple 翻译语言包。
- **AUTO**：按规则顺序选首个匹配的跨语或简繁转换目标；没有这类目标时，使用首条满足直出条件的同语规则。

直出和简繁转换使用常规成功响应，跳过翻译队列。v2 混合批次只将需要翻译的条目送入队列。

### free / v1 响应

```json
{
  "alternatives": null,
  "code": 200,
  "data": "Hallo Welt",
  "id": 1779423094485,
  "method": "Free",
  "source_lang": "EN",
  "target_lang": "DE"
}
```

### v2 响应

```json
{
  "translations": [
    { "detected_source_language": "EN", "text": "Hallo Welt" }
  ]
}
```

### DeepLX 鉴权（开启后）

三种携带方式任选其一：

```bash
# 1. Bearer 头（DeepLX 风格）
curl -H 'Authorization: Bearer your_key' ...

# 2. DeepL-Auth-Key 头（DeepL 官方 v2 客户端风格）
curl -H 'Authorization: DeepL-Auth-Key your_key' ...

# 3. URL 参数
curl 'http://127.0.0.1:10825/translate?token=your_key' ...
```

### 错误码

| 状态码 | 含义 |
| --- | --- |
| `200` | 翻译、简繁转换或原样返回成功 |
| `400` | 语言码非法 / 请求体不合法（响应附合法语言码列表） |
| `401` | 鉴权失败（密钥缺失或错误） |
| `404` | 文本为空 |
| `429` | 队列已满或请求超时（附 `Retry-After: 1`） |
| `503` | Apple 语言包未安装 / 引擎或模型无法完成翻译 |

错误响应统一为：`{"code": <状态码>, "message": "<说明>"}`。

## 客户端配置示例

### curl

```bash
# DeepLX free 格式（自动检测源语言）
curl -s http://127.0.0.1:10825/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"Good morning","target_lang":"DE"}'

# DeepL 官方 v2 格式（表单）
curl -s http://127.0.0.1:10825/v2/translate \
  -d 'text=Hello&text=World&target_lang=ZH'

# 开启「中文简繁转换」后，返回「繁体中文」
curl -s http://127.0.0.1:10825/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"繁體中文","source_lang":"ZH","target_lang":"ZH-HANS"}'
```

### 陪读蛙（Read Frog）

- BaseURL：`http://127.0.0.1:10825`（应用会自动补全 `/translate`）
- API Key：未开启鉴权时留空；开启后填入设置中的密钥

### 其他 DeepLX 客户端

填写 `http://127.0.0.1:10825` 作为 DeepLX 服务地址即可；支持 `?token=` 或 `Bearer` 鉴权的客户端可直接对接。

## FAQ

**端口被占用怎么办？**
开启"自动选择端口"后会自动探测空闲端口；也可在设置中手动改端口，从菜单栏"复制地址"获取最新地址。

**返回 503 提示语言包未安装？**
打开系统"翻译"App 或在设置中做一次翻译，按系统提示下载对应语言包后重试。

**如何更新到新版本？**
菜单栏点击“检查更新…”，或在设置“通用”页确认已开启“自动检查更新”。首次从 Release 下载的 zip 若被 Gatekeeper 拦截，右键应用选择“打开”即可；若仍被拦截，可移除隔离属性：`xattr -dr com.apple.quarantine /Applications/AppleMTDeepLX.app`。

**局域网设备无法访问？**
默认仅监听本机回环。在设置中开启"允许局域网访问"，并建议同时开启鉴权。

**为什么要求 macOS 26？**
无头翻译会话 API（`TranslationSession.init(installedSource:target:)`）自 macOS 26 起可用。

---

开发与构建请参阅 [Development.md](Development.md)。
