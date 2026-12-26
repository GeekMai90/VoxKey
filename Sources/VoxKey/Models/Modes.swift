import Foundation

enum TriggerMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case hybrid
  case hold
  case toggle
  case doubleTap

  var id: String { rawValue }

  var title: String {
    switch self {
    case .hybrid: "混合"
    case .hold: "按住"
    case .toggle: "切换"
    case .doubleTap: "双击"
    }
  }

  var summary: String {
    switch self {
    case .hybrid: "短按一次开始、再按一次结束；按住说话、松手即结束"
    case .hold: "按住快捷键开始录音，松开快捷键立即结束（短于 200ms 视为误触）"
    case .toggle: "按一次开始录音，说完后再按一次结束"
    case .doubleTap: "快速连按两次开始录音，说完后再按一次结束"
    }
  }
}

enum AutoSendAction: String, CaseIterable, Identifiable, Codable, Sendable {
  case none
  case enter
  case commandEnter

  var id: String { rawValue }

  var title: String {
    switch self {
    case .none: "无"
    case .enter: "回车 (Return)"
    case .commandEnter: "⌘ + 回车"
    }
  }
}

enum SpeechLanguageMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case zhEn
  case multilingual

  var id: String { rawValue }

  var title: String {
    switch self {
    case .zhEn: "中英文（默认）"
    case .multilingual: "多语种自动识别"
    }
  }

  /// 中英文模式使用 `bigmodel_async + enable_nonstream`（边录边传 + 二遍顺滑）；
  /// 多语种模式使用 `bigmodel_nostream`（非流式整段多语种识别）。
  var usesNonStreamMultilingual: Bool {
    self == .multilingual
  }
}

struct DictationMode: Codable, Equatable, Identifiable, Sendable {
  var id = UUID()
  var name: String
  var symbol = "sparkles"
  var isDefault = false
  var enabled = true

  // 触发条件
  var apps: [String] = []
  var urls: [String] = []
  var triggerWords: [String] = []
  var shortcut = ""
  var shortcutTriggerMode: TriggerMode = .hybrid

  // 转写设置
  var speechServiceID: UUID?
  var speechLanguage: SpeechLanguageMode = .zhEn
  var livePreviewEnabled = true

  // AI 润色设置
  var llmPolishEnabled = true
  var textServiceID: UUID?
  var promptID: UUID?
  var prompt = VoiceAction.standard
  var shortDictationThreshold = ShortDictation.defaultThreshold
  var smartPolishSkipEnabled = false
  var polishGuardEnabled = true

  // 排版与高级
  var cjkSpacingEnabled = true
  var trimTrailingPeriod = true
  var autoSend: AutoSendAction = .none

  var effectiveLivePreview: Bool {
    livePreviewEnabled && speechLanguage == .zhEn
  }

  enum CodingKeys: String, CodingKey {
    case id, name, symbol, isDefault, enabled
    case apps, urls, triggerWords, shortcut, shortcutTriggerMode
    case speechServiceID, speechLanguage, livePreviewEnabled
    case speechMode  // 兼容旧版 modes.v1
    case llmPolishEnabled, textServiceID, promptID, prompt, shortDictationThreshold
    case smartPolishSkipEnabled, polishGuardEnabled
    case cjkSpacingEnabled, trimTrailingPeriod, autoSend
  }

