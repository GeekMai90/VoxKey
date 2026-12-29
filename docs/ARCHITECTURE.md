# VoxKey 系统架构与功能文档

本文档描述 VoxKey 的模块分层、核心业务链路、持久化数据布局与观测手段，帮助开发者与 AI 快速定位代码并理解设计约束。

---

## 1. 模块分层

```mermaid
flowchart TD
  App["Sources/VoxKey (macOS App · SwiftUI + AppKit)"]
  Kit["Packages/VoxKeyKit (Local Swift Package)"]

  App --> UI["Views (菜单栏 / 设置窗 / 语音指令页 / 胶囊 HUD / 问答浮窗 / 独立更新窗)"]
  App --> Core["Services (Voice / VoicePanel / HotKeys / Capture / ContextCapture / TextAction / TextInsertion / QuickAsk / VoiceCommandCoordinator / VoiceCommandExecutor / ShortcutsBridge / Updater)"]
  App --> Data["Models (Modes / VoiceCommandStore / PromptLibrary / AIServiceSettings / DictionaryStore / HistoryStore / OverviewStats / SettingsSection)"]

  Core --> Kit
  Kit --> Speech["Speech (DoubaoSpeechProvider / SpeechRecovery / SpeechDiagnostics / SpeechAudio / SpeechProvider)"]
  Kit --> Text["Text (CJKSpacing / DictationGuard / DictationPolishAdvisor / TokenEstimate / ReleaseNotesFormatter)"]
  Kit --> Commands["Commands (VoiceCommandModels / VoiceCommandMatcher / VoiceCommandTemplateRenderer / VoiceCommandAIProtocol / HotKeyMigration)"]
```

- **`Packages/VoxKeyKit`**：无 AppKit UI 依赖的核心算法、分段恢复、音频路径诊断、更新日志清洗与语音协议实现，可通过 `swift test` 独立测试。
- **`Sources/VoxKey/Models`**：持久化数据模型与存储管理器（`AIServiceStore`、`ModeStoreModel`、`PromptLibraryModel`、`DictionaryStore`、`HistoryStore`、`OverviewStats`、`SettingsSection` 含主题与 Dock 图标控制）。
- **`Sources/VoxKey/Services`**：系统集成与业务编排单例（均以 `@MainActor` 或显式并发原语管理状态），通过 `SpeechBridge.swift` 桥接主工程模型与 `VoxKeyKit`。
- **`Sources/VoxKey/Views`**：SwiftUI 设置页、独立「软件更新」窗口（`UpdateWindowView`）与 AppKit `VoicePanel`（`NSPanel`）悬浮窗（录音胶囊、快速问答灵动岛、错误/兜底提示）。

---

## 2. 核心业务链路

### 2.1 语音听写与翻译主链路（`Services/Voice.swift`）

```mermaid
flowchart LR
  HK["HotKeys 触发"] --> Cap["Capture 录音 + SystemMuter 压低/静音"]
  HK --> Ctx["ContextCapture 并行采集窗口/选区/URL"]
  Cap --> Tail["自适应尾音收尾 (0 / 80 / 220 ms)"]
  Tail --> ASR["DoubaoSpeechProvider 流式识别\n(滚动切段 + 仅补传失败段)"]
  Ctx --> ASR
  ASR --> Mode["ModeStoreModel 路由模式\n(强制模式 / URL / 应用 / 触发词 / 默认)"]
  Mode --> Guard{"短句阈值 / 直出模式?"}
  Guard -- 是 --> Post["场景词典替换 + CJKSpacing + 句末标点裁剪"]
  Guard -- 否 --> LLM["TextAction 文本润色或翻译\n(>8s 可立即使用原文)"]
  LLM --> Post
  Post --> Dest["Destination.insert 双通道上屏"]
  Dest --> AutoSend["可选自动发送 (90ms 后复核切窗与安全状态)"]
  Dest --> Learn["DictionaryAutoLearn 观察纠错 + 频次统计"]
  Dest --> Hist["HistoryStore 分阶段落盘 (300ms 防抖)"]
```

