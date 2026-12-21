import Foundation
import Observation

enum DictionarySource: String, Codable, CaseIterable, Sendable {
  case auto
  case manual
}

struct DictionaryEntry: Codable, Identifiable, Equatable, Sendable {
  var id: UUID
  var word: String
  var aliases: [String]
  var source: DictionarySource
  var createdAt: Date

  enum CodingKeys: String, CodingKey {
    case id, word, aliases, source, createdAt
  }

  init(
    id: UUID = UUID(),
    word: String,
    aliases: [String] = [],
    source: DictionarySource = .manual,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.word = word
    self.aliases = aliases
    self.source = source
    self.createdAt = createdAt
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    word = try container.decode(String.self, forKey: .word)
    aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
    source = try container.decodeIfPresent(DictionarySource.self, forKey: .source) ?? .manual
    createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
  }
}

struct ReplacementRule: Codable, Identifiable, Equatable, Sendable {
  var id: UUID
  var from: String
  var to: String
  var enabled: Bool
  var createdAt: Date

  enum CodingKeys: String, CodingKey {
    case id, from, to, enabled, createdAt
  }

  init(
    id: UUID = UUID(),
    from: String,
    to: String,
    enabled: Bool = true,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.from = from
    self.to = to
    self.enabled = enabled
    self.createdAt = createdAt
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    from = try container.decode(String.self, forKey: .from)
    to = try container.decode(String.self, forKey: .to)
    enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
  }
}

@MainActor @Observable final class DictionaryStore {
  static let shared = DictionaryStore()

  private static let entriesKey = "dictionary.entries.v1"
  private static let replacementRulesKey = "dictionary.replacementRules.v1"
  private static let legacyWordsKey = "words"
  private static let autoLearnEnabledKey = "dictionary.autoLearn.enabled"
  private static let autoLearnThresholdKey = "dictionary.autoLearn.threshold"
  nonisolated static let maxEntries = 5000
  nonisolated static let maxWordLength = 80
  nonisolated static let maxReplacementRules = 2000
  nonisolated static let maxReplacementLength = 200

  var entries: [DictionaryEntry] = []
  var replacementRules: [ReplacementRule] = []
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

