import Foundation

public struct VoiceCommandLocalMatch: Equatable, Sendable {
  public let command: VoiceCommand
  public let triggerWord: String
  public let content: String
  public let matchMode: VoiceCommandMatchMode

  public init(
    command: VoiceCommand,
    triggerWord: String,
    content: String,
    matchMode: VoiceCommandMatchMode
  ) {
    self.command = command
    self.triggerWord = triggerWord
    self.content = content
    self.matchMode = matchMode
  }
}

public enum VoiceCommandLocalMatchOutcome: Equatable, Sendable {
  case matched(VoiceCommandLocalMatch)
  case ambiguous([VoiceCommandLocalMatch])
  case noMatch
}

private extension VoiceCommandLocalMatchOutcome {
  var isNote: Bool {
    switch self {
    case .matched(let hit): hit.command.savesGetNote
    case .ambiguous(let hits): hits.contains { $0.command.savesGetNote }
    case .noMatch: false
    }
  }
}

public enum VoiceCommandMatcher {
  public enum BlockReason: Sendable {
    case negation, question

    public var message: String {
      switch self {
      case .negation: "检测到否定词，未执行指令"
      case .question: "检测到询问，未执行指令"
      }
    }
  }

  private static let trailingPunctuation: Set<Character> = [
    "。", "！", "!", "？", "?", "，", ",", "、", ".", "；", ";", "：", ":", "…", " ", "\t", "\n",
  ]

  private static let leadingSeparators: Set<Character> = [
    " ", "\t", "\n", "，", ",", "：", ":", "。", "、", "-", "—", "!", "！", "？", "?", "；", ";",
  ]

  private static let negationPrefixes: [String] = [
    "不要再", "不要", "不用", "不必", "别再", "别", "取消", "停止", "不", "先别", "暂不", "禁止", "无需", "请勿", "勿",
  ]

  private static let metaQuestionPrefixes: [String] = [
    "请问", "为什么", "什么是", "怎么", "如何", "能否", "能不能", "可不可以", "是否", "要不要", "是不是",
  ]

  private static let metaQuestionSuffixes: [String] = [
    "的方法有哪些", "方法有哪些", "有哪些方法", "的方法", "怎么用", "怎么办", "是什么", "教程",
  ]

  private static let conversationalLeadIns: [String] = [
    "那个什么", "请帮我", "请给我", "麻烦帮我", "帮我一下",
    "那个", "就是", "帮我", "给我", "麻烦",
    "请", "用", "去", "在", "呃", "嗯", "哎", "喂",
  ]

  private final class PinyinCacheBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [Character: String] = [:]