关键设计点：
1. **启动并行化与自适应尾音**（`Voice.swift`、`Capture.swift`）：
   - 按下热键即并行预连接豆包 WebSocket、采集窗口上下文/选区文本与前台浏览器 URL；若 URL 规则命中了新模式，立即按新模式与上下文重算热词表。
   - 松键停录时 HUD 立刻进入处理态，后台根据最近一次有效发声距今的静音时长自适应补录尾音（静音 ≥300 ms 立即 0 ms 收尾，≥120 ms 补录 80 ms，否则补录 220 ms），兼顾低延迟与尾字保护。
2. **流式 ASR、滚动切段与分段恢复**（`DoubaoSpeechProvider.swift`、`SpeechRecovery.swift`）：
   - 预建连接并注入热词与窗口上下文（`dialog_ctx`），支持服务端热词表（`boosting_table_id`）与纠错表（`correct_table_id`）。
   - 实时区分「已定稿（definite utterances）」与「识别中」字幕；预览区按模式复用已定稿格式化缓存，减少重复词典与排版计算。
   - 单次最长 300 秒。约 35 秒后优先在已定稿句尾或静音处切段，52 秒强制切段。
   - 速度优先的实时听写由 `SpeechFinishWatch` 从分段封口开始计时，覆盖尾包发送：按分段长度（≤10、≤20、≤35、>35 秒）设 4、5、6、8 秒无进展期限，发送音频成功或字幕/定稿状态变化时续期，封口后总上限 15 秒；准确率优先保留尾包发送后 15 秒，批量识别保留 25 秒。
   - 豆包实时听写在自然切点按 1.8 秒窗口暂存后续音频（按整包接收），窗口不超过距 52 秒硬切的剩余时间。窗口内停录时将全部尾音并回当前段立即收尾，无需等满窗口。继续录音则从原切点逐包发送至下一段。
   - 仅实时听写在 46 秒后额外按 20 ms 小窗寻找至少 200 ms 的静音。也检测持续 300 ms 的平稳低底噪，要求之前有明显更响的语音，跨采集包累计完整窗口，不以此删除音频。必须连续硬切时，后段有新音频才重放前段末尾 2 秒，计入连接时长，不改本地录音。备用连接和缺段补传携带相同上下文。预览匹配仅用于提前准备，不能用作最终拼接证据。
   - 硬切拼接（`SpeechBoundary`）使用胜出连接的终帧，核对前段结束时间、后段分句或逐词时间与唯一重叠文字。数字、重复表达、缺少时间或对齐存疑时，用原切点前后各最多 5 秒的连续音频做复核。只有两侧上下文和重叠区唯一匹配才拼接，重放开头的单个同音汉字差异还需后续至少 6 字吻合且复核支持前段，数字和否定首字不适用。重叠区唯一且至少 6 字一致时，允许复核文本有一处受限差异（单个「呃」、他/她/它），比较时容错，不用复核文本替换原文。重放内部有代词或单个「呃」差异时，必须由复核逐字支持前段和后段新增正文。
   - 速度优先实时听写按硬切点隔离复核任务（`BoundaryReview`）。切点后已收到 5 秒原始音频且左段终帧缺少有效结束时间时，先在后台复核短窗。其余情况等右段也滚动封口、两段终稿就绪后按正式规则判断是否需要复核。录音和流式字幕不等待后台任务。仅同一次听写、同一切点、逐字节相同的音频窗口可共享请求。最终拼接仍使用终稿、时间戳和复核原文重新验证，取消时停止后台任务。后台连接可重试错误仅允许正式路径再试一次，金额和内容冲突不靠重复请求消除。
   - 短窗内容无法确认时，最多补一次前后各 8 秒的局部复核，不自动重转整段。短窗有文字时，长窗不能覆盖短窗中间的冲突，只允许短窗在边缘缺少少量上下文。请求异常、取消或金额报错不触发扩大窗口。切点复核仍按 200 ms 音频分包，目标起发间隔为 12 ms，发送耗时只抵扣当前包的等待时间。尾包无剩余音频时立即发送结束标记。尾包开始发送前收到的终帧不得用于拼接，批量终帧超时不变。复核可能增加识别用量和等待时间。
   - 硬切仍无法安全拼接时，`SpeechReview.boundary` 保存已拼接前文、带分段标记的两侧原文和后续分段。历史记录可选字段 `boundaryDraft` 仅供查看、手动复制，保留现有录音保存设置。未确认内容不写入原文或成稿，不自动上屏。重新转写成功后清除草稿。
   - 速度优先的实时听写由所有分段共享一个常规并行备用名额。前段确实由备用连接交付终稿时，后续分段可额外应对一次上传持续阻塞或无首次响应，不用于等待终帧或普通断开。从首包音频开始计时，分段准备和等待首包的时间不计入。原流积压至少 1.5 秒且 800 ms 无发送进展、已上传至少 2.5 秒音频且首包起 2.5 秒仍无首次响应，或发生可重试断开时，可在录音中补救。仅对至少 100 ms 且包含可听音频的段启动，回放该段全部缓存并接续后续 PCM，模型、上下文和热词保持一致。
   - 封段后从 1.2 秒起每 200 ms 检查一次。主连接有过响应且已发送尾包时，按进程内最近 5 分钟最多 5 段的握手与单包发送耗时，估算重新发送当前段的成本。按成本中位数，录音中的中间段最早 3.6～4.4 秒补救，最后一段最早 1.2～2.2 秒。新字、定稿或刚发尾包可短暂延期，分别以 4.8 秒和 2.6 秒为上限。无响应或未发完尾包仍按 1.2～1.8 秒检查。重复响应不延期。短暂静音尾段停录时，未完成的前段恢复末段优先级。该机制只决定何时启动备用，不截断主连接。备用流按 200 ms 音频分包，追赶缓存时以 6 ms 为发送间隔目标，封段后缩短为 4 ms，发送本身耗时抵扣间隔。正常实时发送参数不变。
   - `SpeechRecoveryPolicy` 统一区分可重试的连接错误、仅恢复缺段的计划、当前识别段的内容复核与不可重试错误。取消、已复核的冲突及手动回放不能触发自动重发。
   - `TranscriptIntegrity` 与 `DictationGuard` 比较否定条件、数量和单位、日期、比例与金额，保留次序及重复次数。识别复核出现关键冲突时仅保留待核实的分段草稿，润色出现争议时回退或恢复原始数量。明确口述改口只在润色时允许略去被替代的数量。这些检查无法发现多份识别稿都犯了同一个错误。
   - 原连接首先负责预览，备用字幕比当前已显示的段内文字更长时可以接管。切回原连接也需要满足此条件。预览不决定最终结果。完整上传并收到非空最终结果后才可交付，取消落后的连接。单段双路失败保留手动重试，多段仍按原流程恢复缺段。并行名额与原有缺段补传分开计算。
   - 未启动备用流且实时流提前失败时立即关闭转发管道避免双倍 PCM 内存占用，继续录完本地音频后进入单轮自动恢复：单段失败重传本地音频；多段失败仅按序补传失败段（`SpeechSegmentRecovery`），不丢弃已成功片段且不使用临时字幕充当最终结果。
   - 跨段拼接（`joinSegments`）在相邻 ASCII 字母或数字间补空格。豆包听写切段后未携带重叠前文且不足 100 ms 的非空尾音只在上传时补零。末段不超过 2.2 秒、此前各段成功、补传仍返回空终帧时，可带前一段末尾最多 6 秒音频复核。至少匹配 8 个有效字符才可续接新内容。未识别出新增内容时，仅允许通过短促杂音检查且时长至少 100 ms 的尾段留空。
   - 批量识别与手动重转超过 20 秒时按静音切分，并发度上限为 **3**（`maxConcurrentSegments = 3`）。听写重转的初识别和完整性复核共享此并发上限，先排原始分片，复核分片按空闲名额调度，按原顺序拼回并校验。终帧完全缺失时间轴时，只允许借用文字与终稿逐字节相同且时间不重叠的已定稿分句时间轴，仍需通过有声空洞检查。听写重转按 200 ms 分包，每包间隔 12 ms，复核时为 24 ms。
   - `TranscriptIntegrity` 交叉检查定稿分句、最终文本、分句及词级时间戳与 PCM 有声区间。只有终帧分句覆盖全部原文字时才可直接补全。发现明显缺口或长录音重转缺少分句时间戳时，仅对可疑段按最多 12 秒重新切分，使用准确率优先复核一次。复核不能覆盖原有正文或仍有冲突则提示核对，不递归重试。
   - `MoneyGuard` 对异常断句金额按最多 20 秒分片做两轮音频复核，分别开启与关闭数字规范化。仅当金额逐笔一致、前后数字匹配且其余金额保持原样时替换一处异常金额。润色和词典替换后复查金额。口述改口只允许省去紧邻改口词的旧数字。识别结果有疑点时由 `SpeechReview` 阻止自动上屏，沿用历史录音重试流程。
   - 国内服务（豆包、火山方舟、DeepSeek）配置直连 `URLSession`，绕过本地 HTTP 代理降低延迟。
