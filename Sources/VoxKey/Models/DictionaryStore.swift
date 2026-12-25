import Foundation
import Observation

enum DictionarySource: String, Codable, CaseIterable, Sendable {
  case auto
  case manual
}

struct AutoLearnedEvent: Codable, Identifiable, Equatable, Sendable {
  var id: UUID
  var word: String
  var addedAliases: [String]
  var wasNewEntry: Bool
  var learnedAt: Date

  enum CodingKeys: String, CodingKey {
    case id, word, addedAliases, wasNewEntry, learnedAt
  }

  init(
    id: UUID = UUID(),
    word: String,
    addedAliases: [String] = [],
    wasNewEntry: Bool,
    learnedAt: Date = Date()
  ) {
    self.id = id
    self.word = word
    self.addedAliases = addedAliases
    self.wasNewEntry = wasNewEntry
    self.learnedAt = learnedAt
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    word = try container.decode(String.self, forKey: .word)
    addedAliases = try container.decodeIfPresent([String].self, forKey: .addedAliases) ?? []
    wasNewEntry = try container.decodeIfPresent(Bool.self, forKey: .wasNewEntry) ?? true
    learnedAt = try container.decodeIfPresent(Date.self, forKey: .learnedAt) ?? Date()
  }
}

struct DictionaryEntry: Codable, Identifiable, Equatable, Sendable {
  var id: UUID
  var word: String
  var aliases: [String]
  var source: DictionarySource
  var createdAt: Date
  var pinned: Bool
  /// 适用模式 ID 列表；为空表示「全部模式」生效。
  var modeIDs: [UUID]
  /// 听写输出中命中该词条的累计次数。
  var useCount: Int
  /// 最近一次在听写输出中命中的时间。
  var lastUsedAt: Date?

  var isGlobal: Bool { modeIDs.isEmpty }

  func applies(to modeID: UUID?) -> Bool {
    guard let modeID, !modeIDs.isEmpty else { return true }
    return modeIDs.contains(modeID)
  }

  enum CodingKeys: String, CodingKey {
    case id, word, aliases, source, createdAt, pinned, modeIDs, useCount, lastUsedAt
  }