  init(
    id: UUID = UUID(),
    name: String,
    symbol: String = "sparkles",
    isDefault: Bool = false,
    enabled: Bool = true,
    apps: [String] = [],
    urls: [String] = [],
    triggerWords: [String] = [],
    shortcut: String = "",
    shortcutTriggerMode: TriggerMode = .hybrid,
    speechServiceID: UUID? = nil,
    speechLanguage: SpeechLanguageMode = .zhEn,
    livePreviewEnabled: Bool = true,
    llmPolishEnabled: Bool = true,
    textServiceID: UUID? = nil,
    promptID: UUID? = nil,
    prompt: String = VoiceAction.standard,
    shortDictationThreshold: Int = ShortDictation.defaultThreshold,
    smartPolishSkipEnabled: Bool = false,
    polishGuardEnabled: Bool = true,
    cjkSpacingEnabled: Bool = true,
    trimTrailingPeriod: Bool = true,
    autoSend: AutoSendAction = .none
  ) {
    self.id = id
    self.name = name
    self.symbol = symbol
    self.isDefault = isDefault
    self.enabled = enabled
    self.apps = apps
    self.urls = urls
    self.triggerWords = triggerWords
    self.shortcut = shortcut
    self.shortcutTriggerMode = shortcutTriggerMode
    self.speechServiceID = speechServiceID
    self.speechLanguage = speechLanguage
    self.livePreviewEnabled = livePreviewEnabled
    self.llmPolishEnabled = llmPolishEnabled
    self.textServiceID = textServiceID
    self.promptID = promptID
    self.prompt = prompt
    self.shortDictationThreshold = shortDictationThreshold
    self.smartPolishSkipEnabled = smartPolishSkipEnabled
    self.polishGuardEnabled = polishGuardEnabled
    self.cjkSpacingEnabled = cjkSpacingEnabled
    self.trimTrailingPeriod = trimTrailingPeriod
    self.autoSend = autoSend
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "sparkles"
    isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
    urls = try c.decodeIfPresent([String].self, forKey: .urls) ?? []
    triggerWords = try c.decodeIfPresent([String].self, forKey: .triggerWords) ?? []
    shortcut = try c.decodeIfPresent(String.self, forKey: .shortcut) ?? ""
    shortcutTriggerMode =
      try c.decodeIfPresent(TriggerMode.self, forKey: .shortcutTriggerMode) ?? .hybrid
    speechServiceID = try c.decodeIfPresent(UUID.self, forKey: .speechServiceID)
    if let lang = try c.decodeIfPresent(SpeechLanguageMode.self, forKey: .speechLanguage) {
      speechLanguage = lang
    } else if let legacyMode = try c.decodeIfPresent(String.self, forKey: .speechMode),
      legacyMode == "accuracy"
    {
      speechLanguage = .multilingual
    } else {
      speechLanguage = .zhEn
    }
    livePreviewEnabled = try c.decodeIfPresent(Bool.self, forKey: .livePreviewEnabled) ?? true
    llmPolishEnabled = try c.decodeIfPresent(Bool.self, forKey: .llmPolishEnabled) ?? true
    textServiceID = try c.decodeIfPresent(UUID.self, forKey: .textServiceID)
    promptID = try c.decodeIfPresent(UUID.self, forKey: .promptID)
    prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? VoiceAction.standard
    shortDictationThreshold =
      try c.decodeIfPresent(Int.self, forKey: .shortDictationThreshold)
      ?? ShortDictation.defaultThreshold
    smartPolishSkipEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .smartPolishSkipEnabled)
      ?? (isDefault && shortDictationThreshold > 0)
    polishGuardEnabled = try c.decodeIfPresent(Bool.self, forKey: .polishGuardEnabled) ?? true
    cjkSpacingEnabled = try c.decodeIfPresent(Bool.self, forKey: .cjkSpacingEnabled) ?? true
    trimTrailingPeriod = try c.decodeIfPresent(Bool.self, forKey: .trimTrailingPeriod) ?? true
    autoSend = try c.decodeIfPresent(AutoSendAction.self, forKey: .autoSend) ?? .none
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(symbol, forKey: .symbol)
    try c.encode(isDefault, forKey: .isDefault)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(apps, forKey: .apps)
    try c.encode(urls, forKey: .urls)
    try c.encode(triggerWords, forKey: .triggerWords)
    try c.encode(shortcut, forKey: .shortcut)
    try c.encode(shortcutTriggerMode, forKey: .shortcutTriggerMode)
    try c.encodeIfPresent(speechServiceID, forKey: .speechServiceID)
    try c.encode(speechLanguage, forKey: .speechLanguage)
    try c.encode(livePreviewEnabled, forKey: .livePreviewEnabled)
    try c.encode(llmPolishEnabled, forKey: .llmPolishEnabled)
    try c.encodeIfPresent(textServiceID, forKey: .textServiceID)
    try c.encodeIfPresent(promptID, forKey: .promptID)
    try c.encode(prompt, forKey: .prompt)
    try c.encode(shortDictationThreshold, forKey: .shortDictationThreshold)
    try c.encode(smartPolishSkipEnabled, forKey: .smartPolishSkipEnabled)
    try c.encode(polishGuardEnabled, forKey: .polishGuardEnabled)
    try c.encode(cjkSpacingEnabled, forKey: .cjkSpacingEnabled)
    try c.encode(trimTrailingPeriod, forKey: .trimTrailingPeriod)
    try c.encode(autoSend, forKey: .autoSend)
  }

  var trimmedPrompt: String {
    prompt.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var hasAutoTriggers: Bool {
    !apps.isEmpty || !urls.isEmpty || !triggerWords.isEmpty
  }

  var effectivePolishActive: Bool {
    llmPolishEnabled && (promptID != nil || !trimmedPrompt.isEmpty)
  }

  func resolvedPrompt(in library: PromptLibraryModel) -> PromptItem? {
    if let promptID, let found = library.prompt(id: promptID) {
      return found.trimmedContent.isEmpty ? nil : found
    }
    if isDefault {
      return library.defaultPrompt
    }
    guard !trimmedPrompt.isEmpty else { return nil }
    return PromptItem(title: name.isEmpty ? "自定义提示词" : name, content: trimmedPrompt)
  }

  static func makeDefault(
    prompt: String = VoiceAction.standard,
    llmPolishEnabled: Bool = true,
    shortDictationThreshold: Int = ShortDictation.defaultThreshold,
    smartPolishSkipEnabled: Bool? = nil,
    polishGuardEnabled: Bool = true,
    cjkSpacingEnabled: Bool = true,
    trimTrailingPeriod: Bool = true
  ) -> DictationMode {
    DictationMode(
      name: "默认模式",
      symbol: "waveform",
      isDefault: true,
      enabled: true,
      llmPolishEnabled: llmPolishEnabled,
      prompt: prompt,
      shortDictationThreshold: shortDictationThreshold,
      smartPolishSkipEnabled: smartPolishSkipEnabled ?? (shortDictationThreshold > 0),
      polishGuardEnabled: polishGuardEnabled,
      cjkSpacingEnabled: cjkSpacingEnabled,
      trimTrailingPeriod: trimTrailingPeriod
    )
  }
}