3. **动态热词、场景词典与自动学词**（`Models/DictionaryStore.swift`、`Services/DictionaryAutoLearn.swift`、`TokenEstimate.swift`）：
   - 词典词条支持**手动置顶**（`pinned`）、**模式作用域**（`modeIDs`，为空则全局生效）和本地命中频次统计（`useCount` / `lastUsedAt`）。
   - 热词按「模式过滤 → 置顶词 → 窗口上下文命中 → 30 天半衰期近期活跃度（含 7 天新词冷启动保护）」排布，再经 `TokenEstimate.fitHotwords`（100 tokens 预算，遇到超预算长词跳过并继续装入后续短词）送入 ASR。
   - 确定性替换规则与词条别名按模式编译缓存（`compiledReplacementsCache`），修改词典或删除模式时自动失效并清理失效的模式引用。
   - 自动学词监听上屏后的手动修改，保留最近 20 条学习记录（`recentAutoLearned`），支持一键撤销与加入禁止学习列表（`autoLearnBlocklist`）。
4. **模式路由、智能跳过润色与防篡改守卫**（`Models/Modes.swift`、`DictationPolishAdvisor.swift`、`DictationGuard.swift`、`Voice.swift`）：
   - 路由优先级：专属快捷键/手动锁定强制指定的模式 > 转写文本开头的语音触发词匹配 > 前台浏览器 URL 匹配 > 前台应用 Bundle ID 匹配 > 全局「默认模式」。
   - **本地智能跳过润色**（`DictationPolishAdvisor`）：除「少于 N 字短句跳过」外，每个模式可独立开启「智能跳过润色」（默认模式与微信聊天默认开启，邮件/汇报/编程等结构化模式默认关闭），对 32 字以内且无口头禅、无改口、无口吃重复、无排版/列举指令与断句需求的干净语句直接跳过大模型润色（涉及选区/剪贴板转换的模式绝不跳过）。
   - **润色防篡改守卫**（`DictationGuard`）：在原有防越界回答与防过度扩写基础上，自动核对润色前后的数字、金额、百分比、版本号/IP、网址、邮箱、否定极性与当前模式词典专名（兼容合法中文数字 ITN、千分位、有序列表编号与口述改口），仅一处数量短语有争议且前后文可唯一对齐时，恢复该处原话并复查整篇数字顺序、金额、日期、百分比、否定词、专名及正文完整性。其余异常整篇回退并记录脱敏日志；每个模式支持独立开关「防篡改保护」（默认开启）。
   - 实时听写的提前润色（`Services/DictationPolishOverlap.swift`）只在停录且采集结束后尝试一次。普通字幕必须全部定稿，硬切后只允许各段终帧组成的 `polishOnly` 候选。临时字幕无论稳定多久都不会启动请求。跨应用、外部文本转换、直出及关闭防篡改的模式不提前处理。未能生成候选时正式路径直接继续。候选不能更新预览、失败草稿或历史，未命中时仍可能产生额外用量。
   - 复用前核对最终识别原文与路由后的输入、模式、提示词、模型服务、目标进程、屏幕、剪贴板和词表。未引用的选区不参与比较，引用选区或剪贴板的外部文本转换始终排除。候选原文优先逐字节匹配，仅对非数字汉字间的单个半角空格及汉字后的一个末尾句号放宽。比较过程不修改识别原文。格式差异下，返回原文时采用最终识别原文，其他润色结果须对照终稿再次通过听写护栏。输入不符、护栏拒绝或提前请求失败时按最终输入正常润色一次。
   - 常规听写润色超过 **8 秒**仍未返回时，胶囊展示「**立即使用原文**」操作，点击后立即取消润色并按当前模式词典与排版直出上屏。
