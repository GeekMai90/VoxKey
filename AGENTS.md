# AGENTS.md — VoxKey AI 协作与工程指南

> 本文档面向 AI 编程助手（Codex / Antigravity / Claude Code / Cursor 等）与维护者，用于在接手任务前 60 秒内掌握 VoxKey 的架构、工程命令、模块入口与关键红线。

## 1. 项目概览

**VoxKey** 是一款原生 **macOS 26** 简体中文语音输入与快速问答菜单栏工具（Bundle ID: `com.geekmai.VoxKey`，当前基线版本见 `project.yml` 中的 `MARKETING_VERSION`）。

- **语言与工具链**：Swift 6.0（严格并发）、SwiftUI + AppKit、Xcode 26、XcodeGen（`project.yml`）、本地 Swift Package（`Packages/VoxKeyKit`）。
- **核心能力**：全局快捷键触发录音 → 豆包流式语音识别（Seed ASR 2.0，支持滚动切段与增量分段补传）→ 按应用/URL/触发词匹配「模式（Modes）」与文本大模型润色（超时可一键直出原文）→ 场景词典与中英文排版 → 双通道自动上屏（AX 优先 + 剪贴板回执粘贴）→ 历史记录与自动学词（支持撤销与黑名单）；另内置**流式「快速问答（Quick Ask）」**和「翻译为英文」。
- **深入文档**：
  - 系统架构、端到端数据流、存储结构与日志分类：[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)
  - 构建、测试、签名安装、排障与发布流程：[`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md)
  - 更新日志撰写规范（面向用户语言，禁止工程术语）：[`docs/RELEASE_NOTES_GUIDE.md`](docs/RELEASE_NOTES_GUIDE.md)
  - 演进评估与后续优化清单：[`docs/OPTIMIZATION.md`](docs/OPTIMIZATION.md)

---

## 2. 目录结构与“改什么去哪找”

全仓库约 25k 行 Swift 源码 + 2.2k 行测试代码，分为两层：

- **`Packages/VoxKeyKit/`**（本地 Swift Package，无 AppKit UI 依赖，纯逻辑与协议层，便于 `swift test` 单元测试）：
  - `Speech/DoubaoSpeechProvider.swift`：豆包流式 ASR WebSocket 协议、VAD、35s 滚动切段 / 52s 强制切段、批量 3 并发 20s 分片识别、国内直连代理绕过。
  - `Speech/SpeechRecovery.swift`：长录音分段恢复（`SpeechSegmentRecovery`）、静音/硬切段短尾段杂音复核（`QuietTailCheck`）、跨段 ASCII 空格防粘连拼接、实时完结超时监控（`SpeechFinishWatch`）。
  - `Speech/SpeechDiagnostics.swift`：音频采集与 WebSocket 传输毫秒级脱敏诊断（OSLog `audio-path` 分类）。
  - `Speech/SpeechProvider.swift`、`SpeechAudio.swift`：ASR 协议抽象与 PCM/WAV 音频编码、静音切分。
  - `Text/CJKSpacing.swift`、`DictationGuard.swift`、`DictationPolishAdvisor.swift`、`TokenEstimate.swift`、`ReleaseNotesFormatter.swift`：中英文混排空格、句末标点裁剪、防跑偏与关键实体/否定极性/专名防篡改守卫、本地智能跳润色决策、热词 100-token 预算装盒、应用内更新日志清洗与摘要提取。
  - `Commands/VoiceCommandModels.swift`、`VoiceCommandMatcher.swift`、`VoiceCommandTemplateRenderer.swift`、`VoiceCommandAIProtocol.swift`、`HotKeyMigration.swift`：语音指令数据模型与八类动作配置、本地整句/最长前缀匹配、单遍变量模板与 URL 安全编码、结构化参数校验与 JSON 打包、Function Calling/JSON 分类协议校验、语音指令与选区编辑快捷键升级迁移逻辑。
- **`Sources/VoxKey/`**（macOS App 主工程）：
  - **入口与菜单栏**：`VoxKeyApp.swift`（`@main`，含 `--update-helper` CLI 入口、`VoxKeyAppDelegate`、菜单栏快捷控制与主窗口/更新窗口 Scene）。
  - **主流程编排与悬浮胶囊**：`Services/Voice.swift`（录音/处理状态机、自适应尾音、流式管线、润色超时直出原文、流式问答节流）、`Services/VoicePanel.swift`（悬浮胶囊多屏独立位置记忆、居中磁吸与触感反馈）、`Services/TextInsertion.swift`（`Destination` 双通道上屏、`PasteReadWatcher` 粘贴回执与自动发送前窗口校验）、`Services/RecordingWaveform.swift`（实时音量波形算法）、`Services/SpeechBridge.swift`（主工程模型到 `VoxKeyKit` 的适配桥接）。
  - **音频与设备**：`Services/Capture.swift`（`AVAudioEngine` 采集、麦克风选择与预热）、`Services/SystemMuter.swift`（录音时压低音量/静音、会话隔离与蓝牙兜底）、`Services/SoundFeedback.swift`。
  - **快捷键**：`Services/HotKeys.swift`（全局快捷键、按住/点按免提、单键停录、Carbon Esc 双击拦截）、`Services/HotKeyModels.swift`（快捷键槽位与修饰键模型）、`Views/ShortcutsSettingsView.swift`（快捷键设置 UI）。
  - **上下文、自动学词与日志**：`Services/ContextCapture.swift`（Electron `AXManualAccessibility`、光标上下文/选区/浏览器 URL 采集）、`Services/DictionaryAutoLearn.swift`（监听用户上屏后修改并自动学习词条）、`Services/FailureLog.swift`（`failures.log` 本地错误日志）、`Services/LegacyKeychainCredential.swift`（旧 Keychain 凭据一次性迁移）。
  - **模型与文本处理**：`Models/AIServiceSettings.swift`、`Services/TextAction.swift`（DeepSeek / 火山方舟 / OpenAI 兼容润色与翻译）、`Services/QuickAskService.swift`（流式快速问答）、`Services/ChatGPTAuthService.swift`（ChatGPT OAuth 与快速问答）。
  - **模式、提示词、词典、历史与设置模型**：`Models/Modes.swift`、`Models/PromptLibrary.swift`、`Models/DictionaryStore.swift`（置顶词、模式作用域、30 天半衰期频次排序、编译替换规则缓存、自动学词撤销与黑名单）、`Models/HistoryStore.swift`、`Models/OverviewStats.swift`、`Models/SettingsSection.swift`（侧边栏分区、`AppAppearance` 亮暗主题、`AppDockIcon` Dock 图标显示开关）。
  - **自更新器**：`Services/Updater.swift`、`Services/AppUpdater.swift`（改编自 FocusKey，Ed25519 清单验签 + 原子替换回滚 + 自动检查更新频率调度）。
  - **语音指令自动化**：`Models/VoiceCommandStore.swift`（`voice-commands.json` 原子持久化与损坏保护）、`Services/VoiceCommandCoordinator.swift`（混合触发状态机、三档确认、歧义选择、快速问答兜底与预览/试运行）、`Services/VoiceCommandAIService.swift`（Function Calling 与流式回答融合、JSON 兼容降级、独立参数提取）、`Services/VoiceCommandExecutor.swift`（A1–A8 八类动作准备/执行与安全校验）、`Services/ShortcutsBridge.swift`（`/usr/bin/shortcuts` 列表/文件夹枚举、ID 校验、临时文件传参及 `SubprocessRunner`）。
  - **UI 视图**：`Views/MainWindowView.swift`、`OverviewView.swift`、`VoiceHUDView.swift`、`UpdateWindowView.swift`、`AboutWindowView.swift`、`ShortcutsSettingsView.swift`、`Modes/`（`ModesView.swift`、`ModeInspectorDrawer.swift`）、`VoiceCommands/`（`VoiceCommandsView.swift`、`VoiceCommandInspectorDrawer.swift`、`VoiceCommandTestSheet.swift`、`VoiceCommandHUDCardView.swift`）、`Settings/`（`SettingsView.swift` 含一键诊断与关于卡片、`SettingsComponents.swift`）、`AIServices/`（`AISettingsView.swift` 含语音指令模型设置、`AIServiceConfigSheets.swift`）、`Dictionary/`（`DictionaryView.swift`、`DictionarySheets.swift`）、`PromptEditorView.swift`、`HistoryView.swift`、`MarkdownContentView.swift`。
- **`Tests/` & `Tools/`**：6 套回归测试脚本（`run_tests.sh`，含 `VoiceCommandAppTests`）与 Apple 芯片与 Intel 分架构 DMG 打包/验签/资产核验工具。

---

## 3. 常用工程命令

> 注意：`VoxKey.xcodeproj` 由 `project.yml` 生成，**不提交到 Git**。若增删源文件或改配置，需先运行 `xcodegen generate`。

```bash
# 1. 生成 Xcode 工程（仅在缺少或改动 project.yml / 文件增删时）
xcodegen generate

# 2. 快速编译验证（Debug，跳过签名）
xcodebuild -project VoxKey.xcodeproj -scheme VoxKey -configuration Debug \
  -derivedDataPath /tmp/VoxKeyDerivedData CODE_SIGNING_ALLOWED=NO build

# 3. 运行完整回归测试（Updater / VoxKeyKit / SkillsCheck / VoicePanel / SystemMuter）
bash Tests/run_tests.sh

# 4. 本机编译签名 Release 并安装到 /Applications/VoxKey.app（供真机测试）
xcodebuild -project VoxKey.xcodeproj -scheme VoxKey -configuration Release \
  -derivedDataPath /tmp/VoxKeyDerivedData build
osascript -e 'tell application "VoxKey" to quit' 2>/dev/null || true
sleep 1 && pkill -x VoxKey 2>/dev/null || true
rm -rf /Applications/VoxKey.app
ditto /tmp/VoxKeyDerivedData/Build/Products/Release/VoxKey.app /Applications/VoxKey.app
open /Applications/VoxKey.app
```

---

## 4. 关键工程红线与避坑指南

1. **签名与系统权限（极其重要）**：
   - `project.yml` 配置了维护者本机 20 年自签名证书 `VoxKey Release Code Signing`（SHA-1: `09C9174E22FCF8BD8609BFF9117DDF38B9C837ED`），且 `ENABLE_APP_SANDBOX: NO`。
   - **安装到 `/Applications/VoxKey.app` 时务必保留同一签名证书**，不要用 ad-hoc (`-`) 覆盖，否则 macOS 的辅助功能（Accessibility）和麦克风授权会失效。
2. **Swift 6.0 严格并发**：
   - 主工程与 `VoxKeyKit` 均使用 `SWIFT_VERSION = 6.0`。新增跨线程回调（如 `NSPasteboardItemDataProvider`、`CGEventTap`、`AVAudioEngine` tap）必须显式处理 `Sendable` / `@MainActor` / `NSLock` 或 `Mutex` / `Atomic`。
3. **文本自动上屏双通道原则（`Services/TextInsertion.swift`）**：
   - 微信 4.x（Qt 自绘）等跨平台应用**不暴露 `kAXFocusedUIElementAttribute`**。
   - **禁止**在 `Self.focus(pid) == nil` 时直接返回 `.unavailable`；必须降级到 `pasteFallback`（备份上限 5 MB、4 步 `Cmd+V` 投递 `.cghidEventTap` + `PasteReadWatcher` 延迟提供剪贴板数据确认回执）。
   - 任何上屏与自动发送路径都必须保留密码框与切窗防护：`isSecure(element)`、`IsSecureEventInputEnabled()`、前台 `pid` 及 `focusedWindowTitle` 复核。
4. **国内 AI 服务直连**：
   - 豆包 ASR、火山方舟、DeepSeek 等国内服务在代码中主动绕过本地 HTTP 代理直连，修改网络层时勿破坏此行为。
5. **持久化向后兼容**：
   - 本地配置与数据位于 `~/Library/Application Support/VoxKey/`（`ai-services.json`、`history.json`、`failures.log`、`Recordings/`）及 `UserDefaults`。修改 `Codable` 模型字段时必须使用 `decodeIfPresent` 提供默认值，确保旧版用户升级无损迁移。
6. **Git 提交卫生与日志排障**：
   - 不要提交 `VoxKey.xcodeproj/`、`build/`、临时日志或任何 API Key / 证书文件。
   - 如需排查本机运行行为，优先用 `log show --predicate 'subsystem == "com.geekmai.VoxKey"'` 查看结构化 `OSLog`（含 `audio-path`、`voice-performance`、`text-insertion` 等分类，详见 `docs/DEVELOPMENT.md`）。
