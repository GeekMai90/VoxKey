import Foundation

enum SpeechServiceProvider: String, CaseIterable, Codable, Identifiable, Sendable {
  case doubao

  var id: Self { self }
  var title: String { "豆包 · 火山引擎" }
  var defaultResourceID: String { "volc.seedasr.sauc.duration" }
  var iconAssetName: String {
    switch self {
    case .doubao: "ProviderDoubao"
    }
  }

  func makeAdapter() -> any SpeechRecognitionProviderAdapter {
    switch self {
    case .doubao: DoubaoSpeechProviderAdapter()
    }
  }
}

struct SpeechService: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var name: String
  var provider: SpeechServiceProvider
  var apiKey: String
  var model: String
  var resourceID: String
  var boostingTableID: String
  var correctTableID: String

  enum CodingKeys: String, CodingKey {
    case id, name, provider, apiKey, model, resourceID, boostingTableID, correctTableID
  }

  var capabilities: SpeechProviderCapabilities {
    provider.makeAdapter().capabilities(for: self)
  }

  init(
    id: UUID = UUID(), name: String = SpeechServiceProvider.doubao.title,
    provider: SpeechServiceProvider = .doubao, apiKey: String = "",
    model: String = "",
    resourceID: String = SpeechServiceProvider.doubao.defaultResourceID,
    boostingTableID: String = "",
    correctTableID: String = ""
  ) {
    self.id = id
    self.name = name
    self.provider = provider
    self.apiKey = apiKey
    self.model = model
    self.resourceID = resourceID
    self.boostingTableID = boostingTableID
    self.correctTableID = correctTableID
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    provider = try container.decodeIfPresent(SpeechServiceProvider.self, forKey: .provider) ?? .doubao
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? provider.title
    apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
    model = try container.decodeIfPresent(String.self, forKey: .model) ?? ""
    resourceID = try container.decodeIfPresent(String.self, forKey: .resourceID) ?? provider.defaultResourceID
    boostingTableID = try container.decodeIfPresent(String.self, forKey: .boostingTableID) ?? ""
    correctTableID = try container.decodeIfPresent(String.self, forKey: .correctTableID) ?? ""
  }
}

enum TextModelProvider: String, CaseIterable, Codable, Identifiable, Sendable {
  case deepSeek
  case doubaoArk
  case openAICompatible

  var id: Self { self }
  var title: String {
    switch self {
    case .deepSeek: "DeepSeek"
    case .doubaoArk: "火山方舟"
    case .openAICompatible: "OpenAI 兼容"
    }
  }
  var defaultBaseURL: String {
    switch self {
    case .deepSeek: "https://api.deepseek.com"
    case .doubaoArk: "https://ark.cn-beijing.volces.com/api/v3"
    case .openAICompatible: ""
    }
  }
  var defaultModel: String {
    switch self {
    case .deepSeek: "deepseek-flash"
    case .doubaoArk: "doubao-seed-2-1-lite-260915"
    case .openAICompatible: ""
    }
  }
  var showsBaseURLField: Bool {
    self != .deepSeek
  }
  var sendsDisabledThinking: Bool {
    switch self {
    case .deepSeek, .doubaoArk: true
    case .openAICompatible: false
    }
  }
  var iconAssetName: String {
    switch self {
    case .deepSeek: "ProviderDeepSeek"
    case .doubaoArk: "ProviderDoubao"
    case .openAICompatible: "sf:network"
    }
  }

  func makeAdapter() -> any TextProcessingProviderAdapter {
    OpenAICompatibleTextProviderAdapter()
  }
}