5. **双通道自动上屏与自动发送**（`Services/TextInsertion.swift`）：
   - **安全门禁**：若前台应用 `pid` 变化、焦点为 `kAXSecureTextFieldSubrole` 或 `IsSecureEventInputEnabled()` 为真，一律拒绝上屏。
   - **通道 A（AX 优先）**：若获取到焦点 `AXUIElement` 且非 `com.openai.codex` / Electron，优先写入 `kAXSelectedTextAttribute` 并校验 `kAXValueAttribute` 是否变化。
   - **通道 B（增强型剪贴板粘贴）**：当拿不到 `AXUIElement`（如微信 4.x Qt 自绘输入框）、或为 Codex/Electron、或 AX 写入无变化时，进入 `pasteFallback`：
     1. 备份当前 `NSPasteboard.general`（设置 **5 MB** 体积上限，避免大图/PDF 阻塞主线程）；
     2. 通过 `PasteReadWatcher`（`NSPasteboardItemDataProvider` 延迟提供文本）写入剪贴板，并标记 `TransientType` / `AutoGeneratedType` / `ConcealedType` / `source` + `.currentHostOnly`；
     3. 等待 **15 ms** 后投递完整 4 步按键（`cmdDown → vDown → vUp → cmdUp`，10 ms 间隔，`.cghidEventTap`）；
     4. 等待目标应用读取剪贴板回执（超时 600 ms，读到即返回）：
        - **命令后已读取** → 返回 `.inserted`，后台 1.2 s 后若 `changeCount` 未变则恢复原剪贴板；
        - **命令前已被读取**（常见于剪贴板管理器）→ 若目标支持 AX 正文观测且 60 ms 后确认内容未变，返回 `.unconfirmed`；对微信/Electron 等不暴露 AX 正文的应用直接视为 `.inserted` 避免误弹窗；
        - **超时未读取** → 立即恢复原剪贴板并返回 `.unavailable`，由外层 `InsertionFallbackCopy` 正式写入剪贴板并提示「已复制，可直接 ⌘V」。
   - **自动发送防护**（`sendAutoKey`）：等待 90 ms 后复核任务未取消、前台 `pid` 未变、未进入安全输入/密码框，且焦点窗口标题（`focusedWindowTitle`）与上屏时一致，方才投递 `Enter` / `⌘Enter`。