struct ModeStoreModel: Codable, Equatable, Sendable {
  static let storageKey = "modes.v1"
  static let didChangeNotification = Notification.Name("VoxKeyModesDidChange")
  private static let cacheLock = NSLock()
  private nonisolated(unsafe) static var cachedStandard: Self?

  var modes: [DictationMode]

  static func invalidateCache() {
    cacheLock.withLock { cachedStandard = nil }
  }

  var defaultMode: DictationMode {
    modes.first(where: \.isDefault) ?? .makeDefault()
  }

  var customModes: [DictationMode] {
    modes.filter { !$0.isDefault }
  }

  init(modes: [DictationMode] = [.makeDefault()]) {
    self.modes = modes
    normalize()
  }

  mutating func normalize() {
    if let defaultIndex = modes.firstIndex(where: \.isDefault) {
      var def = modes.remove(at: defaultIndex)
      def.isDefault = true
      def.enabled = true
      def.apps = []
      def.urls = []
      def.triggerWords = []
      for i in modes.indices {
        modes[i].isDefault = false
      }
      modes.insert(def, at: 0)
    } else {
      modes.insert(.makeDefault(), at: 0)
    }
  }

  static func load(_ store: UserDefaults = .standard) -> Self {
    let useCache = store === UserDefaults.standard
    if useCache, let cached = cacheLock.withLock({ cachedStandard }) {
      return cached
    }
    if let data = store.data(forKey: storageKey),
      var saved = try? JSONDecoder().decode(Self.self, from: data)
    {
      var changed = false
      for i in saved.modes.indices where saved.modes[i].prompt == VoiceAction.legacyStandard {
        saved.modes[i].prompt = VoiceAction.standard
        changed = true
      }
      saved.normalize()
      if saved.linkPromptsToLibrary(in: store) {
        changed = true
      }
      if changed {
        saved.save(store, notify: false)
      } else if useCache {
        cacheLock.withLock { cachedStandard = saved }
      }
      return saved
    }

    var migrated = migrateFromLegacy(store)
    _ = migrated.linkPromptsToLibrary(in: store)
    migrated.save(store, notify: false)
    return migrated
  }

