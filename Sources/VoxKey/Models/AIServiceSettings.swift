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
  var resourceID: String

  init(
    id: UUID = UUID(), name: String = SpeechServiceProvider.doubao.title,
    provider: SpeechServiceProvider = .doubao, apiKey: String = "",
    resourceID: String = SpeechServiceProvider.doubao.defaultResourceID
  ) {
    self.id = id
    self.name = name
    self.provider = provider
    self.apiKey = apiKey
    self.resourceID = resourceID
  }
}

enum TextModelProvider: String, CaseIterable, Codable, Identifiable, Sendable {
  case deepSeek

  var id: Self { self }
  var title: String { "DeepSeek" }
  var iconAssetName: String {
    switch self {
    case .deepSeek: "ProviderDeepSeek"
    }
  }

  func makeAdapter() -> any TextProcessingProviderAdapter {
    switch self {
    case .deepSeek: DeepSeekTextProviderAdapter()
    }
  }
}

struct TextModelService: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var name: String
  var provider: TextModelProvider
  var apiKey: String
  var model: String

  init(
    id: UUID = UUID(), name: String = TextModelProvider.deepSeek.title,
    provider: TextModelProvider = .deepSeek, apiKey: String = "",
    model: String = "deepseek-flash"
  ) {
    self.id = id
    self.name = name
    self.provider = provider
    self.apiKey = apiKey
    self.model = model
  }
}

struct AIServiceSettings: Codable, Equatable, Sendable {
  var speechServices: [SpeechService]
  var textServices: [TextModelService]
  var selectedSpeechServiceID: UUID?
  var selectedTextServiceID: UUID?

  static var defaults: Self {
    let speech = SpeechService()
    let text = TextModelService()
    return Self(
      speechServices: [speech], textServices: [text], selectedSpeechServiceID: speech.id,
      selectedTextServiceID: text.id)
  }

  var activeSpeechService: SpeechService? {
    speechServices.first { $0.id == selectedSpeechServiceID } ?? speechServices.first
  }

  var activeTextService: TextModelService? {
    textServices.first { $0.id == selectedTextServiceID } ?? textServices.first
  }

  mutating func normalize() {
    if speechServices.isEmpty { speechServices = Self.defaults.speechServices }
    if textServices.isEmpty { textServices = Self.defaults.textServices }
    if !speechServices.contains(where: { $0.id == selectedSpeechServiceID }) {
      selectedSpeechServiceID = speechServices.first?.id
    }
    if !textServices.contains(where: { $0.id == selectedTextServiceID }) {
      selectedTextServiceID = textServices.first?.id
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
}

enum AIServiceStore {
  private static let directoryName = "VoxKey"
  private static let fileName = "ai-services.json"
  private static let migrationKey = "aiServices.keychainMigration.v1"
  private static let migrationWarningKey = "aiServices.keychainMigrationWarning"

  static var migrationWarning: String? {
    UserDefaults.standard.string(forKey: migrationWarningKey)
  }

  static var fileURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(directoryName, isDirectory: true)
      .appendingPathComponent(fileName)
  }

  static func load() throws -> AIServiceSettings {
    let fileManager = FileManager.default
    let defaults = UserDefaults.standard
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

    let needsCredentialMigration = !defaults.bool(forKey: migrationKey)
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
  }
}