### 2.2 流式多轮快速问答链路（`Services/QuickAskService.swift`、`Voice.swift`、`VoiceHUDView.swift`）

- 触发后复用同一套录音与豆包 ASR 链路获取问题文本，并自动注入用户本地日期时间与时区上下文；若当前前台应用有通过辅助功能可读的**选中文本**（最长 8,000 字），自动将其以 `<SELECTED_TEXT>` 附带为提问上下文，胶囊与问答卡片同步展示「已附带选区 · N 字」（可展开查看）并留存于历史记录。
- 由 `QuickAskService` 路由至所选问答服务（支持 **ChatGPT 订阅 OAuth**，见 `ChatGPTAuthService.swift`，含思考强度、联网搜索与 Fast 模式，使用 Responses API `input_text`/`output_text` 多轮负载；或 **DeepSeek 联网问答**，使用 Chat Completions 多轮消息数组）。
- 支持全链路**实时流式输出**（`onDelta` 回调 + 50 ms UI 节流）：收到首字即展开灵动岛浮窗并通过 `Views/MarkdownContentView.swift` 增量渲染 Markdown（支持 GFM 表格、任务列表与**代码块一键复制**），支持随时点击「停止」保留已生成内容。
- **多轮追问、固定浮窗与一键插入**：
  - 浮窗底部支持**文字追问**与**语音追问**（点击麦克风按钮、再次按下快速问答快捷键，或在问答浮窗打开期间直接按主听写键如 `Fn` 均可触发追问，沿用按键的按住/免提手势；底部原地显示波形与实时字幕而不遮挡历史对话），默认保留最近 6 轮有效问答上下文，且每轮追问同步落盘至 `HistoryStore`。
  - 支持**固定浮窗（Pin）**，固定后切换窗口或按 `Esc` 不误关闭；通过 `VoicePanel.acceptsKeyInput` + `becomesKeyOnlyIfNeeded` 兼顾输入框键盘聚焦与按钮非激活交互。
  - 每条回答均支持**一键插入光标处**（`insertAskAnswer`）：复用 `Destination` 双通道上屏，若当前焦点位于问答输入框内则自动切回上一个外部应用再写入，不可写入时自动降级复制到剪贴板。