  /// 确保每个模式都关联到 PromptLibraryModel 中的独立提示词条目；
  /// 已有自定义提示词会自动收入提示词库，默认提示词则直接指向内置「默认转写」。
  @discardableResult
  private mutating func linkPromptsToLibrary(in store: UserDefaults) -> Bool {
    var library = PromptLibraryModel.load(store)
    var libraryChanged = false
    var modesChanged = false

    for i in modes.indices {
      if let existingID = modes[i].promptID, library.prompt(id: existingID) != nil {
        continue
      }
      let trimmed = modes[i].trimmedPrompt
      if trimmed.isEmpty || trimmed == VoiceAction.standard || trimmed == VoiceAction.legacyStandard
        || trimmed == PromptTemplate.defaultTranscriptionText.trimmingCharacters(
          in: .whitespacesAndNewlines)
      {
        modes[i].promptID = library.defaultPrompt.id
        modesChanged = true
      } else if let matched = library.prompts.first(where: { $0.trimmedContent == trimmed }) {
        modes[i].promptID = matched.id
        modesChanged = true
      } else {
        let rawTitle = modes[i].name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title =
          modes[i].isDefault
          ? "原全局提示词"
          : (rawTitle.isEmpty ? "自定义提示词" : rawTitle)
        let created = library.add(
          title: title,
          content: trimmed
        )
        modes[i].promptID = created.id
        libraryChanged = true
        modesChanged = true
      }
    }

    if libraryChanged {
      library.save(store, notify: false)
    }
    return modesChanged
  }

  func save(_ store: UserDefaults = .standard, notify: Bool = true) {
    var copy = self
    copy.normalize()
    if let data = try? JSONEncoder().encode(copy) {
      store.set(data, forKey: Self.storageKey)
      if store === UserDefaults.standard {
        Self.cacheLock.withLock { Self.cachedStandard = copy }
      }
      if notify {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
      }
    }
  }

  func mode(id: UUID) -> DictationMode? {
    modes.first { $0.id == id }
  }

  /// 录音时 Option + 1–9 切换对应的模式（1 为默认模式，2–9 为后续列表模式）。
  func mode(atOptionNumber number: Int) -> DictationMode? {
    guard number >= 1, number <= modes.count else { return nil }
    return modes[number - 1]
  }