    func pinyin(for char: Character) -> String {
      lock.lock()
      if let cached = cache[char] {
        lock.unlock()
        return cached
      }
      lock.unlock()

      let mutable = NSMutableString(string: String(char))
      CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
      CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
      let normalized = (mutable as String)
        .lowercased()
        .filter { $0.isASCII && $0.isLetter }
      let result = normalized.isEmpty ? String(char).lowercased() : normalized

      lock.lock()
      cache[char] = result
      lock.unlock()
      return result
    }
  }

  private static let pinyinCache = PinyinCacheBox()

  private struct PhoneticToken {
    let rawRange: Range<String.Index>
    let strict: String
    let fuzzy: String
    let isCJK: Bool
    let isASCIIAlnum: Bool
  }

  /// 多层确定性本地规则匹配（0ms 级离线执行）：
  /// - Tier 1：原文精确整句 / 最长合法前缀匹配（忽略空白差异、大小写与全半角，保留英文单词边界）
  /// - Tier 2：口语前导词剥离后二次匹配（如「帮我用谷歌搜索…」「那个，清空废纸篓」，严格避开否定句与询问句）
  /// - Tier 3：原生汉语拼音同音字 + 南北方模糊音匹配（如「天演查搜索…」「清空废纸楼」，带字符索引精确切片）
  /// - Tier 4：低风险长整句指令（≥4 字）允许 1 音节编辑距离
  public static func matchLocal(
    transcript: String,
    commands: [VoiceCommand],
    onBlocked: (BlockReason) -> Void = { _ in }
  ) -> VoiceCommandLocalMatchOutcome {
    matchExplained(transcript: transcript, commands: commands, onRule: { _ in }, onBlocked: onBlocked)
  }

  public static func matchExplained(
    transcript: String, commands: [VoiceCommand], onRule: (String) -> Void,
    onBlocked: (BlockReason) -> Void
  ) -> VoiceCommandLocalMatchOutcome {
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .noMatch }

    let executable = commands.filter(\.isExecutable)
    guard !executable.isEmpty else { return .noMatch }

    let direct = matchTextLayer(trimmed: trimmed, executable: executable)
    let leadInStripped = stripConversationalLeadIns(trimmed)
    let clean = stripTrailingPunctuation(trimmed)
    let question = trimmed.last == "？" || trimmed.last == "?"
      || ["吗", "么", "好吗", "可以吗", "好不好", "行不行"].contains(where: clean.hasSuffix)
    let compact = stripAllWhitespace(leadInStripped)
    let guarded = isNegationOrMetaQuestion(compact)
    // 明确的笔记句尾比正文中的「谷歌」「提醒我」更有指向性；笔记自身可以是问题或否定句。
    let suffix = matchSuffix(trimmed: trimmed, executable: executable)
    switch suffix {
    case .negated:
      onBlocked(.negation)
      return .noMatch
    case .literal(let hit, let explicit), .phonetic(let hit, let explicit):
      if !question, hit.isNote, !direct.isNote, (explicit || !guarded) {
        if case .phonetic = suffix { onRule("句尾读音匹配") } else { onRule("句尾触发词") }
        return hit
      }
    case .none: break
    }
    if guarded || question {
      // 已明确指定要记录的正文或搜索词可以包含问号。
      if case .matched(let hit) = direct, !guarded, hit.content.count > 1,
        !["好吗", "可以吗", "好不好", "行不行", "对吗", "了吗"].contains(hit.content),
        (hit.command.savesGetNote || (hit.command.actionType == .openURL && !hit.command.requiresLiteralTrigger))
      { onRule("直接匹配"); return direct }
      onBlocked(negationPrefixes.contains(where: compact.hasPrefix) ? .negation : .question)
      return .noMatch
    }
    if direct != .noMatch { onRule("直接匹配"); return direct }
    if case .literal(let hit, _) = suffix { onRule("句尾触发词"); return hit }

    // Tier 2：口语前导词剥离后再做原文精确/前缀匹配
    if leadInStripped != trimmed && !leadInStripped.isEmpty
      && !isNegationOrMetaQuestion(leadInStripped)
    {
      let afterLeadIn = matchTextLayer(trimmed: leadInStripped, executable: executable)
      if afterLeadIn != .noMatch {
        onRule("去除口语前导词后匹配")
        return afterLeadIn
      }
    }

    // Tier 2b：前置时间短语 + 前缀触发词（例如「下午 4:30 提醒我订朝阳镇烧烤」「明天上午十点安排行程产品评审」）
    // 识别开头的日期/时间短语后匹配后面的触发词，并将前置时间拼回 content 以便提醒事项/日历脚本解析时间。
    // 同时兼容早期通过脚本创建的提醒和日程。
    let schedules = executable.filter { command in
      (command.actionType == .builtIn && !command.savesGetNote) ||
        command.cleanedTriggers.contains { ["提醒我", "添加提醒", "添加日程", "安排行程", "安排日程"].contains($0) }
    }
    if !schedules.isEmpty, let (timePrefix, afterTime) = splitLeadingDateTimePrefix(leadInStripped, commands: schedules),
      let merged = prependTimePrefix(timePrefix, to: matchTextLayer(trimmed: afterTime, executable: schedules))
    { onRule("识别前置时间后匹配"); return merged }

    let tolerant = executable.filter { !$0.requiresLiteralTrigger }
    // Tier 3：原生拼音同音字匹配（先严格拼音，再模糊音；依次尝试原文与剥离前导词后文本）
    let candidatesForPhonetic: [String] =
      (leadInStripped != trimmed && !leadInStripped.isEmpty
        && !isNegationOrMetaQuestion(leadInStripped))
      ? [trimmed, leadInStripped]
      : [trimmed]

    for candidateText in candidatesForPhonetic {
      let strictPinyin = matchPhoneticLayer(
        trimmed: candidateText, executable: tolerant, useFuzzy: false)
      if strictPinyin != .noMatch {
        onRule("同音匹配")
        return strictPinyin
      }
    }

    if case .phonetic(let hit, _) = suffix { onRule("句尾读音匹配"); return hit }

    for candidateText in candidatesForPhonetic {
      let fuzzyPinyin = matchPhoneticLayer(
        trimmed: candidateText, executable: tolerant, useFuzzy: true)
      if fuzzyPinyin != .noMatch {
        onRule("近似读音匹配")
        return fuzzyPinyin
      }
    }

    // Tier 4：长整句指令（≥4 字）1 音节编辑距离容错
    for candidateText in candidatesForPhonetic {
      let editHit = matchExactEditDistanceLayer(trimmed: candidateText, executable: tolerant)
      if editHit != .noMatch {
        onRule("整句读音容错")
        return editHit
      }
    }

    return .noMatch
  }

  private static func matchTextLayer(
    trimmed: String,
    executable: [VoiceCommand]
  ) -> VoiceCommandLocalMatchOutcome {
    let trimmedWithoutTrailingPunct = stripTrailingPunctuation(trimmed)

    // 阶段 1：整句匹配优先（无论命令配置为 exact 还是 prefix，完整说出触发词本身时优先命中 exact，
    // 若仅有 prefix 触发词且无余下内容，则留在阶段 2 处理）
    var exactHits: [VoiceCommandLocalMatch] = []
    for command in executable where command.matchMode == .exact {
      var bestTrigger: String?
      for trigger in command.cleanedTriggers {
        let normTrigger = stripTrailingPunctuation(trigger)
        guard !normTrigger.isEmpty else { continue }
        if equalsIgnoringWhitespace(trimmedWithoutTrailingPunct, normTrigger) {
          if bestTrigger == nil
            || nonWhitespaceCount(trigger) > nonWhitespaceCount(bestTrigger!)
          {
            bestTrigger = trigger
          }
        }
      }
      if let bestTrigger {
        exactHits.append(
          VoiceCommandLocalMatch(
            command: command,
            triggerWord: bestTrigger,
            content: "",
            matchMode: .exact
          )
        )
      }
    }

    if !exactHits.isEmpty {
      let maxLen = exactHits.map { nonWhitespaceCount($0.triggerWord) }.max() ?? 0
      let top = exactHits.filter { nonWhitespaceCount($0.triggerWord) == maxLen }
      return top.count == 1 ? .matched(top[0]) : .ambiguous(top)
    }

    // 阶段 2：前缀匹配（最长合法前缀优先，兼容中英文之间自动插入的空格如「B 站搜索」匹配「B站搜索」）
    var prefixHits: [VoiceCommandLocalMatch] = []
    for command in executable where command.matchMode == .prefix {
      var bestMatch: (trigger: String, content: String)?
      for trigger in command.cleanedTriggers {
        guard let endIndex = matchPrefixIgnoringWhitespace(trigger: trigger, in: trimmed) else {
          continue
        }
        guard hasValidWordBoundary(trigger: trigger, in: trimmed, after: endIndex) else {
          continue
        }
        let remainder = String(trimmed[endIndex...])
        let content = stripTrailingPunctuation(stripLeadingSeparators(remainder))
        if bestMatch == nil
          || nonWhitespaceCount(trigger) > nonWhitespaceCount(bestMatch!.trigger)
        {
          bestMatch = (trigger, content)
        }
      }
      if let bestMatch {
        prefixHits.append(
          VoiceCommandLocalMatch(
            command: command,
            triggerWord: bestMatch.trigger,
            content: bestMatch.content,
            matchMode: .prefix
          )
        )
      }
    }

    if !prefixHits.isEmpty {
      let maxLen = prefixHits.map { nonWhitespaceCount($0.triggerWord) }.max() ?? 0
      let top = prefixHits.filter { nonWhitespaceCount($0.triggerWord) == maxLen }
      return top.count == 1 ? .matched(top[0]) : .ambiguous(top)
    }

    return .noMatch
  }

  private static func isNegationOrMetaQuestion(_ text: String) -> Bool {
    let clean = stripTrailingPunctuation(text)
    for prefix in negationPrefixes where clean.hasPrefix(prefix) {
      return true
    }
    for prefix in metaQuestionPrefixes where clean.hasPrefix(prefix) {
      return true
    }
    for suffix in metaQuestionSuffixes where clean.hasSuffix(suffix) {
      return true
    }
    return false
  }

  private static func stripConversationalLeadIns(_ text: String) -> String {
    var current = text
    // 最多连续剥离 2 层口语前导词（例如「那个，帮我用谷歌搜索…」→「谷歌搜索…」）
    for _ in 0..<2 {
      var stripped = false
      for leadIn in conversationalLeadIns {
        if current.hasPrefix(leadIn) {
          let rest = String(current.dropFirst(leadIn.count))
          let cleanedRest = stripLeadingSeparators(rest)
          if !cleanedRest.isEmpty {
            current = cleanedRest
            stripped = true
            break
          }
        }
      }
      if !stripped { break }
    }
    return current
  }

  /// 识别句首自然语言日期/时间短语（如「下午 4:30」「明天上午十点半」「10分钟后」「12月28日下午3点」），
  /// 将其与后续正文拆分，支持「下午 4:30 提醒我订烧烤」这类时间在触发词之前的口语语序。
  private static func splitLeadingDateTimePrefix(_ text: String, commands: [VoiceCommand]) -> (String, String)? {
    let head = String(text.prefix(100))
    let starts = commands.flatMap(\.cleanedTriggers).compactMap { head.range(of: $0)?.lowerBound }
    guard let start = starts.min(), start > head.startIndex else { return nil }
    let prefix = stripTrailingPunctuation(String(head[..<start]))
    guard !prefix.isEmpty, prefix.range(of: #"[年月日号周星期天点时分早晚午后:：]"#, options: .regularExpression) != nil,
      prefix.range(of: #"(?:不要|不想|不能|不用|别|取消|停止|怎么|如何)"#, options: .regularExpression) == nil
    else { return nil }
    let time = ChineseDateTimeParser.parseCalendarEvent(prefix)
    guard time.title.isEmpty || time.issue == ChineseDateTimeParser.ambiguousTime else { return nil }
    return (prefix, String(text.dropFirst(head.distance(from: head.startIndex, to: start))))
  }

  private static func prependTimePrefix(
    _ timePrefix: String,
    to outcome: VoiceCommandLocalMatchOutcome
  ) -> VoiceCommandLocalMatchOutcome? {
    func merge(_ m: VoiceCommandLocalMatch) -> VoiceCommandLocalMatch {
      let combined = m.content.isEmpty ? timePrefix : "\(timePrefix) \(m.content)"
      return VoiceCommandLocalMatch(
        command: m.command,
        triggerWord: m.triggerWord,
        content: combined,
        matchMode: m.matchMode
      )
    }
    switch outcome {
    case .matched(let m) where m.matchMode == .prefix:
      return .matched(merge(m))
    case .ambiguous(let list):
      let prefixOnly = list.filter { $0.matchMode == .prefix }
      guard !prefixOnly.isEmpty else { return nil }
      return prefixOnly.count == 1
        ? .matched(merge(prefixOnly[0])) : .ambiguous(prefixOnly.map(merge))
    default:
      return nil
    }
  }

  private static let trailingConnectorPhrases: [String] = [
    "请帮我把这段话", "麻烦帮我把这段话", "帮我把这段话", "帮我把这个", "请把这段话",
    "请帮我把这段", "请帮我把这句", "请帮我把它", "请帮我把", "请帮我",
    "麻烦帮我把", "麻烦帮我", "帮我把这段", "帮我把这句", "帮我把它", "帮我把", "帮我一下", "帮我",
    "请给我", "给我把", "给我", "麻烦把", "麻烦",
    "请把这段", "请把这句", "请把它", "请把", "请",
    "把这段话", "把这段", "把这句", "把这些", "把这个", "把它",
  ]

  private static let trailingNegationPhrases: [String] = [
    "不要再", "不要", "不用", "不必", "别再", "别", "不能", "不想", "取消", "停止", "不", "勿", "无需", "禁止", "不要再帮我",
  ]

  private static let trailingModalSuffixes: [String] = [
    "里面去", "里面吧", "当中去", "当中吧", "就好了", "就行了", "好不好", "可以吗",
    "里面", "当中", "一下", "即可", "好吗", "里去", "中去",
    "里", "中", "去", "吧", "啊", "呢", "呀", "哈",
  ]

  /// 剥离句尾常见方位词与语气助词（如「……记录到得到大脑里面吧」→「……记录到得到大脑」）。
  private static func stripTrailingModalSuffixes(_ text: String) -> String {
    var current = stripTrailingPunctuation(text)
    for _ in 0..<2 {
      var stripped = false
      for suffix in trailingModalSuffixes where current.hasSuffix(suffix) {
        let rest = stripTrailingPunctuation(String(current.dropLast(suffix.count)))
        if !rest.isEmpty {
          current = rest
          stripped = true
          break
        }
      }
      if !stripped { break }
    }
    return current
  }

  private enum SuffixResult {
    case none, negated
    case literal(VoiceCommandLocalMatchOutcome, Bool)
    case phonetic(VoiceCommandLocalMatchOutcome, Bool)
  }

  // 先跨指令、跨原文和同音词找出最长句尾，再检查否定词。
  // 否则「不要保存到…」被拦截后，短词「存到…」会把「不要保」当成正文。
  private static func matchSuffix(trimmed: String, executable: [VoiceCommand]) -> SuffixResult {
    let raw = stripTrailingPunctuation(trimmed)
    let stripped = stripTrailingModalSuffixes(raw)
    for clean in raw == stripped ? [raw] : [raw, stripped] {
      let tokens = clean == stripped ? tokenizePhonetic(clean) : []
      var earliest = clean.endIndex
      var literal = false
      var matches: [(VoiceCommand, String)] = []
      for command in executable where command.matchMode == .prefix {
        for trigger in command.cleanedTriggers where nonWhitespaceCount(trigger) >= 2 {
          let start: String.Index
          let exact: Bool
          if let index = matchSuffixIgnoringWhitespace(trigger: trigger, in: clean),
            hasValidLeftWordBoundary(trigger: trigger, in: clean, before: index)
          {
            start = index
            exact = true
          } else {
            guard !command.requiresLiteralTrigger, tokens.count >= 4 else { continue }
            let key = tokenizePhonetic(trigger)
            guard key.count >= 3, key.count < tokens.count, key.contains(where: \.isCJK) else { continue }
            let tail = tokens.suffix(key.count)
            guard zip(tail, key).allSatisfy({ $0.strict == $1.strict }),
              let first = tail.first else { continue }
            start = first.rawRange.lowerBound
            exact = false
          }
          guard start <= earliest else { continue }
          if start < earliest || (exact && !literal) {
            matches.removeAll(keepingCapacity: true)
            earliest = start
            literal = exact
          }
          if exact == literal && !matches.contains(where: { $0.0.id == command.id }) {
            matches.append((command, trigger))
          }
        }
      }
      guard !matches.isEmpty, earliest > clean.startIndex else { continue }
      let raw = String(clean[..<earliest]).trimmingCharacters(in: .whitespacesAndNewlines)
      let before = stripTrailingPunctuation(raw)
      let boundary = before != raw
      // 只剥离紧邻指令的一组连接词，绝不跨过标点继续删除正文。
      let connector = boundary ? nil : trailingConnectorPhrases.first(where: before.hasSuffix)
      let body = String(before.dropLast(connector?.count ?? 0))
      let content = stripTrailingPunctuation(body)
      let compact = stripAllWhitespace(content)
      let beforeVerb = compact.hasSuffix("用") ? String(compact.dropLast()) : compact
      if trailingNegationPhrases.contains(where: { compact.hasSuffix($0) || beforeVerb.hasSuffix($0) }) {
        return .negated
      }
      let explicit = boundary || connector != nil
      let hits = matches.compactMap { command, trigger -> VoiceCommandLocalMatch? in
        guard !command.requiresLiteralTrigger || explicit else { return nil }
        // 句尾仅提到搜索引擎名（例如「我习惯使用谷歌」）不足以表达搜索意图。
        if command.actionType == .openURL && !explicit && !trigger.contains("搜") { return nil }
        return VoiceCommandLocalMatch(command: command, triggerWord: trigger, content: content, matchMode: .prefix)
      }
      guard !hits.isEmpty else { continue }
      let outcome: VoiceCommandLocalMatchOutcome = hits.count == 1 ? .matched(hits[0]) : .ambiguous(hits)
      return literal ? .literal(outcome, explicit) : .phonetic(outcome, explicit)
    }
    return .none
  }

  public static func hasNoteBody(_ text: String) -> Bool {
    var rest = String(text.filter { !$0.isWhitespace && !$0.isPunctuation })
    let fillers = trailingConnectorPhrases + ["帮忙", "一下", "那个", "这个", "嗯", "呃", "啊", "吧", "呀", "吗", "呢"]
    while let prefix = fillers.first(where: rest.hasPrefix) {
      rest.removeFirst(prefix.count)
    }
    return !rest.isEmpty
  }

  private static func matchSuffixIgnoringWhitespace(
    trigger: String,
    in text: String
  ) -> String.Index? {
    let triggerChars = Array(trigger.filter { !$0.isWhitespace })
    guard !triggerChars.isEmpty else { return nil }

    var textIdx = text.endIndex
    for triggerChar in triggerChars.reversed() {
      while textIdx > text.startIndex {
        let prev = text.index(before: textIdx)
        if text[prev].isWhitespace {
          textIdx = prev
        } else {
          break
        }
      }
      guard textIdx > text.startIndex else { return nil }
      let prev = text.index(before: textIdx)
      guard String(text[prev]).compare(
        String(triggerChar), options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
      else {
        return nil
      }
      textIdx = prev
    }
    return textIdx
  }

  private static func hasValidLeftWordBoundary(
    trigger: String,
    in text: String,
    before lowerBound: String.Index
  ) -> Bool {
    guard lowerBound > text.startIndex else { return true }
    guard let firstChar = trigger.first(where: { !$0.isWhitespace }),
      let firstScalar = firstChar.unicodeScalars.first,
      firstChar.unicodeScalars.count == 1,
      firstScalar.isASCII && CharacterSet.alphanumerics.contains(firstScalar)
    else {
      return true
    }
    let prevChar = text[text.index(before: lowerBound)]
    if let prevScalar = prevChar.unicodeScalars.first,
      prevChar.unicodeScalars.count == 1,
      prevScalar.isASCII
        && (CharacterSet.alphanumerics.contains(prevScalar) || prevScalar == "_"
          || prevScalar == "-")
    {
      return false
    }
    return true
  }

  private static func tokenizePhonetic(_ text: String) -> [PhoneticToken] {
    var tokens: [PhoneticToken] = []
    var idx = text.startIndex
    while idx < text.endIndex {
      let ch = text[idx]
      let nextIdx = text.index(after: idx)
      if ch.isWhitespace || trailingPunctuation.contains(ch) || leadingSeparators.contains(ch) {
        idx = nextIdx
        continue
      }
      if isCJKCharacter(ch) {
        let strict = pinyinCache.pinyin(for: ch)
        tokens.append(
          PhoneticToken(
            rawRange: idx..<nextIdx,
            strict: strict,
            fuzzy: fuzzyNormalizePinyin(strict),
            isCJK: true,
            isASCIIAlnum: false
          )
        )
      } else if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1,
        scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)
      {
        let lower = String(ch).lowercased()
        tokens.append(
          PhoneticToken(
            rawRange: idx..<nextIdx,
            strict: lower,
            fuzzy: lower,
            isCJK: false,
            isASCIIAlnum: true
          )
        )
      }
      idx = nextIdx
    }
    return tokens
  }

  private static func isCJKCharacter(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    let v = scalar.value
    return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
      || (0xF900...0xFAFF).contains(v)
  }

  private static func fuzzyNormalizePinyin(_ syllable: String) -> String {
    var s = syllable
    // 南北方常见平翘舌 / 边鼻音 / 前后鼻音模糊音归一化
    if s.hasPrefix("zh") {
      s = "z" + s.dropFirst(2)
    } else if s.hasPrefix("ch") {
      s = "c" + s.dropFirst(2)
    } else if s.hasPrefix("sh") {
      s = "s" + s.dropFirst(2)
    } else if s.hasPrefix("l") && s.count > 1 {
      s = "n" + s.dropFirst()
    }
    if s.hasSuffix("ing") {
      s = String(s.dropLast())
    } else if s.hasSuffix("eng") {
      s = String(s.dropLast())
    } else if s.hasSuffix("ang") {
      s = String(s.dropLast())
    }
    return s
  }

  private static func matchPhoneticLayer(
    trimmed: String,
    executable: [VoiceCommand],
    useFuzzy: Bool
  ) -> VoiceCommandLocalMatchOutcome {
    let textTokens = tokenizePhonetic(trimmed)
    guard textTokens.count >= 2 else { return .noMatch }
    let minTriggerTokens = useFuzzy ? 3 : 2
    let keyPath: KeyPath<PhoneticToken, String> = useFuzzy ? \.fuzzy : \.strict

    // 1. 拼音整句匹配
    var exactHits: [VoiceCommandLocalMatch] = []
    for command in executable where command.matchMode == .exact {
      var bestTrigger: String?
      var bestTokenCount = 0
      for trigger in command.cleanedTriggers {
        let triggerTokens = tokenizePhonetic(trigger)
        guard triggerTokens.count >= minTriggerTokens,
          triggerTokens.contains(where: \.isCJK),
          triggerTokens.count == textTokens.count
        else { continue }
        let matched = zip(textTokens, triggerTokens).allSatisfy {
          $0[keyPath: keyPath] == $1[keyPath: keyPath]
        }
        if matched && triggerTokens.count > bestTokenCount {
          bestTokenCount = triggerTokens.count
          bestTrigger = trigger
        }
      }
      if let bestTrigger {
        exactHits.append(
          VoiceCommandLocalMatch(
            command: command,
            triggerWord: bestTrigger,
            content: "",
            matchMode: .exact
          )
        )
      }
    }

    if !exactHits.isEmpty {
      let maxLen = exactHits.map { nonWhitespaceCount($0.triggerWord) }.max() ?? 0
      let top = exactHits.filter { nonWhitespaceCount($0.triggerWord) == maxLen }
      return top.count == 1 ? .matched(top[0]) : .ambiguous(top)
    }

    // 2. 拼音前缀匹配（基于 PhoneticToken.rawRange 精准切片正文）
    var prefixHits: [VoiceCommandLocalMatch] = []
    for command in executable where command.matchMode == .prefix {
      var bestMatch: (trigger: String, content: String, tokenCount: Int)?
      for trigger in command.cleanedTriggers {
        let triggerTokens = tokenizePhonetic(trigger)
        guard triggerTokens.count >= minTriggerTokens,
          triggerTokens.contains(where: \.isCJK),
          triggerTokens.count <= textTokens.count
        else { continue }
        let matched = zip(textTokens.prefix(triggerTokens.count), triggerTokens).allSatisfy {
          $0[keyPath: keyPath] == $1[keyPath: keyPath]
        }
        guard matched else { continue }
        let endIndex = textTokens[triggerTokens.count - 1].rawRange.upperBound
        guard hasValidWordBoundary(trigger: trigger, in: trimmed, after: endIndex) else {
          continue
        }
        let remainder = String(trimmed[endIndex...])
        let content = stripTrailingPunctuation(stripLeadingSeparators(remainder))
        if bestMatch == nil || triggerTokens.count > bestMatch!.tokenCount {
          bestMatch = (trigger, content, triggerTokens.count)
        }
      }
      if let bestMatch {
        prefixHits.append(
          VoiceCommandLocalMatch(
            command: command,
            triggerWord: bestMatch.trigger,
            content: bestMatch.content,
            matchMode: .prefix
          )
        )
      }
    }

    if !prefixHits.isEmpty {
      let maxLen = prefixHits.map { nonWhitespaceCount($0.triggerWord) }.max() ?? 0
      let top = prefixHits.filter { nonWhitespaceCount($0.triggerWord) == maxLen }
      return top.count == 1 ? .matched(top[0]) : .ambiguous(top)
    }

    return .noMatch
  }

  private static func matchExactEditDistanceLayer(
    trimmed: String,
    executable: [VoiceCommand]
  ) -> VoiceCommandLocalMatchOutcome {
    let textTokens = tokenizePhonetic(trimmed)
    guard textTokens.count >= 3 else { return .noMatch }
    let textSeq = textTokens.map(\.strict)

    var hits: [VoiceCommandLocalMatch] = []
    for command in executable where command.matchMode == .exact {
      var bestTrigger: String?
      for trigger in command.cleanedTriggers {
        let triggerTokens = tokenizePhonetic(trigger)
        guard triggerTokens.count >= 4, triggerTokens.contains(where: \.isCJK) else { continue }
        let trigSeq = triggerTokens.map(\.strict)
        guard abs(textSeq.count - trigSeq.count) <= 1 else { continue }
        if levenshteinDistance(textSeq, trigSeq) == 1 {
          if bestTrigger == nil
            || nonWhitespaceCount(trigger) > nonWhitespaceCount(bestTrigger!)
          {
            bestTrigger = trigger
          }
        }
      }
      if let bestTrigger {
        hits.append(
          VoiceCommandLocalMatch(
            command: command,
            triggerWord: bestTrigger,
            content: "",
            matchMode: .exact
          )
        )
      }
    }

    if hits.isEmpty { return .noMatch }
    return hits.count == 1 ? .matched(hits[0]) : .ambiguous(hits)
  }

  private static func levenshteinDistance(_ lhs: [String], _ rhs: [String]) -> Int {
    if lhs == rhs { return 0 }
    if lhs.isEmpty { return rhs.count }
    if rhs.isEmpty { return lhs.count }
    var prev = Array(0...rhs.count)
    var curr = Array(repeating: 0, count: rhs.count + 1)
    for (i, a) in lhs.enumerated() {
      curr[0] = i + 1
      for (j, b) in rhs.enumerated() {
        let cost = (a == b) ? 0 : 1
        curr[j + 1] = min(prev[j + 1] + 1, curr[j] + 1, prev[j] + cost)
      }
      swap(&prev, &curr)
    }
    return prev[rhs.count]
  }

  private static func nonWhitespaceCount(_ text: String) -> Int {
    text.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
  }

  private static func stripAllWhitespace(_ text: String) -> String {
    String(text.filter { !$0.isWhitespace })
  }

  static func equalsIgnoringWhitespace(_ lhs: String, _ rhs: String) -> Bool {
    let a = stripAllWhitespace(lhs)
    let b = stripAllWhitespace(rhs)
    guard !a.isEmpty, !b.isEmpty else { return false }
    return a.compare(b, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
  }

  /// 在 `text` 开头匹配 `trigger`，忽略触发词与转写文本之间多余或缺失的空白字符
  /// （例如豆包 ASR 输出的「B 站搜索麦先生说」可命中触发词「B站搜索」，「打开Safari」可命中「打开 Safari」）。
  /// 匹配成功后返回在 `text` 中的结束索引，供后续单词边界校验与内容切片使用。
  private static func matchPrefixIgnoringWhitespace(
    trigger: String,
    in text: String
  ) -> String.Index? {
    let triggerChars = trigger.filter { !$0.isWhitespace }
    guard !triggerChars.isEmpty else { return nil }

    var textIdx = text.startIndex
    for triggerChar in triggerChars {
      while textIdx < text.endIndex, text[textIdx].isWhitespace {
        textIdx = text.index(after: textIdx)
      }
      guard textIdx < text.endIndex else { return nil }
      let textChar = text[textIdx]
      guard String(textChar).compare(
        String(triggerChar), options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
      else {
        return nil
      }
      textIdx = text.index(after: textIdx)
    }
    return textIdx
  }

  public static func stripTrailingPunctuation(_ text: String) -> String {
    var end = text.endIndex
    while end > text.startIndex {
      let prev = text.index(before: end)
      if trailingPunctuation.contains(text[prev]) {
        end = prev
      } else {
        break
      }
    }
    return String(text[..<end])
  }

  public static func stripLeadingSeparators(_ text: String) -> String {
    var idx = text.startIndex
    while idx < text.endIndex, leadingSeparators.contains(text[idx]) {
      idx = text.index(after: idx)
    }
    return String(text[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func hasValidWordBoundary(
    trigger: String,
    in text: String,
    after upperBound: String.Index
  ) -> Bool {
    guard upperBound < text.endIndex else { return true }
    guard let lastChar = trigger.last,
      let lastScalar = lastChar.unicodeScalars.first,
      lastChar.unicodeScalars.count == 1,
      lastScalar.isASCII && CharacterSet.alphanumerics.contains(lastScalar)
    else {
      return true
    }
    let nextChar = text[upperBound]
    if let nextScalar = nextChar.unicodeScalars.first,
      nextChar.unicodeScalars.count == 1,
      nextScalar.isASCII
        && (CharacterSet.alphanumerics.contains(nextScalar) || nextScalar == "_"
          || nextScalar == "-")
    {
      return false
    }
    return true
  }
}