### 2.3 选区语音编辑与智能全选（`VoiceAction.editSelection`、`ContextCapture.swift`）

- 默认快捷键为 `Fn + Option`（`Fn⌥`，旧版默认 `Fn⌃` 在首次升级且 `Fn⌥` 空闲时一次性自动迁移，可在「设置 → 快捷键」自由修改）；在 `HotKeys.swift` 中内置三键防误触（按住 `Fn⌃`/`Fn⌥` 紧接第三键如 macOS 窗口平铺时自动静默放弃录音并放行），并标记合成事件（`eventSourceUserData`）避免自触发。
- **智能选区捕获**（`ContextCapture.captureSelectionOrSelectAll`）：
  - 若当前已有选中文本（部分选中或已全选），直接读取（AX 优先，微信 4.x / Electron 走 `⌘C` 并即时还原剪贴板），**不重复执行全选**；
  - 若光标停在有内容的输入框且未选中任何文字，自动全选输入框文本（原生应用直接通过 `kAXSelectedTextRangeAttribute` 零剪贴板全选；微信/Electron 走 `⌘A + ⌘C` 并即时还原剪贴板），并在胶囊上方提示「已自动全选 · N 字」。
- 语音指令与原选区通过 XML 标签盒隔离发送给当前文本处理模型，改写结果经 `Destination.insert` 原地替换选区（永不触发自动发送），同时在 `HistoryEntry.selectedSource` 持久化原选区文本，历史详情支持「复制原选区」与前后差异对比。

### 2.3.1 语音指令与混合触发自动化链路（`VoiceAction.voiceCommand`、`VoiceCommandCoordinator.swift`）

- 独立入口快捷键默认为 `Fn + Control`（`Fn⌃`），与普通听写完全隔离：录音与 ASR 复用现有 `Capture`、`SystemMuter` 与豆包流式转写，但不写入 `HistoryStore` 或 `Recordings/`、不计入听写统计、不替换「重贴上次结果」、不走常规听写润色与自动学词。
- 流式候选匹配在后台串行处理，间隔至少 180 毫秒，只取最新字幕。取消或收到最终转写时丢弃候选，执行只取完整转写。麦克风测试在录音开始时绑定预览回调，识别结束后直接返回测试面板，跳过真实指令路由与问答。
- **混合触发与单次请求融合**：
  1. `VoiceCommandHotwords` 按最近 64 次指令使用情况优先覆盖各指令核心词，再合并上下文排序后的词典与别名。`VoiceCommandMatcher` 比较句首与句尾候选，明确的句尾笔记指令优先。脚本、快捷指令、快捷键、路径、文字输入和 URL Scheme 仅允许原文触发，AI 选择这些动作必须确认。
  2. 本地已选中指令但声明了 AI 提取参数时，仅针对该指令参数 Schema 调用参数提取，且仍判定为本地命中；
  3. 句尾触发词按最长匹配检查否定词，明确否定时终止执行，不再尝试短词或 AI。其他未命中在开启 AI 兜底时，仅将「已启用且开启 AI 智能匹配」的指令候选发给已配置的「语音指令模型」（默认跟随快速问答模型，可在「模型服务」单独指定）；支持 Function Calling 的服务在单次流式请求中完成指令选择、歧义澄清、缺参提示或直接流式问答，不支持工具调用的服务自动降级并缓存兼容标记为 JSON 分类 + 流式问答；
  4. 无合适指令时按独立问答开关选择仅提示或复用快速问答浮窗展示流式回答，支持复制、一键插入与多轮追问（追问沿用本轮模型且不再触发自动化）。