struct TextModelService: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var name: String
  var provider: TextModelProvider
  var apiKey: String
  var model: String
  var baseURL: String
  var enableFastTier: Bool

  enum CodingKeys: String, CodingKey {
    case id, name, provider, apiKey, model, baseURL, enableFastTier
  }

  init(
    id: UUID = UUID(), name: String? = nil,
    provider: TextModelProvider = .deepSeek, apiKey: String = "",
    model: String? = nil, baseURL: String? = nil,
    enableFastTier: Bool = false
  ) {
    self.id = id
    self.name = name ?? provider.title
    self.provider = provider
    self.apiKey = apiKey
    self.model = model ?? provider.defaultModel
    self.baseURL = baseURL ?? provider.defaultBaseURL
    self.enableFastTier = enableFastTier
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    provider =
      try container.decodeIfPresent(TextModelProvider.self, forKey: .provider) ?? .deepSeek
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? provider.title
    apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
    model = try container.decodeIfPresent(String.self, forKey: .model) ?? provider.defaultModel
    baseURL =
      try container.decodeIfPresent(String.self, forKey: .baseURL) ?? provider.defaultBaseURL
    enableFastTier = try container.decodeIfPresent(Bool.self, forKey: .enableFastTier) ?? false
  }

  var effectiveBaseURLString: String {
    let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? provider.defaultBaseURL : trimmed
  }

  var resolvedBaseURL: URL? {
    let raw = effectiveBaseURLString
    guard !raw.isEmpty,
      let url = URL(string: raw),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host, !host.isEmpty
    else { return nil }
    return url
  }

  var isLocalEndpoint: Bool {
    guard let host = resolvedBaseURL?.host?.lowercased() else { return false }
    return host == "localhost" || host == "127.0.0.1" || host == "::1"
  }

  var requiresAPIKey: Bool {
    !(provider == .openAICompatible && isLocalEndpoint)
  }

  var isConfigured: Bool {
    guard resolvedBaseURL != nil else { return false }
    guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    if requiresAPIKey {
      return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    return true
  }
}

struct ChatGPTAuthSession: Codable, Equatable, Sendable {
  var accessToken: String
  var refreshToken: String
  var expiresAt: Date
  var accountID: String?
  var email: String?
  var planType: String?

  var isValid: Bool {
    !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var needsRefresh: Bool {
    expiresAt.timeIntervalSinceNow <= 60
  }

  var accountSummary: String {
    var parts: [String] = []
    if let email, !email.isEmpty {
      parts.append(email)
    } else if let accountID, !accountID.isEmpty {
      parts.append(String(accountID.prefix(8)))
    }
    if let planType, !planType.isEmpty {
      parts.append(planType.capitalized)
    }
    return parts.isEmpty ? "已登录" : parts.joined(separator: " · ")
  }
}

struct ChatGPTModelOption: Codable, Equatable, Identifiable, Sendable {
  var slug: String
  var displayName: String
  var description: String?

  var id: String { slug }

  var pickerTitle: String {
    if displayName.isEmpty || displayName.caseInsensitiveCompare(slug) == .orderedSame {
      return slug
    }
    return "\(displayName)（\(slug)）"
  }
}

enum ChatGPTReasoningEffort: String, CaseIterable, Codable, Identifiable, Sendable {
  case none
  case low
  case medium
  case high

  var id: Self { self }

  var title: String {
    switch self {
    case .none: "关闭思考（最快）"
    case .low: "低（推荐）"
    case .medium: "中（均衡）"
    case .high: "高（深度思考）"
    }
  }
}

enum QuickAskProvider: String, CaseIterable, Codable, Identifiable, Sendable {
  case chatGPT
  case deepSeek

  var id: Self { self }

  var title: String {
    switch self {
    case .chatGPT: "ChatGPT 订阅"
    case .deepSeek: "DeepSeek 联网问答"
    }
  }

  var defaultModel: String {
    switch self {
    case .chatGPT: ""
    case .deepSeek: "deepseek-v4-pro"
    }
  }

  var presetModels: [String] {
    switch self {
    case .chatGPT: []
    case .deepSeek: ["deepseek-v4-pro", "deepseek-flash"]
    }
  }

  var iconAssetName: String {
    switch self {
    case .chatGPT: "ProviderChatGPT"
    case .deepSeek: "ProviderDeepSeek"
    }
  }

  func makeAdapter() -> any QuickAskProviderAdapter {
    switch self {
    case .chatGPT: ChatGPTQuickAskProviderAdapter()
    case .deepSeek: DeepSeekQuickAskProviderAdapter()
    }
  }
}

struct QuickAskService: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var name: String
  var provider: QuickAskProvider
  var apiKey: String
  var model: String
  var enableWebSearch: Bool
  var enableFastMode: Bool
  var reasoningEffort: ChatGPTReasoningEffort
  var chatGPTAuth: ChatGPTAuthSession?
  var availableModels: [ChatGPTModelOption]