    if let data = defaults.data(forKey: Self.replacementRulesKey),
      let decoded = try? JSONDecoder().decode([ReplacementRule].self, from: data)
    {
      self.replacementRules = decoded
    }
  }

  @discardableResult
  func add(_ rawWord: String, aliases rawAliases: [String] = [], source: DictionarySource = .manual)
    -> Bool
  {
    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty, word.count <= Self.maxWordLength else {
      return false
    }
    let cleanedAliases = Self.normalizeAliases(rawAliases, excluding: word)
    if let index = entries.firstIndex(where: {
      $0.word.caseInsensitiveCompare(word) == .orderedSame
    }) {
      guard !cleanedAliases.isEmpty else { return false }
      var existing = entries[index].aliases
      var changed = false
      for alias in cleanedAliases {
        if !existing.contains(where: { $0.caseInsensitiveCompare(alias) == .orderedSame }) {
          existing.append(alias)
          changed = true
        }
      }
      if changed {
        entries[index].aliases = existing
        persist()
      }
      return changed
    }
    guard entries.count < Self.maxEntries else { return false }
    entries.insert(
      DictionaryEntry(word: word, aliases: cleanedAliases, source: source),
      at: 0
    )
    persist()
    return true
  }

  /// 本地零延迟确定性替换：合并独立替换规则与词典词条中的常见误识别词（aliases），最长匹配优先。
  func applyReplacements(to text: String) -> String {
    Self.applyReplacements(to: text, entries: entries, rules: replacementRules)
  }

  nonisolated static func applyReplacements(
    to text: String, entries: [DictionaryEntry], rules: [ReplacementRule] = []
  ) -> String {
    guard !text.isEmpty else { return text }
    var pairs: [(alias: String, target: String)] = []
    var seenLower = Set<String>()

    for rule in rules where rule.enabled {
      let from = rule.from.trimmingCharacters(in: .whitespacesAndNewlines)
      let to = rule.to.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !from.isEmpty, !to.isEmpty, from != to else { continue }
      if seenLower.insert(from.lowercased()).inserted {
        pairs.append((from, to))
      }
    }

    for entry in entries where !entry.aliases.isEmpty {
      for alias in entry.aliases where !alias.isEmpty && alias != entry.word {
        if seenLower.insert(alias.lowercased()).inserted {
          pairs.append((alias, entry.word))
        }
      }
    }
    guard !pairs.isEmpty else { return text }
    // 最长匹配优先，避免短词抢先替换长词的一部分。
    pairs.sort { $0.alias.count > $1.alias.count }

    var result = text
    for (alias, target) in pairs {
      result = replaceOccurrences(of: alias, with: target, in: result)
    }
    return result
  }

  @discardableResult
  func updateEntry(id: UUID, word rawWord: String, aliases rawAliases: [String]) -> Bool {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty, word.count <= Self.maxWordLength else { return false }
    if entries.contains(where: {
      $0.id != id && $0.word.caseInsensitiveCompare(word) == .orderedSame
    }) {
      return false
    }
    entries[index].word = word
    entries[index].aliases = Self.normalizeAliases(rawAliases, excluding: word)
    persist()
    return true
  }

  @discardableResult
  func addReplacement(from rawFrom: String, to rawTo: String) -> Bool {
    let from = Self.sanitizeSingleLine(rawFrom)
    let to = Self.sanitizeSingleLine(rawTo)
    guard !from.isEmpty, !to.isEmpty, from != to,
      from.count <= Self.maxReplacementLength, to.count <= Self.maxReplacementLength
    else { return false }

    if let index = replacementRules.firstIndex(where: {
      $0.from.caseInsensitiveCompare(from) == .orderedSame
    }) {
      replacementRules[index].from = from
      replacementRules[index].to = to
      replacementRules[index].enabled = true
      persistReplacements()
      return true
    }

    guard replacementRules.count < Self.maxReplacementRules else { return false }
    replacementRules.insert(ReplacementRule(from: from, to: to), at: 0)
    persistReplacements()
    return true
  }

  @discardableResult
  func updateReplacement(id: UUID, from rawFrom: String, to rawTo: String) -> Bool {
    guard let index = replacementRules.firstIndex(where: { $0.id == id }) else { return false }
    let from = Self.sanitizeSingleLine(rawFrom)
    let to = Self.sanitizeSingleLine(rawTo)
    guard !from.isEmpty, !to.isEmpty, from != to,
      from.count <= Self.maxReplacementLength, to.count <= Self.maxReplacementLength
    else { return false }
    if replacementRules.contains(where: {
      $0.id != id && $0.from.caseInsensitiveCompare(from) == .orderedSame
    }) {
      return false
    }
    replacementRules[index].from = from
    replacementRules[index].to = to
    persistReplacements()
    return true
  }

  func setReplacementEnabled(_ enabled: Bool, id: UUID) {
    guard let index = replacementRules.firstIndex(where: { $0.id == id }) else { return }
    replacementRules[index].enabled = enabled
    persistReplacements()
  }

  func removeReplacement(_ id: UUID) {
    replacementRules.removeAll { $0.id == id }
    persistReplacements()
  }

  func containsReplacement(from rawFrom: String, excluding id: UUID? = nil) -> Bool {
    let from = Self.sanitizeSingleLine(rawFrom)
    guard !from.isEmpty else { return false }
    return replacementRules.contains {
      $0.id != id && $0.from.caseInsensitiveCompare(from) == .orderedSame
    }
  }

  nonisolated private static func sanitizeSingleLine(_ text: String) -> String {
    text
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  nonisolated private static func normalizeAliases(_ raw: [String], excluding word: String)
    -> [String]
  {
    var result: [String] = []
    for item in raw {
      let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.count >= 2, trimmed.count <= maxWordLength,
        trimmed.caseInsensitiveCompare(word) != .orderedSame,
        !result.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
      else { continue }
      result.append(trimmed)
    }
    return result
  }

  nonisolated private static func replaceOccurrences(
    of alias: String, with target: String, in text: String
  ) -> String {
    let asciiOnly = alias.unicodeScalars.allSatisfy(\.isASCII)
    var output = ""
    var copyCursor = text.startIndex
    var searchCursor = text.startIndex
    var matchedAny = false

    while searchCursor < text.endIndex,
      let range = text.range(
        of: alias, options: [.caseInsensitive], range: searchCursor..<text.endIndex)
    {
      if asciiOnly && !hasASCIIWordBoundaries(range, in: text) {
        searchCursor = range.upperBound
        continue
      }
      if !matchedAny {
        output.reserveCapacity(text.count)
        matchedAny = true
      }
      output.append(contentsOf: text[copyCursor..<range.lowerBound])
      output.append(target)
      copyCursor = range.upperBound
      searchCursor = range.upperBound
    }
    guard matchedAny else { return text }
    output.append(contentsOf: text[copyCursor..<text.endIndex])
    return output
  }

  nonisolated private static func hasASCIIWordBoundaries(
    _ range: Range<String.Index>, in text: String
  ) -> Bool {
    if range.lowerBound > text.startIndex {
      let prev = text[text.index(before: range.lowerBound)]
      if isASCIIWordChar(prev) { return false }
    }
    if range.upperBound < text.endIndex {
      let next = text[range.upperBound]
      if isASCIIWordChar(next) { return false }
    }
    return true
  }

  nonisolated private static func isASCIIWordChar(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    return scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)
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

  private func persistReplacements() {
    let defaults = UserDefaults.standard
    if let data = try? JSONEncoder().encode(replacementRules) {
      defaults.set(data, forKey: Self.replacementRulesKey)
    }
  }
}