  init(
    id: UUID = UUID(),
    word: String,
    aliases: [String] = [],
    source: DictionarySource = .manual,
    createdAt: Date = Date(),
    pinned: Bool = false,
    modeIDs: [UUID] = [],
    useCount: Int = 0,
    lastUsedAt: Date? = nil
  ) {
    self.id = id
    self.word = word
    self.aliases = aliases
    self.source = source
    self.createdAt = createdAt
    self.pinned = pinned
    self.modeIDs = modeIDs
    self.useCount = useCount
    self.lastUsedAt = lastUsedAt
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    word = try container.decode(String.self, forKey: .word)
    aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
    source = try container.decodeIfPresent(DictionarySource.self, forKey: .source) ?? .manual
    createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    modeIDs = try container.decodeIfPresent([UUID].self, forKey: .modeIDs) ?? []
    useCount = try container.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
    lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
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
  private static let autoLearnBlocklistKey = "dictionary.autoLearn.blocklist.v1"
  private static let autoLearnRecentKey = "dictionary.autoLearn.recent.v1"
  nonisolated static let maxRecentAutoLearned = 20
  nonisolated static let maxEntries = 5000
  nonisolated static let maxWordLength = 80
  nonisolated static let maxReplacementRules = 2000
  nonisolated static let maxReplacementLength = 200

  struct CompiledReplacement: Sendable {
    let alias: String
    let target: String
    let asciiOnly: Bool
  }

  var entries: [DictionaryEntry] = []
  var replacementRules: [ReplacementRule] = []
  var autoLearnBlocklist: [String] = []
  var recentAutoLearned: [AutoLearnedEvent] = []
  @ObservationIgnored private var compiledReplacementsCache: [UUID?: [CompiledReplacement]] = [:]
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

    if let blocked = defaults.stringArray(forKey: Self.autoLearnBlocklistKey) {
      self.autoLearnBlocklist = blocked
    }
    if let data = defaults.data(forKey: Self.autoLearnRecentKey),
      let decoded = try? JSONDecoder().decode([AutoLearnedEvent].self, from: data)
    {
      self.recentAutoLearned = decoded
    }

    pruneDeletedModeIDs()
    NotificationCenter.default.addObserver(
      forName: ModeStoreModel.didChangeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        DictionaryStore.shared.pruneDeletedModeIDs()
      }
    }
  }

  /// 清理词条中已不存在的模式 ID，防止删除模式后词条变成在所有模式下都永不生效的僵尸词条。
  func pruneDeletedModeIDs() {
    let validIDs = Set(ModeStoreModel.load().modes.map(\.id))
    guard !validIDs.isEmpty else { return }
    var changed = false
    for index in entries.indices where !entries[index].modeIDs.isEmpty {
      let filtered = entries[index].modeIDs.filter { validIDs.contains($0) }
      if filtered.count != entries[index].modeIDs.count {
        entries[index].modeIDs = filtered
        changed = true
      }
    }
    if changed {
      persist()
    }
  }

  @discardableResult
  func add(
    _ rawWord: String,
    aliases rawAliases: [String] = [],
    source: DictionarySource = .manual,
    modeIDs: [UUID] = []
  ) -> Bool {
    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty, word.count <= Self.maxWordLength else {
      return false
    }
    let cleanedAliases = Self.normalizeAliases(rawAliases, excluding: word)
    let normalizedModeIDs = Self.normalizeModeIDs(modeIDs)
    if let index = entries.firstIndex(where: {
      $0.word.caseInsensitiveCompare(word) == .orderedSame
    }) {
      var changed = false
      if !cleanedAliases.isEmpty {
        var existing = entries[index].aliases
        for alias in cleanedAliases {
          if !existing.contains(where: { $0.caseInsensitiveCompare(alias) == .orderedSame }) {
            existing.append(alias)
            changed = true
          }
        }
        if changed {
          entries[index].aliases = existing
        }
      }
      if !normalizedModeIDs.isEmpty {
        let mergedModes: [UUID]
        if entries[index].modeIDs.isEmpty {
          mergedModes = normalizedModeIDs
        } else {
          mergedModes = Self.normalizeModeIDs(entries[index].modeIDs + normalizedModeIDs)
        }
        if entries[index].modeIDs != mergedModes {
          entries[index].modeIDs = mergedModes
          changed = true
        }
      }
      if changed {
        persist()
      }
      return changed
    }
    guard entries.count < Self.maxEntries else { return false }
    if source == .manual {
      unblockAutoLearn(word)
    }
    entries.insert(
      DictionaryEntry(
        word: word, aliases: cleanedAliases, source: source, modeIDs: normalizedModeIDs),
      at: 0
    )
    persist()
    return true
  }

  /// 本地零延迟确定性替换：合并独立替换规则与当前模式适用的词典别名，最长匹配优先。
  func applyReplacements(to text: String, modeID: UUID? = nil) -> String {
    guard !text.isEmpty else { return text }
    let compiled: [CompiledReplacement]
    if let cached = compiledReplacementsCache[modeID] {
      compiled = cached
    } else {
      let scopedEntries =
        modeID == nil ? entries : entries.filter { $0.applies(to: modeID) }
      compiled = Self.compileReplacements(entries: scopedEntries, rules: replacementRules)
      compiledReplacementsCache[modeID] = compiled
    }
    return Self.applyCompiledReplacements(compiled, to: text)
  }

  nonisolated static func applyReplacements(
    to text: String, entries: [DictionaryEntry], rules: [ReplacementRule] = []
  ) -> String {
    guard !text.isEmpty else { return text }
    let compiled = compileReplacements(entries: entries, rules: rules)
    return applyCompiledReplacements(compiled, to: text)
  }

  nonisolated private static func compileReplacements(
    entries: [DictionaryEntry], rules: [ReplacementRule]
  ) -> [CompiledReplacement] {
    var compiled: [CompiledReplacement] = []
    var seenLower = Set<String>()

    for rule in rules where rule.enabled {
      let from = rule.from.trimmingCharacters(in: .whitespacesAndNewlines)
      let to = rule.to.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !from.isEmpty, !to.isEmpty, from != to else { continue }
      if seenLower.insert(from.lowercased()).inserted {
        compiled.append(
          CompiledReplacement(
            alias: from,
            target: to,
            asciiOnly: from.unicodeScalars.allSatisfy(\.isASCII)
          )
        )
      }
    }

    for entry in entries where !entry.aliases.isEmpty {
      for alias in entry.aliases where !alias.isEmpty && alias != entry.word {
        if seenLower.insert(alias.lowercased()).inserted {
          compiled.append(
            CompiledReplacement(
              alias: alias,
              target: entry.word,
              asciiOnly: alias.unicodeScalars.allSatisfy(\.isASCII)
            )
          )
        }
      }
    }
    // 最长匹配优先，避免短词抢先替换长词的一部分。
    compiled.sort { $0.alias.count > $1.alias.count }
    return compiled
  }

  /// 逐条应用已编译规则，但已替换出的目标片段会被锁定，避免被后续规则链式二次误伤。
  nonisolated private static func applyCompiledReplacements(
    _ compiled: [CompiledReplacement], to text: String
  ) -> String {
    guard !compiled.isEmpty else { return text }
    var segments: [(text: String, locked: Bool)] = [(text, false)]
    var anyReplaced = false

    for rule in compiled {
      var nextSegments: [(text: String, locked: Bool)] = []
      var ruleMatched = false
      for index in segments.indices {
        let segment = segments[index]
        if segment.locked || segment.text.isEmpty {
          nextSegments.append(segment)
          continue
        }
        let leftBoundary = index > 0 ? segments[index - 1].text.last : nil
        let rightBoundary = index + 1 < segments.count ? segments[index + 1].text.first : nil
        let split = replaceSegment(
          segment.text, with: rule, leftBoundary: leftBoundary, rightBoundary: rightBoundary)
        if split.matched {
          ruleMatched = true
          nextSegments.append(contentsOf: split.parts)
        } else {
          nextSegments.append(segment)
        }
      }
      if ruleMatched {
        anyReplaced = true
        segments = nextSegments
      }
    }

    guard anyReplaced else { return text }
    var output = ""
    output.reserveCapacity(text.count)
    for segment in segments {
      output.append(segment.text)
    }
    return output
  }

  nonisolated private static func replaceSegment(
    _ text: String,
    with rule: CompiledReplacement,
    leftBoundary: Character?,
    rightBoundary: Character?
  ) -> (matched: Bool, parts: [(text: String, locked: Bool)]) {
    var parts: [(text: String, locked: Bool)] = []
    var copyCursor = text.startIndex
    var searchCursor = text.startIndex
    var matched = false

    while searchCursor < text.endIndex,
      let range = text.range(
        of: rule.alias, options: [.caseInsensitive], range: searchCursor..<text.endIndex)
    {
      if rule.asciiOnly
        && !hasASCIIWordBoundaries(
          range, in: text, leftBoundary: leftBoundary, rightBoundary: rightBoundary)
      {
        searchCursor = range.upperBound
        continue
      }
      matched = true
      if copyCursor < range.lowerBound {
        parts.append((String(text[copyCursor..<range.lowerBound]), false))
      }
      parts.append((rule.target, true))
      copyCursor = range.upperBound
      searchCursor = range.upperBound
    }
    guard matched else { return (false, []) }
    if copyCursor < text.endIndex {
      parts.append((String(text[copyCursor..<text.endIndex]), false))
    }
    return (true, parts)
  }

  @discardableResult
  func updateEntry(
    id: UUID, word rawWord: String, aliases rawAliases: [String], modeIDs: [UUID]? = nil
  ) -> Bool {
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
    if let modeIDs {
      entries[index].modeIDs = Self.normalizeModeIDs(modeIDs)
    }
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

  nonisolated private static func hasASCIIWordBoundaries(
    _ range: Range<String.Index>,
    in text: String,
    leftBoundary: Character?,
    rightBoundary: Character?
  ) -> Bool {
    if range.lowerBound > text.startIndex {
      let prev = text[text.index(before: range.lowerBound)]
      if isASCIIWordChar(prev) { return false }
    } else if let leftBoundary, isASCIIWordChar(leftBoundary) {
      return false
    }
    if range.upperBound < text.endIndex {
      let next = text[range.upperBound]
      if isASCIIWordChar(next) { return false }
    } else if let rightBoundary, isASCIIWordChar(rightBoundary) {
      return false
    }
    return true
  }

  nonisolated private static func isASCIIWordChar(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    return scalar.isASCII
      && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-")
  }

  @discardableResult
  func importCSV(from url: URL) -> Int {
    guard let content = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
    var existingLower = Set(entries.map { $0.word.lowercased() })
    var newEntries: [DictionaryEntry] = []
    for rawLine in content.components(separatedBy: .newlines) {
      guard entries.count + newEntries.count < Self.maxEntries else { break }
      let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let firstColumn = trimmed.split(separator: ",", maxSplits: 1).first.map(String.init) ?? trimmed
      let cleaned = firstColumn.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
      guard !cleaned.isEmpty, cleaned.count <= Self.maxWordLength else { continue }
      if cleaned.caseInsensitiveCompare("word") == .orderedSame
        || cleaned == "词汇" || cleaned == "词条"
      {
        continue
      }
      if existingLower.insert(cleaned.lowercased()).inserted {
        newEntries.append(DictionaryEntry(word: cleaned, source: .manual))
      }
    }
    guard !newEntries.isEmpty else { return 0 }
    entries.insert(contentsOf: newEntries.reversed(), at: 0)
    persist()
    return newEntries.count
  }

  nonisolated private static func normalizeModeIDs(_ raw: [UUID]) -> [UUID] {
    var seen = Set<UUID>()
    var result: [UUID] = []
    for id in raw where seen.insert(id).inserted {
      result.append(id)
    }
    return result
  }

  /// 计算词条的近期活跃得分：30 天半衰期衰减，且给近 7 天新词冷启动保护分。
  nonisolated static func recentUsageScore(for entry: DictionaryEntry, now: Date = Date()) -> Double {
    var score = 0.0
    if entry.useCount > 0 {
      let refDate = entry.lastUsedAt ?? entry.createdAt
      let days = max(0, now.timeIntervalSince(refDate) / 86_400)
      let decay = pow(0.5, days / 30.0)
      score = Double(entry.useCount) * decay
    }
    let ageDays = max(0, now.timeIntervalSince(entry.createdAt) / 86_400)
    if ageDays <= 7.0 {
      score = max(score, 1.5)
    }
    return score
  }

  nonisolated static func prioritizedEntries(
    from entries: [DictionaryEntry],
    forMode modeID: UUID? = nil,
    matchingContext texts: [String] = [],
    now: Date = Date()
  ) -> [DictionaryEntry] {
    let scoped = modeID == nil ? entries : entries.filter { $0.applies(to: modeID) }
    let combinedContext = texts.isEmpty ? "" : texts.joined(separator: "\n")

    var pinnedGroup: [DictionaryEntry] = []
    var contextGroup: [DictionaryEntry] = []
    var regularGroup: [DictionaryEntry] = []

    for entry in scoped {
      if entry.pinned {
        pinnedGroup.append(entry)
      } else if !combinedContext.isEmpty,
        combinedContext.localizedCaseInsensitiveContains(entry.word)
      {
        contextGroup.append(entry)
      } else {
        regularGroup.append(entry)
      }
    }

    let sortByActivity: (DictionaryEntry, DictionaryEntry) -> Bool = { lhs, rhs in
      let lScore = recentUsageScore(for: lhs, now: now)
      let rScore = recentUsageScore(for: rhs, now: now)
      if abs(lScore - rScore) > 0.001 {
        return lScore > rScore
      }
      return lhs.createdAt > rhs.createdAt
    }

    pinnedGroup.sort(by: sortByActivity)
    contextGroup.sort(by: sortByActivity)
    regularGroup.sort(by: sortByActivity)
    return pinnedGroup + contextGroup + regularGroup
  }

  /// 按「模式过滤 → 置顶词 → 窗口上下文命中 → 近期频次与新词保护」排布热词优先级。
  func prioritizedWords(
    forMode modeID: UUID? = nil,
    matchingContext texts: [String] = [],
    now: Date = Date()
  ) -> [String] {
    Self.prioritizedEntries(
      from: entries, forMode: modeID, matchingContext: texts, now: now
    ).map(\.word)
  }

  /// 听写最终成文后本地统计命中的词典词条，自动更新使用频次与最近使用时间。
  func recordUsage(in text: String, modeID: UUID? = nil, now: Date = Date()) {
    guard !text.isEmpty, !entries.isEmpty else { return }
    var changed = false
    for index in entries.indices {
      let entry = entries[index]
      guard entry.applies(to: modeID), !entry.word.isEmpty else { continue }
      if Self.textContainsTerm(text, term: entry.word) {
        entries[index].useCount += 1
        entries[index].lastUsedAt = now
        changed = true
      }
    }
    if changed {
      persist(invalidateReplacementCache: false)
    }
  }

  nonisolated private static func textContainsTerm(_ text: String, term: String) -> Bool {
    let asciiOnly = term.unicodeScalars.allSatisfy(\.isASCII)
    var searchCursor = text.startIndex
    while searchCursor < text.endIndex,
      let range = text.range(
        of: term, options: [.caseInsensitive], range: searchCursor..<text.endIndex)
    {
      if !asciiOnly
        || hasASCIIWordBoundaries(range, in: text, leftBoundary: nil, rightBoundary: nil)
      {
        return true
      }
      searchCursor = range.upperBound
    }
    return false
  }

  func togglePinned(_ id: UUID) {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
    entries[index].pinned.toggle()
    persist()
  }

  func remove(_ id: UUID) {
    entries.removeAll { $0.id == id }
    persist()
  }

  func removeAndBlockAutoLearn(_ id: UUID) {
    guard let entry = entries.first(where: { $0.id == id }) else { return }
    entries.removeAll { $0.id == id }
    recentAutoLearned.removeAll { $0.word.caseInsensitiveCompare(entry.word) == .orderedSame }
    persist()
    persistRecentAutoLearned()
    blockAutoLearn(entry.word)
  }

  func isAutoLearnBlocked(_ rawWord: String) -> Bool {
    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty else { return false }
    return autoLearnBlocklist.contains { $0.caseInsensitiveCompare(word) == .orderedSame }
  }

  func blockAutoLearn(_ rawWord: String) {
    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty else { return }
    if !autoLearnBlocklist.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) {
      autoLearnBlocklist.insert(word, at: 0)
      persistAutoLearnBlocklist()
    }
  }

  func unblockAutoLearn(_ rawWord: String) {
    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !word.isEmpty else { return }
    let before = autoLearnBlocklist.count
    autoLearnBlocklist.removeAll { $0.caseInsensitiveCompare(word) == .orderedSame }
    if autoLearnBlocklist.count != before {
      persistAutoLearnBlocklist()
    }
  }

  func recordAutoLearnedEvent(word: String, addedAliases: [String], wasNewEntry: Bool) {
    let cleaned = word.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return }
    recentAutoLearned.insert(
      AutoLearnedEvent(word: cleaned, addedAliases: addedAliases, wasNewEntry: wasNewEntry),
      at: 0
    )
    if recentAutoLearned.count > Self.maxRecentAutoLearned {
      recentAutoLearned = Array(recentAutoLearned.prefix(Self.maxRecentAutoLearned))
    }
    persistRecentAutoLearned()
  }

  func undoAutoLearned(_ event: AutoLearnedEvent, alsoBlock: Bool = false) {
    if event.wasNewEntry {
      entries.removeAll { $0.word.caseInsensitiveCompare(event.word) == .orderedSame }
      persist()
    } else if !event.addedAliases.isEmpty,
      let index = entries.firstIndex(where: {
        $0.word.caseInsensitiveCompare(event.word) == .orderedSame
      })
    {
      let toRemove = Set(event.addedAliases.map { $0.lowercased() })
      entries[index].aliases.removeAll { toRemove.contains($0.lowercased()) }
      persist()
    }
    recentAutoLearned.removeAll { $0.id == event.id }
    persistRecentAutoLearned()
    if alsoBlock {
      blockAutoLearn(event.word)
    }
  }

  private func persistAutoLearnBlocklist() {
    UserDefaults.standard.set(autoLearnBlocklist, forKey: Self.autoLearnBlocklistKey)
  }

  private func persistRecentAutoLearned() {
    if let data = try? JSONEncoder().encode(recentAutoLearned) {
      UserDefaults.standard.set(data, forKey: Self.autoLearnRecentKey)
    }
  }

  func contains(_ word: String) -> Bool {
    let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    return entries.contains { $0.word.caseInsensitiveCompare(trimmed) == .orderedSame }
  }

  private func persist(invalidateReplacementCache: Bool = true) {
    if invalidateReplacementCache {
      compiledReplacementsCache.removeAll()
    }
    let defaults = UserDefaults.standard
    if let data = try? JSONEncoder().encode(entries) {
      defaults.set(data, forKey: Self.entriesKey)
    }
    // 同步写入旧的 words 数组（按近期频次与置顶排好序），确保语音转写热词接口无缝读取。
    defaults.set(prioritizedWords(), forKey: Self.legacyWordsKey)
  }

  private func persistReplacements() {
    compiledReplacementsCache.removeAll()
    let defaults = UserDefaults.standard
    if let data = try? JSONEncoder().encode(replacementRules) {
      defaults.set(data, forKey: Self.replacementRulesKey)
    }
  }
}