  enum CodingKeys: String, CodingKey {
    case id, name, provider, apiKey, model, enableWebSearch, enableFastMode, reasoningEffort,
      chatGPTAuth, availableModels
  }

  init(
    id: UUID = UUID(),
    name: String? = nil,
    provider: QuickAskProvider = .chatGPT,
    apiKey: String = "",
    model: String? = nil,
    enableWebSearch: Bool = true,
    enableFastMode: Bool = false,
    reasoningEffort: ChatGPTReasoningEffort = .low,
    chatGPTAuth: ChatGPTAuthSession? = nil,
    availableModels: [ChatGPTModelOption] = []
  ) {
    self.id = id
    self.name = name ?? provider.title
    self.provider = provider
    self.apiKey = apiKey
    self.model = model ?? provider.defaultModel
    self.enableWebSearch = enableWebSearch
    self.enableFastMode = enableFastMode
    self.reasoningEffort = reasoningEffort
    self.chatGPTAuth = chatGPTAuth
    self.availableModels = availableModels
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    provider = try container.decodeIfPresent(QuickAskProvider.self, forKey: .provider) ?? .chatGPT
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? provider.title
    apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
    model = try container.decodeIfPresent(String.self, forKey: .model) ?? provider.defaultModel
    enableWebSearch = try container.decodeIfPresent(Bool.self, forKey: .enableWebSearch) ?? true
    enableFastMode = try container.decodeIfPresent(Bool.self, forKey: .enableFastMode) ?? false
    reasoningEffort =
      try container.decodeIfPresent(ChatGPTReasoningEffort.self, forKey: .reasoningEffort) ?? .low
    chatGPTAuth = try container.decodeIfPresent(ChatGPTAuthSession.self, forKey: .chatGPTAuth)
    availableModels =
      try container.decodeIfPresent([ChatGPTModelOption].self, forKey: .availableModels) ?? []
  }

  var isConfigured: Bool {
    let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedModel.isEmpty else { return false }
    switch provider {
    case .chatGPT:
      return chatGPTAuth?.isValid == true
    case .deepSeek:
      return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  var displayTitle: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? provider.title : trimmed
  }

  var displayModelName: String {
    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "未选择模型" }
    if let option = availableModels.first(where: { $0.slug == trimmed }),
      !option.displayName.isEmpty
    {
      return option.displayName
    }
    return trimmed
  }

  var historyModelName: String {
    let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
    switch provider {
    case .chatGPT:
      let base = trimmedModel.isEmpty ? "ChatGPT" : "ChatGPT · \(trimmedModel)"
      return enableWebSearch ? "\(base)（联网）" : base
    case .deepSeek:
      let base = trimmedModel.isEmpty ? provider.defaultModel : trimmedModel
      return enableWebSearch ? "\(base)（联网）" : base
    }
  }
}

enum VoiceCommandModelSelection: Codable, Equatable, Hashable, Sendable {
  case followQuickAsk
  case quickAsk(UUID)
  case text(UUID)

  private enum CodingKeys: String, CodingKey {
    case mode, serviceID
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "followQuickAsk"
    let id = try c.decodeIfPresent(UUID.self, forKey: .serviceID)
    switch mode {
    case "quickAsk":
      if let id { self = .quickAsk(id) } else { self = .followQuickAsk }
    case "text":
      if let id { self = .text(id) } else { self = .followQuickAsk }
    default:
      self = .followQuickAsk
    }
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .followQuickAsk:
      try c.encode("followQuickAsk", forKey: .mode)
    case .quickAsk(let id):
      try c.encode("quickAsk", forKey: .mode)
      try c.encode(id, forKey: .serviceID)
    case .text(let id):
      try c.encode("text", forKey: .mode)
      try c.encode(id, forKey: .serviceID)
    }
  }
}

enum ResolvedVoiceCommandModel: Equatable, Sendable {
  case quickAsk(QuickAskService)
  case text(TextModelService)
  case unavailable(String)

