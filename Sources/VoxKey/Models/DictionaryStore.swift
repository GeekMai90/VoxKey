import Foundation
import Observation

enum DictionarySource: String, Codable, CaseIterable, Sendable {
  case auto
  case manual
}

struct DictionaryEntry: Codable, Identifiable, Equatable, Sendable {
  var id: UUID
  var word: String
  var source: DictionarySource
  var createdAt: Date

  init(
    id: UUID = UUID(),
    word: String,
    source: DictionarySource = .manual,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.word = word
    self.source = source
    self.createdAt = createdAt
  }
}

@MainActor @Observable final class DictionaryStore {
  static let shared = DictionaryStore()

  private static let entriesKey = "dictionary.entries.v1"
  private static let legacyWordsKey = "words"
  private static let autoLearnEnabledKey = "dictionary.autoLearn.enabled"
  private static let autoLearnThresholdKey = "dictionary.autoLearn.threshold"
  static let maxEntries = 5000
  static let maxWordLength = 80

  var entries: [DictionaryEntry] = []
  var autoLearnEnabled: Bool {
    didSet {
      UserDefaults.standard.set(autoLearnEnabled, forKey: Self.autoLearnEnabledKey)
    }
  }
  var autoLearnThreshold: Int {
    didSet {
      let clamped = min(5, max(2, autoLearnThreshold))
      if clamped != autoLearnThreshold {
        autoLearnThreshold = clamped
        return
      }
      UserDefaults.standard.set(autoLearnThreshold, forKey: Self.autoLearnThresholdKey)
    }
  }

  private init() {
    let defaults = UserDefaults.standard
    if defaults.object(forKey: Self.autoLearnEnabledKey) == nil {
      defaults.set(true, forKey: Self.autoLearnEnabledKey)
    }
    if defaults.object(forKey: Self.autoLearnThresholdKey) == nil {
      defaults.set(2, forKey: Self.autoLearnThresholdKey)
    }
    self.autoLearnEnabled = defaults.bool(forKey: Self.autoLearnEnabledKey)
    self.autoLearnThreshold = min(5, max(2, defaults.integer(forKey: Self.autoLearnThresholdKey)))

    if let data = defaults.data(forKey: Self.entriesKey),
      let decoded = try? JSONDecoder().decode([DictionaryEntry].self, from: data)
    {
      self.entries = decoded
    } else if let legacy = defaults.stringArray(forKey: Self.legacyWordsKey), !legacy.isEmpty {
      self.entries = legacy.map { DictionaryEntry(word: $0, source: .manual) }
      persist()
    }
  }

  @discardableResult
  func add(_ rawWord: String, source: DictionarySource = .manual) -> Bool {
    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty, word.count <= Self.maxWordLength, entries.count < Self.maxEntries else {
      return false
    }
    if entries.contains(where: { $0.word.caseInsensitiveCompare(word) == .orderedSame }) {
      return false
    }
    entries.insert(DictionaryEntry(word: word, source: source), at: 0)
    persist()
    return true
  }

  @discardableResult
  func importCSV(from url: URL) -> Int {
    guard let content = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
    var added = 0
    for rawLine in content.components(separatedBy: .newlines) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let firstColumn = trimmed.split(separator: ",", maxSplits: 1).first.map(String.init) ?? trimmed
      let cleaned = firstColumn.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
      if cleaned.caseInsensitiveCompare("word") == .orderedSame
        || cleaned == "词汇" || cleaned == "词条"
      {
        continue
      }
      if add(cleaned, source: .manual) {
        added += 1
      }
    }
    return added
  }

  func remove(_ id: UUID) {
    entries.removeAll { $0.id == id }
    persist()
  }

  func contains(_ word: String) -> Bool {
    let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    return entries.contains { $0.word.caseInsensitiveCompare(trimmed) == .orderedSame }
  }

  private func persist() {
    let defaults = UserDefaults.standard
    if let data = try? JSONEncoder().encode(entries) {
      defaults.set(data, forKey: Self.entriesKey)
    }
    // 同步写入旧的 words 数组，确保语音转写热词接口无缝读取。
    defaults.set(entries.map(\.word), forKey: Self.legacyWordsKey)
  }
}