- **准备 / 确认 / 执行三阶段分离**：`VoiceCommandPreparer` 生成不可变 `PreparedVoiceCommandAction` 供预览与确认共享；时间、重复规则和配置快照随准备结果保留，执行前检查指令和脚本是否变化。确认卡片保持非激活（`acceptsKeyInput = false`）并通过临时 Carbon 回车/Esc 拦截完成确认与取消，避免抢占原应用焦点；`SystemVoiceCommandExecutor` 与 `ShortcutsBridge` 完整实现 A1–A8 八类动作（脚本与数据严格分离传参、快捷指令按唯一标识符校验并用独立临时文件传参、模拟快捷键防循环递归并等待实体修饰键释放、输入文字与结果上屏复核切窗与安全输入状态）。

### 2.4 悬浮胶囊位置管理（`Services/VoicePanel.swift`）

- 录音胶囊与灵动岛由自定义 `VoicePanel`（无边框非激活 `NSPanel`）承载，支持全屏辅助与跨桌面显示；隐藏时自动暂停动画降低待机 CPU。
- 以可见胶囊底边中心为锚点，按显示器硬件 UUID（`CGDisplayCreateUUIDFromDisplayID`）独立记录相对位置，屏幕分辨率或外接显示器变化时自动重新定位。
- 拖动靠近屏幕水平中线（≤18 pt）时自动磁吸居中、显示对齐线并触发触控板 `.alignment` 触感反馈，继续横向拖动超过 36 pt 即可脱离；在「设置 → 通用 → 胶囊位置」可一键重置所有显示器位置。

### 2.5 自动更新器（`Services/Updater.swift`、`AppUpdater.swift`、`UpdateWindowView.swift`）

- 支持按用户配置频率（每天 / 每 3 天 / 每周 / 仅手动）自动后台检查 GitHub Releases 最新正式版，并在侧边栏展示经 `ReleaseNotesFormatter` 清洗的轻提醒卡片；点击打开独立「软件更新」窗口查看完整更新内容与下载进度。
- 新版按本机芯片选取 `arm64` 或 `x86_64` 镜像及同名清单，兼容旧版通用镜像。优先使用 GitHub 附件摘要，分架构发布说明中的备用摘要按 DMG 文件名匹配。
- 下载并严格校验 **Ed25519 清单签名**、DMG SHA-256、App Bundle ID、版本号与本机架构切片代码摘要。
- 启动自身带 `--update-helper` 参数进入 CLI 替换助手，执行原子替换并在新版启动确认失败时自动回滚旧版。

---

## 3. 本地数据存储地图

### 3.1 文件存储（`~/Library/Application Support/VoxKey/`）

| 路径 | 管理者 | 内容说明 |
|---|---|---|
| `ai-services.json` | `AIServiceStore` (`Models/AIServiceSettings.swift`) | 语音服务、文本模型服务、快速问答服务配置、语音指令模型选择及 API Key（权限限制当前用户；首次启动自动从旧 Keychain 迁移并清理） |
| `voice-command-activity.json` | `VoiceCommandActivity` (`Services/FailureLog.swift`) | 本机最近 100 条执行元数据，权限 0600。队列任务用同一 ID 跟踪回执，清空记录不影响队列 |
| `voice-commands.json` | `VoiceCommandStore` (`Models/VoiceCommandStore.swift`) | 语音指令配置文档（含格式版本号与全部指令；`0o600` 原子写入，解析失败时保留原件并暂停覆写） |
| `history.json` | `HistoryStore` (`Models/HistoryStore.swift`) | 历史记录（异步加载、300 ms 防抖原子写入、最多 5,000 条；包含原文、最终输出、耗时、目标 App、上屏方式、失败信息及可选的听写尝试明细 `attempts`，首次处理与重试分开保留） |
| `Recordings/*.wav` | `HistoryStore` / `RecordingFile` | 录音原始 WAV（默认保留 7 天，可在设置中改 1/7/30 天/永久或关闭；未完成/失败/未确认记录优先保留） |
| `getnote-pending.json` | `GetNoteQueue` | 私有待保存队列。记录正文、标题、标签、知识库、指令 ID 与凭据指纹，不复制密钥。提交前持久化发送状态，重启后只自动恢复尚未发送的任务。 |
| `voice-command-misses.json` | `VoiceCommandMissLog` | 最近 20 条指令未命中的时间、原因与转写，仅本机保存，跳过安全输入，独立清空 |
| `failures.log` | `FailureLog` (`Services/FailureLog.swift`) | 本地错误日志，供「设置 → 故障日志」查看与复制 |

