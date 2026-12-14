# AppleMTDeepLX 开发文档

面向开发者的构建、调试、打包与测试说明。

## 环境要求

| 依赖 | 版本 | 说明 |
| --- | --- | --- |
| macOS（运行发布包） | 26.0+ | Translation 无头会话 API 的硬性要求 |
| Xcode（完整源码构建） | Swift 6.3+ | 锁定的 MLX 依赖要求。推荐 CI 使用的 [Xcode 26.6](https://developer.apple.com/documentation/xcode-release-notes/xcode-26_6-release-notes)（构建主机需 macOS 26.2+） |
| Metal Toolchain | 与 Xcode 对应 | 编译 LLMMT 所带的 MLX Metal 着色器 |
| xcodegen | CI 固定 2.46.0 | 生成 `.xcodeproj`；本地建议使用同版本 |

## 目录结构与模块职责

```
├── project.yml                      # XcodeGen 工程定义（版本、依赖与辅助进程打包）
├── Package.resolved                 # Swift 包直接及传递依赖的锁定版本
├── Makefile                         # generate / build / test / release / run / clean / bump
├── bump                             # 版本管理命令入口（推荐，支持全部参数）
├── appcast.xml                      # Sparkle 更新源初始模板（正式内容由 release 分支维护）
├── scripts/
│   ├── bump.sh                      # 版本计算、写入、提交与打 tag
│   ├── release-notes.sh             # Conventional Commits 分类更新日志
│   ├── update-appcast.sh            # appcast.xml 条目插入/去重
│   ├── publish-appcast.sh           # 仅更新 release 分支的 appcast.xml
│   └── sign-release.sh              # 分发前统一 adhoc 深重签（CI 与本地共用）
├── .github/workflows/release.yml    # PR 构建验收；受信 tag 签名与发布
├── Resources/
│   ├── Info.plist                   # LSUIElement、版本、zh-Hans
│   └── Assets.xcassets              # 应用图标
├── Sources/LLMMTWorker/             # 仅辅助进程链接 Swift MLX 和分词器
├── Sources/LLMMTShared/             # 标准输入/输出的结构化请求、结果
└── Sources/AppleMTDeepLX/
    ├── App/                         # 入口与编排
    │   ├── AppleMTDeepLXApp.swift   # @main：MenuBarExtra（label 叠加服务状态圆点）
    │   ├── AppDelegate.swift        # 激活策略切换（窗口开 .regular / 关 .accessory）
    │   ├── SettingsWindowController.swift  # 自管设置窗口：固定尺寸、不可缩放/全屏
    │   ├── UpdaterAccess.swift      # Sparkle 更新器包装（@Observable 环境注入载体）与通道代理
    │   └── AppState.swift           # 组合各模块；配置变更 → 服务热重启
    ├── Settings/                    # 配置与登录项
    │   ├── AppSettings.swift        # 配置模型与校验
    │   ├── SettingsStore.swift      # @Observable + UserDefaults(JSON) 持久化
    │   └── LoginItemManager.swift   # SMAppService.mainApp 封装
    ├── Translation/                 # 翻译引擎
    │   ├── LanguageCodes.swift      # DeepL 码 ↔ Locale.Language 映射与校验
    │   ├── LanguagePolicy.swift     # 语言策略：启用列表/默认语言/强制开关
    │   ├── ChineseScript.swift     # Foundation/ICU 简繁转换
    │   ├── LanguageSupportProbe.swift    # 系统语言包安装状态探测（仅设置界面）
    │   ├── SourceLanguageDetector.swift  # NLLanguageRecognizer 源语言检测
    │   ├── TranslationEngineError.swift  # 带 HTTP 语义的错误类型
    │   ├── TranslationSessionPool.swift  # 会话池（LRU 8 对 / 空闲 10 分钟）
    │   ├── TranslationSession+Sendable.swift
    │   ├── TranslationScheduler.swift    # AppleMT 并发、FIFO 队列、超时与合批
    │   └── LLM/                         # LLMMT 切换、模型存储、队列、翻译与格式保护
    ├── Server/                      # HTTP 服务（Network.framework）
    │   ├── HTTPMessage.swift        # 请求/响应模型与序列化
    │   ├── HTTPParser.swift         # 增量状态机解析器
    │   ├── HTTPConnection.swift     # 连接循环：keep-alive、双超时
    │   ├── HTTPServer.swift         # NWListener 生命周期、端口探测
    │   └── Router.swift             # O(1) 路由表
    ├── Protocol/                    # DeepLX 协议适配
    │   ├── DeepLXModels.swift       # 请求/响应 DTO（snake_case）
    │   └── DeepLXHandler.swift      # 校验、调度、错误码映射
    ├── Auth/AuthGuard.swift         # Bearer / DeepL-Auth-Key / ?token=
    ├── Observability/ServerStats.swift
    └── UI/                          # 菜单栏、设置窗口（侧栏分页）、状态面板、关于
```

依赖方向单向：`UI → AppState → {HTTPServer, Scheduler, SettingsStore}`；
`Router/Handler → Scheduler 接口`；HTTP 层不感知翻译，引擎层不感知 HTTP。

## 构建

```bash
brew install xcodegen          # 首次
xcodebuild -showComponent MetalToolchain
# 缺少 Metal 组件时运行：xcodebuild -downloadComponent MetalToolchain
make build                     # = xcodegen generate + xcodebuild (Debug)
make test                      # macOS 路由与语言策略回归（无需语言包）
make release                   # Release 构建
make run                       # 构建并启动应用
make clean                     # 清理派生数据与工程文件
./bump --dump                  # 查看当前版本（版本管理见下文）
```

产物位置：`.build-derived/Build/Products/<Configuration>/AppleMTDeepLX.app`。

## 调试要点

- **必须在本机运行**：Translation 框架不支持模拟器。
- `xcodebuild` 日志可用 `os_log` 过滤：subsystem 统一为 `in.ckyl.applemtdeeplx`，
  分类：`Scheduler` / `SessionPool` / `HTTPServer` / `HTTPConn` / `DeepLX` / `LanguageDetect`。
  ```bash
  log stream --predicate 'subsystem == "in.ckyl.applemtdeeplx"' --info --debug
  ```
- 首次翻译新语言对时系统可能弹出语言包下载授权，属预期行为。
- 修改 `project.yml` 后需重新 `make generate`。该命令将仓库的 `Package.resolved` 带入生成的工程；
  更新依赖时同步更新锁文件。

## 关键实现约定

- **Swift 6 严格并发**：引擎与调度器为 actor；HTTP 层状态仅在专用串行队列访问；
  `TranslationSession` 通过调度器的"同语言对串行 + 并发上限"保证单会话单在途批次，
  故标注 `@unchecked Sendable`（见 `TranslationSession+Sendable.swift`）。
- **超时**：覆盖排队与执行全周期；执行中超时由看门狗调用 `session.cancel()` 打断。
- **合批**：出队时合并队头连续同语言对作业（≤16 条文本）为一次 `translations(from:)`。
- **端口回写防环**：自动选端口成功后先更新 `appliedServerSnapshot` 再回写设置，
  避免 `onChange` 触发重复重启（见 `AppState.applyServerState`）。
- **AppleMT 语言策略**：启用列表/默认语言/强制开关由 `LanguagePolicy` 集中承载，在
  `DeepLXHandler.runAppleMT` 解析；请求级生效，变更无需重启服务、
  不重建会话池（不在 `serverEquals` 字段内）。`enabledLanguages` 空集 = 全部启用；
  “相同语言”比较统一用 `Locale.Language.minimalIdentifier`（与会话池 PairKey 一致）；
  启用匹配按基础语言码两级规则（启用 EN 覆盖 EN-US）。显式请求被禁用语言 → 400；
  检测出的输入语言不可用 → 回退默认输入语言（未设置时保持存量 EN 回退）。
  设置界面的“未安装”标注为按参考语言对探测的启发式提示，运行时权威校验仍在
  `TranslationSessionPool.createSession`。
- **直出与转换**：鉴权及请求校验沿用原规则。非文字项原样回填并排除在源语言检测之外；
  全部为非文字时使用已指定或默认的源语言。剩余条目按请求级源语言处理，依次判断中文简繁转换、同语直出或入队翻译。
  同语直出使用显式指定、有效检测或强制默认的源语言；源语言回退值仍参与 AUTO 语言条件和后续翻译。
  AUTO 选择首个匹配的跨语或简繁目标，首个可直出的同语目标留作兜底。
  队列统计仅记录进入调度器的作业，纯直出和纯转换请求跳过调度器。
- **设置向后兼容**：`AppSettings` 手写 `init(from:)`（extension），新字段
  `decodeIfPresent` + 默认值，旧版 `settings.v1` JSON 缺键不抛错；新增设置字段时
  必须同步扩展手写解码，否则 `SettingsStore` 会静默重置全部配置。

### LLMMT 的本地模型与请求生命周期

- 引擎偏好、准备暂停状态和术语规则分别保存在独立的 UserDefaults 键。保持 `settings.v1` 中的 AppleMT 和服务字段不变。选中 LLMMT 后，准备完成前继续用 AppleMT；HTTP 请求捕获实际引擎、鉴权、超时和规则快照。
- 设置页试译沿用实际引擎和语言策略。回退至 AppleMT 时，试译使用独占会话，不进入 HTTP 队列；取消或关闭只停止本次试译。
- 选择 LLMMT 和应用启动仅做本机检查。手动下载时固定 revision，内置模型复用 2.0 目录；其他模型按仓库分目录存放。首次下载或删除后重下，先保存本次 revision、文件清单与架构并清除验证标记，重启后据此定位 `.<revision>.partial` 续传。重新下载已安装模型时，保留原记录直到替换成功。
- 下载时核对文件大小及清单提供的 SHA-256，权重必须有校验值。暂存目录实际加载与生成验证后再原子安装。模型与 Swift MLX 运行时分别版本化；程序包只包含运行时。现行路径为 `~/Library/Application Support/AppleMTDeepLX/Models/`。
- 浏览模型时按文件清单、响应头和实际接收量限制元数据。搜索结果上限 2 MiB，仓库清单与 `tokenizer_config.json` 各 4 MiB，`config.json` 1 MiB，分片索引 8 MiB。README 仅取前 32 KiB 生成摘要。单个仓库超限时跳过该项，继续检查其他候选。
- 已安装模型复检期间暂停对外提供，自检总时限 60 秒。排队超时或队列已满时保留原验证记录，已通过翻译验证的默认模型恢复 LLMMT 服务，可手动重试。执行超时、加载或文本生成失败时撤销并持久化两项验证状态；仅翻译自检失败时保留原始聊天。默认模型失效时 DeepLX 回退 AppleMT。主动取消复检或暂存替换失败保留旧版验证记录。
- 模型辅助进程由 LLMMT 队列按需启动。Swift 处理段落、原始 HTML/Markdown 标记、代码片段、换行、`%%` 与占位符。单个作业超时后会停止辅助进程；空闲 30 秒、切回 AppleMT 后也会卸载。模型输出和提示均不写入普通日志。
- 最多 64 条术语和条件规则，单字段 1024 字节，正则最多 256 字节、每分支至多一个可变重复。条件缺少匹配方式时沿用 2.0 的正则语义，连续空格可作正则；普通文本条件须含非空白字符。匹配仅扫描当前段的可译正文；超过 4096 个 UTF-16 单元时跳过本段匹配。原样保护术语和具名、带编号参数可在同一结构区域内换序，标记必须各出现一次；标签、代码和匿名格式参数维持原顺序。可选提示预算按术语、条件、本次补充、风格、全局、参考上下文分配；输入仍超出模型限制时返回 503。
- DeepLX 通过鉴权及语言校验后按请求快照查询进程内缓存。仅当缓存键、排队时限和执行时限都相同时才合并在途请求，单个等待者取消只移除对应等待者。规则和模型变更或手动清空切换缓存代次。试译和 Chat 请求绕过缓存。
- 缓存容量 64 MiB。字典索引与双向链表维护 LRU，命中和新增都移至最近使用端，超出容量时从另一端逐条淘汰。结果从首次成功起保留两小时，命中、修改超时或其他同键作业完成均不刷新期限。
- Chat 复用单并发队列。Worker 按目录切换，管道传递 JSON 行；文本增量使用 delta 帧。规则翻译按约 8 KiB 合并连续的本地输出，进入模型前先发完余量，译文逐段校验后立即发送。两种模式均在推理结束时释放模型租约，再发送结束原因、可选 usage 和 `[DONE]`。
- HTTP 层收到首个增量再发出分块 SSE 响应。每次写入独立等待 Network.framework 的 `contentProcessed` 回调，最多 30 秒，覆盖正文、结束帧和 HTTP 零长度分块。写入超时直接关闭连接并唤醒等待者；两次写入之间的模型生成仍按作业执行时限处理。常规请求沿用 Content-Length。
- 实机 SDK 检查：开启本地兼容接口后运行 `uv run --with openai python Tests/llm-chat-smoke.py http://127.0.0.1:10825/v1`，按需指定 `--model 组织名/模型名`；鉴权开启时由环境变量 `APPLEMT_CHAT_KEY` 提供密钥。脚本验证确定性文本和增量拼接，建议用内置模型。
- `make test` 不依赖模型。验证已下载权重时，可运行 `python3 Tests/llm-runtime-benchmark.py <模型目录> --worker <LLMMTWorker 路径>`；省略 `--worker` 用固定的 Python 模型库做开发对照。首译使用确定性生成，格式校验失败才采样重试；`--sample-long` 可单独测重试的生成速度。

## 打包与分发

正式发布走上述 tag 触发的自动流水线；以下仅供本地手工分发参考。

```bash
make release
bash scripts/sign-release.sh .build-derived/Build/Products/Release/AppleMTDeepLX.app   # 分发前必须统一重签（原因见“签名说明”）
```

分发方式（按正式程度递增）：

1. **本地自用**：直接使用 `.build-derived/Build/Products/Release/AppleMTDeepLX.app`
   （ad-hoc 签名，仅本机可用）。
2. **压缩分发**：
   ```bash
   cd .build-derived/Build/Products/Release
   ditto -c -k --keepParent AppleMTDeepLX.app AppleMTDeepLX-1.0.0.zip
   ```
3. **DMG**：
   ```bash
   hdiutil create -volname AppleMTDeepLX -srcfolder AppleMTDeepLX.app \
     -ov -format UDZO AppleMTDeepLX-1.0.0.dmg
   ```

## 版本管理与发布

### 版本单一事实来源

`project.yml` 的 `MARKETING_VERSION`（展示版本）与 `CURRENT_PROJECT_VERSION`（构建号，
Sparkle 以此比较新旧）。`Info.plist` 版本键为构建期插值（`$(MARKETING_VERSION)`），
勿手工改版本。每次 bump 两个字段同步变更，构建号必 +1（否则客户端检测不到更新）。

### bump 命令

```bash
./bump                    # patch +1：1.0.0 -> v1.0.1；当前为 beta 时定稿（去后缀）
./bump minor              # 1.0.0 -> v1.1.0
./bump major              # 1.0.0 -> v2.0.0
./bump --beta             # 1.0.0 -> v1.0.1-beta.1；已是 beta 时递增 -beta.N
./bump v2.0.0-beta.2      # 指定版本（可带 v 前缀与 beta 后缀，自动识别）
./bump --dump             # 仅输出当前版本号
./bump --no-commit        # 写入但不自动 commit（需同时 --no-tag）
./bump --no-tag           # 不创建 tag
./bump --help             # 帮助
```

macOS 自带 GNU Make 3.81 会把 `--` 开头参数当作自身选项，因此带旗标的调用请用
`./bump`（或 `make bump -- --beta` 形式）；`make bump minor` 等无旗标形式可直接用。

默认行为：写入 project.yml → `chore(release): vX.Y.Z` 提交 → 打 tag `vX.Y.Z`。
防呆：脏工作区拒绝执行、拒绝降级/重复版本、tag 已存在报错。

通过 PR 更新版本时，用 `./bump minor --no-commit --no-tag`（补丁版把 `minor` 换成 `patch`）。
审核合并后，在远端 `main` 上对应的发布提交创建 tag，只推送本次版本的 tag。

### 发布流水线（GitHub Actions）

PR 在只读作业中运行回归、Release 构建、ad-hoc 重签、启动自检和打包。发布 tag
`vX.Y.Z`（或 `vX.Y.Z-beta.N`）还需指向 `main` 历史中的提交，并和 `project.yml` 版本一致。

单独的发布作业按归档 ID 下载本次制品并校验摘要。Sparkle 签名密钥仅注入签名步骤，
由标准输入传给 `sign_update`。随后创建 GitHub Release，并只更新 `release` 分支的
`appcast.xml`；该分支的其他文件会使 feed 更新停止。Beta 版本同时标记为预发布和 `beta` 通道。

**更新依赖时同批审查版本与校验值。** Actions 固定完整提交 SHA，Xcode 固定为 runner
上的 26.6，XcodeGen 归档和 Sparkle 签名工具均在解压前验证上游 SHA-256。升级 Sparkle
时同步更新 `project.yml` 的提交和工作流中的签名工具版本及摘要。

仓库管理员可用 GitHub 规则集保护 `main` 与 `v*` 标签，限制发布者，并强制 Actions 使用完整 SHA。
这些权限规则在 GitHub 仓库设置中管理。

### Sparkle 密钥（一次性配置）

```bash
# 下载 Sparkle 官方二进制包（Sparkle-x.y.z.tar.xz）解压后：
bin/generate_keys                 # 私钥存入本机钥匙串，务必妥善备份
bin/generate_keys -p              # 输出公钥 → 填入 Info.plist 的 SUPublicEDKey
bin/generate_keys -x key.txt      # 导出私钥（base64）→ 存入仓库 Secret：SPARKLE_EDDSA_KEY_B64
```

Secrets 清单：`SPARKLE_EDDSA_KEY_B64`。私钥泄露需重新生成密钥对并发布桥接版本。

### 手工回滚已发布的版本

```bash
git tag -d vX.Y.Z && git push origin :refs/tags/vX.Y.Z   # 删 tag
gh release delete vX.Y.Z --yes --cleanup-tag             # 删 Release 与资产
# 从 release 分支的 appcast.xml 移除对应 <item> 后提交推送
#   git checkout release && 编辑 appcast.xml && git commit && git push origin release
```

### Sparkle 集成要点

- `project.yml` 用完整提交锁定 Sparkle；该提交的 SwiftPM 清单固定框架归档的 SHA-256。
  `*.xcodeproj` 和生成的 `Package.resolved` 仍为本地产物。
- `SPUStandardUpdaterController` 是 ObjC 类（不符合 Observable），经 `UpdaterAccess`
  （`@Observable` 包装）注入 SwiftUI 环境；通道代理按 `receiveBetaUpdates`
  偏好返回允许通道（刻意存于 Sparkle 自带 UserDefaults，不进 AppSettings）。
- beta 分发：单 appcast + item 级 `sparkle:channel="beta"`，稳定用户默认不收 beta。

## 签名说明

| 方式 | 配置 | 影响 |
| --- | --- | --- |
| ad-hoc（当前默认） | `CODE_SIGN_IDENTITY: "-"` | 仅本机；SMAppService 注册可用但个别系统策略下可能受限 |
| Sign to Run Locally | Xcode 中选择个人团队 | 本机更完整的系统信任，仍不可分发 |
| Developer ID | 需 Apple 开发者账号 + 公证 | 可分发；SMAppService 与 Translation 行为最稳定 |

注意：
- **adhoc 分发必须整包深重签**：构建产物中主程序与 SPM 内嵌的 Sparkle.framework
  是两次独立的 adhoc 密封，hardened runtime 下 dyld 库校验会判 "different Team IDs"
  拒绝加载，启动即崩溃。分发前一律执行 `bash scripts/sign-release.sh <App.app>`
  （`--deep` 由内而外重签并去除 runtime 标志）。注意 `codesign --verify` 无法检出
  此类缺陷（坏包也能通过 `--verify --deep --strict`），因此流水线额外包含启动自检。
- 未来改用 Developer ID 签名 + 公证时，需把 `sign-release.sh` 改为逐组件由内而外
  签名并恢复 hardened runtime（Apple 不建议对真实证书使用 `--deep`）。
- 未开启 App Sandbox（`ENABLE_APP_SANDBOX: NO`），本地监听无需额外 entitlement；
  若改为沙盒构建，需补充 `com.apple.security.network.server`。
- 开机自启动要求应用位于稳定路径（/Applications），构建目录下注册不可靠。

## 测试用例清单

`make test` 使用替身翻译器验证三条路由的判定、批次回填和设置兼容。
`bash Tests/release-scripts.sh` 在临时 Git 仓库验证版本读写、日志转义和 feed 发布。
打开「设置 → 翻译」，在服务运行中切换两个开关，用例 15 和 19 可验证下一条请求即时生效；用例 20 验证跨语翻译与批次回填。

服务启动后逐项执行（默认未开鉴权）：

```bash
BASE=http://127.0.0.1:10825

# 1. 健康信息
curl -s $BASE/

# 2. free 端点成功路径
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"Hello world","source_lang":"EN","target_lang":"ZH"}'

# 3. v1 端点
curl -s $BASE/v1/translate -H 'Content-Type: application/json' \
  -d '{"text":"Good morning","target_lang":"DE"}'

# 4. v2 JSON（数组）
curl -s $BASE/v2/translate -H 'Content-Type: application/json' \
  -d '{"text":["Hello","World"],"source_lang":"EN","target_lang":"JA"}'

# 5. v2 表单
curl -s $BASE/v2/translate -d 'text=Hello&target_lang=FR'

# 6. 自动检测（省略 source_lang）
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"今日は良い天気です","target_lang":"EN"}'

# 7. 400：非法目标语言码
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"hi","target_lang":"XX"}'

# 8. 404：空文本
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"","target_lang":"DE"}'

# 9. 404：未知路径
curl -s $BASE/unknown

# 10. 503：未安装的语言对（选择系统未下载的语言对测试）
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"hello","target_lang":"VI"}'

# 11. 429：并发压测（队列满或超时）
seq 1 30 | xargs -P 30 -I{} curl -s -o /dev/null -w '%{http_code}\n' \
  $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"This is a load test sentence number {}.","target_lang":"ZH"}'

# 12. keep-alive：同一连接多请求
curl -sv $BASE/translate $BASE/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"one","target_lang":"ZH"}' \
  -d '{"text":"two","target_lang":"ZH"}' 2>&1 | grep 'Re-using'

# 13. 鉴权（在设置中开启鉴权并设定密钥 mykey 后）
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"hi","target_lang":"DE"}'                                    # 401
curl -s $BASE/translate -H 'Authorization: Bearer mykey' \
  -H 'Content-Type: application/json' -d '{"text":"hi","target_lang":"DE"}' # 200
curl -s $BASE/translate -H 'Authorization: DeepL-Auth-Key mykey' \
  -H 'Content-Type: application/json' -d '{"text":"hi","target_lang":"DE"}' # 200
curl -s "$BASE/translate?token=mykey" -H 'Content-Type: application/json' \
  -d '{"text":"hi","target_lang":"DE"}'                                    # 200

# ===== 语言策略（需先在设置中配置）=====

# 14. 默认输出语言（设置默认输出为 ZH 后，省略 target_lang）
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"Hello world","source_lang":"EN"}'                            # 200，目标为 ZH
curl -s $BASE/v2/translate -d 'text=Hello&source_lang=EN'                   # form 同上

# 15. 同语请求（已设默认输出 ZH）：默认返回原文，关闭同语原样返回后改为 ZH
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"Hello world","source_lang":"EN","target_lang":"EN"}'

# 16. 启用列表（仅启用 ZH，其余禁用后）
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"hi","source_lang":"EN","target_lang":"DE"}'                  # 400 disabled
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"hi","source_lang":"EN","target_lang":"ZH"}'                  # 200

# 17. 默认输入语言（禁用 DE、设默认输入为 EN 后，检测出德语）
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"Guten Tag","target_lang":"ZH"}'                              # 200，按 EN 处理

# 18. 强制开关（开启“强制使用默认输出语言”后，请求指定其他目标仍用默认）
curl -s $BASE/translate -H 'Content-Type: application/json' \
  -d '{"text":"Hello","target_lang":"DE"}'                                  # 响应 target_lang 为默认输出

# 19. 简繁转换（恢复默认语言与强制开关；开启「中文简繁转换」）
curl -s $BASE/v1/translate -H 'Content-Type: application/json' \
  -d '{"text":"繁體中文","source_lang":"ZH","target_lang":"ZH"}'            # 200，返回「繁体中文」

# 20. 混合批次（源、目标为已安装的跨语语言对）：数字与符号保留原位，仅 Hello 翻译
curl -s $BASE/v2/translate -d 'text=123&text=Hello&text=%21%21&source_lang=EN&target_lang=ZH'
```