  var displayLabel: String {
    switch self {
    case .quickAsk(let s):
      return s.displayTitle
    case .text(let s):
      let model = s.model.trimmingCharacters(in: .whitespacesAndNewlines)
      return model.isEmpty ? s.name : "\(s.name) · \(model)"
    case .unavailable:
      return "未配置"
    }
  }
}

struct AIServiceSettings: Codable, Equatable, Sendable {
  var speechServices: [SpeechService]
  var textServices: [TextModelService]
  var quickAskServices: [QuickAskService]
  var selectedSpeechServiceID: UUID?
  var selectedTextServiceID: UUID?
  var selectedQuickAskServiceID: UUID?
  var voiceCommandModelSelection: VoiceCommandModelSelection

  enum CodingKeys: String, CodingKey {
    case speechServices
    case textServices
    case quickAskServices
    case selectedSpeechServiceID
    case selectedTextServiceID
    case selectedQuickAskServiceID
    case voiceCommandModelSelection
  }

  init(
    speechServices: [SpeechService],
    textServices: [TextModelService],
    quickAskServices: [QuickAskService] = Self.defaultQuickAskServices,
    selectedSpeechServiceID: UUID?,
    selectedTextServiceID: UUID?,
    selectedQuickAskServiceID: UUID? = nil,
    voiceCommandModelSelection: VoiceCommandModelSelection = .followQuickAsk
  ) {
    self.speechServices = speechServices
    self.textServices = textServices
    self.quickAskServices = quickAskServices
    self.selectedSpeechServiceID = selectedSpeechServiceID
    self.selectedTextServiceID = selectedTextServiceID
    self.selectedQuickAskServiceID = selectedQuickAskServiceID ?? quickAskServices.first?.id
    self.voiceCommandModelSelection = voiceCommandModelSelection
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    speechServices =
      try container.decodeIfPresent([SpeechService].self, forKey: .speechServices) ?? []
    textServices =
      try container.decodeIfPresent([TextModelService].self, forKey: .textServices) ?? []
    quickAskServices =
      try container.decodeIfPresent([QuickAskService].self, forKey: .quickAskServices) ?? []
    selectedSpeechServiceID = try container.decodeIfPresent(
      UUID.self, forKey: .selectedSpeechServiceID)
    selectedTextServiceID = try container.decodeIfPresent(
      UUID.self, forKey: .selectedTextServiceID)
    selectedQuickAskServiceID = try container.decodeIfPresent(
      UUID.self, forKey: .selectedQuickAskServiceID)
    voiceCommandModelSelection =
      try container.decodeIfPresent(
        VoiceCommandModelSelection.self, forKey: .voiceCommandModelSelection) ?? .followQuickAsk
  }

  static var defaultQuickAskServices: [QuickAskService] {
    [
      QuickAskService(provider: .chatGPT),
      QuickAskService(provider: .deepSeek),
    ]
  }

  static var defaults: Self {
    let speech = SpeechService()
    let text = TextModelService()
    let quickAsk = defaultQuickAskServices
    return Self(
      speechServices: [speech],
      textServices: [text],
      quickAskServices: quickAsk,
      selectedSpeechServiceID: speech.id,
      selectedTextServiceID: text.id,
      selectedQuickAskServiceID: quickAsk.first?.id)
  }

  var activeSpeechService: SpeechService? {
    speechServices.first { $0.id == selectedSpeechServiceID } ?? speechServices.first
  }

  var activeTextService: TextModelService? {
    textServices.first { $0.id == selectedTextServiceID } ?? textServices.first
  }

  var activeQuickAskService: QuickAskService? {
    quickAskServices.first { $0.id == selectedQuickAskServiceID } ?? quickAskServices.first
  }