  func resolveInitial(app: String, url: String? = nil, forcedModeID: UUID? = nil) -> DictationMode {
    if let forcedModeID, let forced = mode(id: forcedModeID) {
      return forced
    }
    if let url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      if let matched = modes.first(where: { mode in
        !mode.isDefault && mode.enabled
          && mode.urls.contains { Self.urlMatches(activeURL: url, pattern: $0) }
      }) {
        return matched
      }
    }
    if !app.isEmpty {
      if let matched = modes.first(where: { mode in
        !mode.isDefault && mode.enabled && mode.apps.contains(app)
      }) {
        return matched
      }
    }
    return defaultMode
  }

  /// 检查转写原文开头是否命中已启用自定义模式的语音触发词。
  func matchTriggerWord(in transcript: String) -> (mode: DictationMode, stripped: String)? {
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    var candidates: [(mode: DictationMode, word: String)] = []
    for mode in modes where !mode.isDefault && mode.enabled {
      for rawWord in mode.triggerWords {
        let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
        if !word.isEmpty {
          candidates.append((mode, word))
        }
      }
    }
    guard !candidates.isEmpty else { return nil }
    candidates.sort { $0.word.count > $1.word.count }

    for candidate in candidates {
      guard
        let range = trimmed.range(of: candidate.word, options: [.anchored, .caseInsensitive])
      else { continue }
      // 英文/数字触发词要求后接非词字符边界，避免 "code" 误匹配 "codebase"。
      if let lastChar = candidate.word.last,
        let lastScalar = lastChar.unicodeScalars.first, lastChar.unicodeScalars.count == 1,
        lastScalar.isASCII && CharacterSet.alphanumerics.contains(lastScalar),
        range.upperBound < trimmed.endIndex
      {
        let nextChar = trimmed[range.upperBound]
        if let nextScalar = nextChar.unicodeScalars.first, nextChar.unicodeScalars.count == 1,
          nextScalar.isASCII
            && (CharacterSet.alphanumerics.contains(nextScalar) || nextScalar == "_"
              || nextScalar == "-")
        {
          continue
        }
      }
      let remainder = trimmed[range.upperBound...]
      let cleaned = stripLeadingSeparators(String(remainder))
      return (candidate.mode, cleaned.isEmpty ? trimmed : cleaned)
    }
    return nil
  }

  mutating func assignApps(_ apps: [String], to id: UUID) {
    guard let target = modes.firstIndex(where: { $0.id == id }), !modes[target].isDefault else {
      return
    }
    let uniqueApps = apps.filter { !$0.isEmpty }
    guard !uniqueApps.isEmpty else { return }
    for i in modes.indices {
      modes[i].apps.removeAll { uniqueApps.contains($0) }
    }
    for app in uniqueApps where !modes[target].apps.contains(app) {
      modes[target].apps.append(app)
    }
  }

  mutating func addURL(_ rawURL: String, to id: UUID) {
    guard let target = modes.firstIndex(where: { $0.id == id }), !modes[target].isDefault else {
      return
    }
    let normalized = Self.normalizeURLPattern(rawURL)
    guard !normalized.isEmpty else { return }
    if !modes[target].urls.contains(normalized) {
      modes[target].urls.append(normalized)
    }
  }

  mutating func addTriggerWord(_ rawWord: String, to id: UUID) {
    guard let target = modes.firstIndex(where: { $0.id == id }), !modes[target].isDefault else {
      return
    }
    let cleaned = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return }
    if !modes[target].triggerWords.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) {
      modes[target].triggerWords.append(cleaned)
    }
  }

  mutating func removeMode(id: UUID) {
    guard let index = modes.firstIndex(where: { $0.id == id }), !modes[index].isDefault else {
      return
    }
    modes.remove(at: index)
  }

  static func normalizeURLPattern(_ raw: String) -> String {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    for scheme in ["https://", "http://"] where value.hasPrefix(scheme) {
      value.removeFirst(scheme.count)
    }
    if value.hasPrefix("www.") {
      value.removeFirst(4)
    }
    while value.hasSuffix("/") {
      value.removeLast()
    }
    return value
  }

  static func urlMatches(activeURL: String, pattern: String) -> Bool {
    let normPattern = normalizeURLPattern(pattern)
    guard !normPattern.isEmpty else { return false }

    let normActive = normalizeURLPattern(activeURL)
    guard !normActive.isEmpty else { return false }

    if normPattern.contains("/") {
      return normActive == normPattern || normActive.hasPrefix(normPattern + "/")
        || normActive.hasPrefix(normPattern + "?")
    }

    let activeHost: String
    if let slash = normActive.firstIndex(of: "/") {
      activeHost = String(normActive[..<slash])
    } else {
      activeHost = normActive
    }
    let hostWithoutPort = activeHost.split(separator: ":").first.map(String.init) ?? activeHost
    return hostWithoutPort == normPattern || hostWithoutPort.hasSuffix("." + normPattern)
  }

  private func stripLeadingSeparators(_ text: String) -> String {
    let separators: Set<Character> = [" ", "\t", "\n", "，", ",", "：", ":", "。", "、", "-", "—", "!", "！"]
    var idx = text.startIndex
    while idx < text.endIndex, separators.contains(text[idx]) {
      idx = text.index(after: idx)
    }
    return String(text[idx...])
  }

  // MARK: - Legacy Migration

  private struct LegacySceneSkill: Codable {
    var id = UUID()
    var name: String
    var prompt: String
    var symbol = "sparkles"
    var enabled = true
    var apps: [String] = []
  }

  private struct LegacySkills: Codable {
    var enabled = true
    var prompt = VoiceAction.standard
    var scenes: [LegacySceneSkill] = []
  }

  private static func migrateFromLegacy(_ store: UserDefaults) -> Self {
    let globalPolish =
      store.object(forKey: DictationPolish.enabledKey) == nil
      ? true : store.bool(forKey: DictationPolish.enabledKey)
    let threshold =
      store.object(forKey: ShortDictation.key) as? Int ?? ShortDictation.defaultThreshold
    let cjkSpacing =
      store.object(forKey: CJKSpacing.enabledKey) == nil
      ? true : store.bool(forKey: CJKSpacing.enabledKey)
    let trimPeriod =
      store.object(forKey: TrailingPunctuationTrimmer.enabledKey) == nil
      ? true : store.bool(forKey: TrailingPunctuationTrimmer.enabledKey)

    if let data = store.data(forKey: "skills.v1"),
      let legacy = try? JSONDecoder().decode(LegacySkills.self, from: data)
    {
      let defaultPrompt =
        legacy.prompt == VoiceAction.legacyStandard ? VoiceAction.standard : legacy.prompt
      var items: [DictationMode] = [
        .makeDefault(
          prompt: defaultPrompt,
          llmPolishEnabled: globalPolish && legacy.enabled,
          shortDictationThreshold: threshold,
          cjkSpacingEnabled: cjkSpacing,
          trimTrailingPeriod: trimPeriod
        )
      ]
      for scene in legacy.scenes {
        items.append(
          DictationMode(
            id: scene.id,
            name: scene.name,
            symbol: scene.symbol,
            isDefault: false,
            enabled: scene.enabled,
            apps: scene.apps,
            llmPolishEnabled: globalPolish,
            prompt: scene.prompt,
            shortDictationThreshold: threshold,
            cjkSpacingEnabled: cjkSpacing,
            trimTrailingPeriod: trimPeriod
          )
        )
      }
      return ModeStoreModel(modes: items)
    }

    let oldPrompts = store.dictionary(forKey: "prompts") as? [String: String] ?? VoiceAction.defaults
    let defaultPrompt = oldPrompts["*"] ?? VoiceAction.standard
    var items: [DictationMode] = [
      .makeDefault(
        prompt: defaultPrompt,
        llmPolishEnabled: globalPolish,
        shortDictationThreshold: threshold,
        cjkSpacingEnabled: cjkSpacing,
        trimTrailingPeriod: trimPeriod
      )
    ]

    for app in oldPrompts.keys.sorted() where app != "*" {
      let (title, icon) =
        switch app {
        case "com.openai.codex": ("编程开发", "chevron.left.forwardslash.chevron.right")
        case "com.tencent.xinWeChat": ("微信聊天", "bubble.left")
        default: (app, "app")
        }
      items.append(
        DictationMode(
          name: title,
          symbol: icon,
          isDefault: false,
          enabled: true,
          apps: [app],
          llmPolishEnabled: globalPolish,
          prompt: oldPrompts[app] ?? VoiceAction.standard,
          shortDictationThreshold: threshold,
          smartPolishSkipEnabled: app == "com.tencent.xinWeChat" && threshold > 0,
          cjkSpacingEnabled: cjkSpacing,
          trimTrailingPeriod: trimPeriod
        )
      )
    }

    items += [
      DictationMode(
        name: "工作汇报",
        symbol: "briefcase",
        isDefault: false,
        enabled: false,
        llmPolishEnabled: true,
        prompt: "按已完成事项、当前进展、风险和下一步整理汇报。只列出提到的内容，保留负责人、日期和具体数据，不编造结论。",
        shortDictationThreshold: threshold,
        cjkSpacingEnabled: cjkSpacing,
        trimTrailingPeriod: false
      ),
      DictationMode(
        name: "商务邮件",
        symbol: "envelope",
        isDefault: false,
        enabled: false,
        llmPolishEnabled: true,
        prompt: "将口述整理成简洁、礼貌的邮件正文，突出目的和需要对方确认的事项，不虚构称呼、署名或承诺。",
        shortDictationThreshold: threshold,
        cjkSpacingEnabled: cjkSpacing,
        trimTrailingPeriod: false
      ),
      DictationMode(
        name: "AI 提示词",
        symbol: "sparkles",
        isDefault: false,
        enabled: false,
        llmPolishEnabled: true,
        prompt: "把口述整理成清晰的 AI 提示词，保留目标、背景、约束和输出格式，不执行任务。",
        shortDictationThreshold: threshold,
        cjkSpacingEnabled: cjkSpacing,
        trimTrailingPeriod: false
      ),
    ]

    return ModeStoreModel(modes: items)
  }
}
