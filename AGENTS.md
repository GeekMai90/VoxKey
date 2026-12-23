# AGENTS.md — VoxKey AI 协作与工程指南

> 本文档面向 AI 编程助手（Codex / Antigravity / Claude Code / Cursor 等）与维护者，用于在接手任务前 60 秒内掌握 VoxKey 的架构、工程命令、模块入口与关键红线。

## 1. 项目概览

**VoxKey** 是一款原生 **macOS 26** 简体中文语音输入与快速问答菜单栏工具（Bundle ID: `com.geekmai.VoxKey`）。

- **语言与工具链**：Swift 6.0（严格并发）、SwiftUI + AppKit、Xcode 26、XcodeGen（`project.yml`）、本地 Swift Package（`Packages/VoxKeyKit`）。
- **核心能力**：全局快捷键触发录音 → 豆包流式语音识别（Seed ASR 2.0）→ 按应用/URL/触发词匹配「模式（Modes）」与文本大模型润色 → 词典替换与中英文排版 → 双通道自动上屏（AX 优先 + 剪贴板回执粘贴）→ 历史记录与自动学词；另内置「快速问答（Quick Ask）」和「翻译为英文」。
- **深入文档**：
  - 系统架构、端到端数据流、存储结构与日志分类：[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)
  - 构建、测试、签名安装、排障与发布流程：[`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md)
  - 更新日志撰写规范（面向用户语言，禁止工程术语）：[`docs/RELEASE_NOTES_GUIDE.md`](docs/RELEASE_NOTES_GUIDE.md)

---

## 2. 目录结构与“改什么去哪找”

全仓库约 21k 行 Swift 代码，分为两层：

- **`Packages/VoxKeyKit/`**（本地 Swift Package，纯逻辑与协议层，便于 `swift test` 单元测试）：
  - `Speech/DoubaoSpeechProvider.swift`：豆包流式 ASR WebSocket 协议、VAD、35s 滚动切段、20s 并发兜底重传、国内直连代理绕过。
  - `Speech/SpeechProvider.swift`、`SpeechAudio.swift`：ASR 协议抽象与 PCM/WAV 音频编码。
  - `Text/CJKSpacing.swift`、`DictationGuard.swift`、`TokenEstimate.swift`：中英文混排空格、句末标点裁剪、防模型跑偏守卫、热词 token 预算。
- **`Sources/VoxKey/`**（macOS App 主工程）：
  - **入口与菜单栏**：`VoxKeyApp.swift`（`@main`，含 `--update-helper` CLI 入口与全局单例初始化）。
  - **主流程编排与上屏**：`Services/Voice.swift`（录音/处理状态机与流式管线）、`Services/TextInsertion.swift`（`Destination` 双通道上屏与 `PasteReadWatcher` 粘贴回执）、`Services/RecordingWaveform.swift`（实时音量波形算法）。
  - **音频与设备**：`Services/Capture.swift`（`AVAudioEngine` 采集、麦克风选择）、`Services/SystemMuter.swift`（录音时压低音量/静音 + 蓝牙兜底）、`Services/SoundFeedback.swift`。
  - **快捷键**：`Services/HotKeys.swift`（全局快捷键、按住/点按免提、单键停录、Carbon Esc 双击拦截）、`Services/HotKeyModels.swift`（快捷键槽位与修饰键模型）、`Views/ShortcutsSettingsView.swift`（快捷键设置 UI）。
  - **上下文与自动学词**：`Services/ContextCapture.swift`（Electron `AXManualAccessibility`、光标上下文/剪贴板/屏幕文本采集）、`Services/DictionaryAutoLearn.swift`（监听用户上屏后修改并自动学习词条）。
  - **模型与文本处理**：`Models/AIServiceSettings.swift`、`Services/TextAction.swift`（DeepSeek / 火山方舟 / OpenAI 兼容润色与翻译）、`Services/QuickAskService.swift`、`Services/ChatGPTAuthService.swift`（ChatGPT OAuth 与快速问答）。
  - **模式、提示词、词典、历史**：`Models/Modes.swift`、`Models/PromptLibrary.swift`、`Models/DictionaryStore.swift`、`Models/HistoryStore.swift`、`Models/OverviewStats.swift`。
  - **自更新器**：`Services/Updater.swift`、`Services/AppUpdater.swift`（改编自 FocusKey，Ed25519 清单验签 + 原子替换回滚）。
  - **UI 视图**：`Views/MainWindowView.swift`、`OverviewView.swift`、`VoiceHUDView.swift`、`ShortcutsSettingsView.swift`、`Modes/`（`ModesView.swift`、`ModeInspectorDrawer.swift`）、`Settings/`（`SettingsView.swift`、`SettingsComponents.swift`）、`AIServices/`（`AISettingsView.swift`、`AIServiceConfigSheets.swift`）、`Dictionary/`（`DictionaryView.swift`、`DictionarySheets.swift`）、`PromptEditorView.swift`、`HistoryView.swift`、`MarkdownContentView.swift`。
- **`Tests/` & `Tools/`**：回归测试脚本与 Universal DMG 打包/验签工具。

---

## 3. 常用工程命令

> 注意：`VoxKey.xcodeproj` 由 `project.yml` 生成，**不提交到 Git**。若增删源文件或改配置，需先运行 `xcodegen generate`。

```bash
# 1. 生成 Xcode 工程（仅在缺少或改动 project.yml / 文件增删时）
xcodegen generate

# 2. 快速编译验证（Debug，跳过签名）
xcodebuild -project VoxKey.xcodeproj -scheme VoxKey -configuration Debug \
  -derivedDataPath /tmp/VoxKeyDerivedData CODE_SIGNING_ALLOWED=NO build

# 3. 运行回归测试（UpdaterTests + VoxKeyKit 单元测试）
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
   - 主工程与 `VoxKeyKit` 均使用 `SWIFT_VERSION = 6.0`。新增跨线程回调（如 `NSPasteboardItemDataProvider`、`CGEventTap`、`AVAudioEngine` tap）必须显式处理 `Sendable` / `@MainActor` / `NSLock`。
3. **文本自动上屏双通道原则（`Services/TextInsertion.swift`）**：
   - 微信 4.x（Qt 自绘）等跨平台应用**不暴露 `kAXFocusedUIElementAttribute`**。
   - **禁止**在 `Self.focus(pid) == nil` 时直接返回 `.unavailable`；必须降级到 `pasteFallback`（4 步 `Cmd+V` 投递 `.cghidEventTap` + `PasteReadWatcher` 延迟提供剪贴板数据确认回执）。
   - 任何上屏路径都必须保留密码框防护：`isSecure(element)` 与 `IsSecureEventInputEnabled()`。
4. **国内 AI 服务直连**：
   - 豆包 ASR、火山方舟、DeepSeek 等国内服务在代码中主动绕过本地 HTTP 代理直连，修改网络层时勿破坏此行为。
5. **持久化向后兼容**：
   - 本地配置与数据位于 `~/Library/Application Support/VoxKey/`（`ai-services.json`、`history.json`、`Recordings/`）及 `UserDefaults`。修改 `Codable` 模型字段时必须使用 `decodeIfPresent` 提供默认值，确保旧版用户升级无损迁移。
6. **Git 提交卫生**：
   - 不要提交 `VoxKey.xcodeproj/`、`build/`、临时日志或任何 API Key / 证书文件。
   - 如需排查本机运行行为，优先用 `log show --predicate 'subsystem == "com.geekmai.VoxKey"'` 查看结构化 `OSLog`（详见 `docs/DEVELOPMENT.md`）。