  /// 解析当前「语音指令模型」配置（文档第 1.3、11.1 节）：
  /// - 默认跟随当前快速问答模型；
  /// - 单独指定时仅使用所选服务，若已删除或未配置，明确提示重新选择而不静默切换。
  func resolvedVoiceCommandModel() -> ResolvedVoiceCommandModel {
    switch voiceCommandModelSelection {
    case .followQuickAsk:
      guard let quickAsk = activeQuickAskService else {
        return .unavailable("请先在模型服务 → 快速问答中配置模型服务")
      }
      guard quickAsk.isConfigured else {
        let hint =
          quickAsk.provider == .chatGPT
          ? "请先在模型服务 → 快速问答中登录 ChatGPT 订阅账号并选择模型"
          : "请先在模型服务 → 快速问答中完成 \(quickAsk.displayTitle) 配置"
        return .unavailable(hint)
      }
      return .quickAsk(quickAsk)

    case .quickAsk(let id):
      guard let service = quickAskServices.first(where: { $0.id == id }) else {
        return .unavailable("原指定的语音指令模型已被删除，请前往「模型服务」重新选择或切回跟随快速问答模型")
      }
      guard service.isConfigured else {
        return .unavailable("所选语音指令模型「\(service.displayTitle)」尚未完成配置，请前往「模型服务」检查")
      }
      return .quickAsk(service)

    case .text(let id):
      guard let service = textServices.first(where: { $0.id == id }) else {
        return .unavailable("原指定的语音指令模型已被删除，请前往「模型服务」重新选择或切回跟随快速问答模型")
      }
      guard service.isConfigured else {
        return .unavailable("所选语音指令模型「\(service.name)」尚未完成配置，请前往「模型服务」检查")
      }
      return .text(service)
    }
  }

  mutating func normalize() {
    if speechServices.isEmpty { speechServices = Self.defaults.speechServices }
    if textServices.isEmpty { textServices = Self.defaults.textServices }
    if quickAskServices.isEmpty { quickAskServices = Self.defaultQuickAskServices }
    if !speechServices.contains(where: { $0.id == selectedSpeechServiceID }) {
      selectedSpeechServiceID = speechServices.first?.id
    }
    if !textServices.contains(where: { $0.id == selectedTextServiceID }) {
      selectedTextServiceID = textServices.first?.id
    }
    if !quickAskServices.contains(where: { $0.id == selectedQuickAskServiceID }) {
      selectedQuickAskServiceID = quickAskServices.first?.id
    }
  }

  @discardableResult
  mutating func addSpeechService(_ provider: SpeechServiceProvider) -> SpeechService {
    let number = speechServices.filter { $0.provider == provider }.count + 1
    let name = number == 1 ? provider.title : "\(provider.title) \(number)"
    let service = SpeechService(name: name, provider: provider)
    speechServices.append(service)
    selectedSpeechServiceID = service.id
    return service
  }

  @discardableResult
  mutating func addTextService(_ provider: TextModelProvider) -> TextModelService {
    let number = textServices.filter { $0.provider == provider }.count + 1
    let name = number == 1 ? provider.title : "\(provider.title) \(number)"
    let service = TextModelService(name: name, provider: provider)
    textServices.append(service)
    selectedTextServiceID = service.id
    return service
  }

  @discardableResult
  mutating func duplicateTextService(id: UUID) -> TextModelService? {
    guard let source = textServices.first(where: { $0.id == id }) else { return nil }
    let number = textServices.filter { $0.provider == source.provider }.count + 1
    let copy = TextModelService(
      name: "\(source.provider.title) \(number)",
      provider: source.provider,
      apiKey: source.apiKey,
      model: source.model,
      baseURL: source.baseURL,
      enableFastTier: source.enableFastTier
    )
    textServices.append(copy)
    selectedTextServiceID = copy.id
    return copy
  }

  @discardableResult
  mutating func addQuickAskService(_ provider: QuickAskProvider) -> QuickAskService {
    let number = quickAskServices.filter { $0.provider == provider }.count + 1
    let name = number == 1 ? provider.title : "\(provider.title) \(number)"
    let service = QuickAskService(name: name, provider: provider)
    quickAskServices.append(service)
    selectedQuickAskServiceID = service.id
    return service
  }

  mutating func removeSpeechService(id: UUID) {
    guard speechServices.count > 1 else { return }
    speechServices.removeAll { $0.id == id }
    normalize()
  }

  mutating func removeTextService(id: UUID) {
    guard textServices.count > 1 else { return }
    textServices.removeAll { $0.id == id }
    normalize()
  }

  mutating func removeQuickAskService(id: UUID) {
    guard quickAskServices.count > 1 else { return }
    quickAskServices.removeAll { $0.id == id }
    normalize()
  }
}