### 3.2 主要 `UserDefaults` 存储

- **模式与提示词**：`ModeStoreModel`、`PromptLibraryModel`（带内存缓存，兼容旧版 `prompts` 字典无损迁移）。
- **快捷键**：`shortcut.<action>`、触发模式与次级快捷键配置（`HotKeys.swift`）。
- **词典与自动学词**：`dictionary.entries.v1`、`dictionary.replacementRules.v1`、`dictionary.autoLearn.*`（开关、阈值、近 20 条记录、禁止学习列表）及同步维护的兼容热词数组 `words`。
- **界面与窗口**：`app.appearance`（亮暗主题）、`app.showDockIcon`（Dock 图标显示开关）、`voicePanelPositions`（各显示器胶囊位置）。
- **更新与偏好开关**：`updater.checkFrequency`（自动检查频率）、麦克风 UID/名称（`Capture.swift`）、提示音与音量（`SoundFeedback.swift`）、系统音频压低/静音模式（`SystemMuter.swift`）、窗口上下文开关（`ContextCapture.swift`）、失败自动复制开关（`dictation.autoCopyOnInsertionFailure`）、豆包准确率优先开关、录音保存与保留天数。

---

## 4. 日志观测（`OSLog`）与一键诊断

所有结构化日志统一使用 `subsystem: "com.geekmai.VoxKey"`，按模块分为以下 `category`：

| Category | 对应文件 | 用途 |
|---|---|---|
| `audio-path` | `Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/SpeechDiagnostics.swift` | 毫秒级采集首帧、PCM 队列峰值、WebSocket 握手/发送/首字/终帧耗时与包计数（零正文/密钥） |
| `voice-performance` | `Services/Voice.swift`, `Capture.swift`, `DoubaoSpeechProvider.swift` | 启动耗时、ASR 等待耗时、分段失败与恢复、文本处理/问答耗时、整体端到端延迟 |
| `text-insertion` | `Services/TextInsertion.swift` | 上屏路径选择、AX 核验、`PasteReadWatcher` 回执、自动发送切窗/安全校验 |
| `context-capture` | `Services/ContextCapture.swift` | 窗口上下文、浏览器 URL 与热词预算裁剪 |
| `system-muter` | `Services/SystemMuter.swift` | 系统音量压低、静音恢复、会话隔离与蓝牙兜底 |
| `dictionary-auto-learn` | `Services/DictionaryAutoLearn.swift` | 上屏后编辑观测与词条自动学习 |
| `voice-commands` | `Services/VoiceCommandCoordinator.swift`, `VoiceCommandExecutor.swift`, `VoiceCommandAIService.swift`, `ShortcutsBridge.swift` | 语音指令匹配、快捷指令/脚本执行状态与耗时（零正文/秘密） |
| `Updater` | `Services/Updater.swift` | 更新检查、验签、下载与原子替换 |

此外，用户可在「设置 → 故障日志 → 一键诊断」中本地生成并复制**脱敏环境诊断报告**（汇总版本、系统、权限、安全输入、麦克风、快捷键、当前服务名称、历史待恢复数、录音目录占用与词典统计，自动排除 API Key、正文与录音）。