enum AIServiceStore {
  static let didChangeNotification = Notification.Name("com.geekmai.VoxKey.aiServicesDidChange")
  private static let directoryName = "VoxKey"
  private static let fileName = "ai-services.json"
  private static let migrationKey = "aiServices.keychainMigration.v1"
  private static let migrationWarningKey = "aiServices.keychainMigrationWarning"
  private static let cacheLock = NSLock()
  private nonisolated(unsafe) static var cachedSettings: AIServiceSettings?
  private nonisolated(unsafe) static var cachedModDate: Date?

  static var migrationWarning: String? {
    UserDefaults.standard.string(forKey: migrationWarningKey)
  }

  static var fileURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(directoryName, isDirectory: true)
      .appendingPathComponent(fileName)
  }

  static func invalidateCache() {
    cacheLock.withLock {
      cachedSettings = nil
      cachedModDate = nil
    }
  }

  private static func currentFileModDate() -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
  }

  static func load() throws -> AIServiceSettings {
    let fileManager = FileManager.default
    let defaults = UserDefaults.standard
    let migrationDone = defaults.bool(forKey: migrationKey)
    let modDate = currentFileModDate()
    if migrationDone, let modDate {
      if let hit = cacheLock.withLock({ cachedModDate == modDate ? cachedSettings : nil }) {
        return hit
      }
    }

    var settings: AIServiceSettings
    var needsSave = false
    if fileManager.fileExists(atPath: fileURL.path) {
      settings = try JSONDecoder().decode(AIServiceSettings.self, from: Data(contentsOf: fileURL))
      let previous = settings
      settings.normalize()
      needsSave = settings != previous
    } else {
      settings = .defaults
      needsSave = true
      if let oldResource = defaults.string(forKey: "volcengine.asrResourceID"),
        !oldResource.isEmpty
      {
        settings.speechServices[0].resourceID = oldResource
      }
    }

    let needsCredentialMigration = !migrationDone
    var oldKey: String?
    if needsCredentialMigration {
      do {
        oldKey = try LegacyKeychainCredential.read("volcengine.apiKey")
      } catch {
        if needsSave { try save(settings) }
        defaults.set(
          "旧版豆包密钥暂时无法从钥匙串读取：\(error.localizedDescription)",
          forKey: migrationWarningKey)
        return settings
      }
    }
    if let oldKey, !oldKey.isEmpty,
      let index = settings.speechServices.firstIndex(where: { $0.apiKey.isEmpty })
    {
      settings.speechServices[index].apiKey = oldKey
      needsSave = true
    }

    if needsSave { try save(settings) }
    if needsCredentialMigration {
      defaults.removeObject(forKey: "volcengine.asrResourceID")
      if oldKey != nil {
        do {
          try LegacyKeychainCredential.delete("volcengine.apiKey")
          defaults.removeObject(forKey: migrationWarningKey)
          defaults.set(true, forKey: migrationKey)
        } catch {
          defaults.set(
            "旧版豆包密钥已复制到本地配置，但从钥匙串删除失败：\(error.localizedDescription)",
            forKey: migrationWarningKey)
        }
      } else {
        defaults.removeObject(forKey: migrationWarningKey)
        defaults.set(true, forKey: migrationKey)
      }
    }
    if defaults.bool(forKey: migrationKey), let updatedModDate = currentFileModDate() {
      cacheLock.withLock {
        cachedSettings = settings
        cachedModDate = updatedModDate
      }
    }
    return settings
  }

  static func save(_ settings: AIServiceSettings) throws {
    let fileManager = FileManager.default
    let directory = fileURL.deletingLastPathComponent()
    try fileManager.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(settings)
    try data.write(to: fileURL, options: .atomic)
    try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    let updatedModDate = currentFileModDate()
    cacheLock.withLock {
      cachedSettings = settings
      cachedModDate = updatedModDate
    }
    NotificationCenter.default.post(name: didChangeNotification, object: nil)
  }

  static func updateQuickAskAuth(serviceID: UUID, session: ChatGPTAuthSession) {
    guard var settings = try? load(),
      let index = settings.quickAskServices.firstIndex(where: { $0.id == serviceID })
    else { return }
    settings.quickAskServices[index].chatGPTAuth = session
    try? save(settings)
  }
}
