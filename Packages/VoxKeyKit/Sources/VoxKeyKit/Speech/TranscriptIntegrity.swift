import Foundation

/// 需要人工确认时保留录音，禁止把可疑结果当成网络错误再次自动投递。
public enum SpeechReview: LocalizedError, Sendable, Equatable {
  case amount, incomplete, tail
  case conflictingFacts(draft: String)
  case boundary(draft: String, amountConflict: Bool)

  public var boundaryDraft: String? {
    if case .conflictingFacts(let draft) = self { return draft }
    guard case .boundary(let draft, _) = self else { return nil }
    return draft
  }

  public var errorDescription: String? {
    switch self {
    case .amount: "金额识别有歧义，请核对录音后重试"
    case .incomplete: "识别内容可能有遗漏，请核对录音后重试"
    case .conflictingFacts: "识别结果中的关键内容不一致，请核对录音或重试"
    case .tail: "末尾语音未能确认，请核对录音后重试"
    case .boundary(_, let amount):
      amount ? "分段金额有歧义，请核对草稿或重试" : "分段未能确认，请核对草稿或重试"
    }
  }
}

struct SpeechSpan: Equatable, Sendable {
  let start: Int
  let end: Int
  var text: String = ""
}

struct SpeechPhrase: Equatable, Sendable {
  let text: String
  let start: Int
  let end: Int
  let definite: Bool
  var words: [SpeechSpan] = []
}

/// 只用已确认分句做交叉检查，绝不直接把临时字幕当作终稿。
struct TranscriptIntegrity: Sendable {
  private var confirmed = ""
  private var timed: [Int: SpeechPhrase] = [:]
  private(set) var text = ""
  private(set) var phrases: [SpeechPhrase] = []

  mutating func ingest(_ frame: DoubaoParsedFrame) {
    if frame.isLast {
      text = frame.text
      phrases = frame.phrases
      // 部分终帧只给全文。只借用与终稿逐字相同、按时间不重叠的已定稿句子的时间轴。
      if phrases.isEmpty, !timed.isEmpty {
        let stable = timed.values.sorted { $0.start < $1.start }
        if stable.map(\.text).joined().utf8.elementsEqual(text.utf8),
          zip(stable, stable.dropFirst()).allSatisfy({ $0.end <= $1.start }) {
          phrases = stable
        }
      }
      return
    }
    if frame.partial.confirmed.count >= confirmed.count { confirmed = frame.partial.confirmed }
    for item in frame.phrases where item.definite && item.start >= 0 && item.end > item.start {
      timed[item.start] = item
    }
  }

  static func compact(_ value: String) -> String {
    String(value.lowercased().filter { $0.isLetter || $0.isNumber })
  }

  /// 稳定正文中整段消失，而非标点、大小写、局部同音修正。按顺序找锚点，避免重复短语误判。
  static func hasGap(_ source: String, in candidate: String) -> Bool {
    let a = Array(compact(MoneyGuard.normalized(source))), b = compact(MoneyGuard.normalized(candidate))
    if a.count >= 5 && b.count * 2 < a.count { return true }
    guard a.count >= 12 else { return false }
    if b.contains(String(a)) { return false }
    var missing = 0
    var cursor = b.startIndex
    var i = 0
    while i + 4 <= a.count {
      let key = String(a[i..<(i + 4)])
      if let found = b.range(of: key, range: cursor..<b.endIndex) {
        cursor = found.upperBound
        missing = 0
        i += 4
      } else {
        missing += 1
        if missing >= 9 { return true }
        i += 1
      }
    }
    return false
  }

  private var stable: String {
    var end = 0
    var value = ""
    for item in timed.values.sorted(by: { $0.start < $1.start }) where item.start >= end {
      value += item.text
      end = item.end
    }
    return value.count > confirmed.count ? value : confirmed
  }

  // 时间戳按毫秒。断句之间的真实静音不能算成漏字；只复核持续有声的长空洞。
  private func uncovered(_ pcm: Data) -> Bool {
    let ms = pcm.count / 32
    let spans = phrases.filter { $0.start >= 0 && $0.start < $0.end && $0.end <= ms + 1000 }
      .sorted { $0.start < $1.start }
    guard !spans.isEmpty, spans.count == phrases.count else { return false }
    func audibleGap(_ start: Int, _ end: Int) -> Bool {
      guard end - start >= 2000 else { return false }
      var audible = 0
      for i in stride(from: start + 200, through: end - 300, by: 100) {
        if SpeechAudio.rmsEnergy(pcm, range: (i * 32)..<((i + 100) * 32)) >= 0.006 {
          audible += 1
          if audible >= 12 { return true }
        }
      }
      return false
    }
    var cursor = 0
    for phrase in spans {
      if audibleGap(cursor, min(ms, phrase.start)) { return true }
      // 单句时间范围可能跨过缺失的整段语音，检查相邻词之间的空洞。
      var previousEnd = phrase.start
      for word in phrase.words where word.start >= phrase.start && word.end <= phrase.end {
        if audibleGap(previousEnd, min(ms, word.start)) { return true }
        previousEnd = max(previousEnd, word.end)
      }
      cursor = max(cursor, phrase.end)
    }
    return audibleGap(cursor, ms)
  }

  func hasTiming(for pcm: Data) -> Bool {
    !phrases.isEmpty && phrases.allSatisfy {
      $0.start >= 0 && $0.end > $0.start && $0.end <= pcm.count / 32 + 1000
    }
  }

  func checked(pcm: Data, requireTiming: Bool = false) throws -> String {
    if MoneyGuard.isBroken(text) { throw SpeechReview.amount }
    let joined = phrases.map(\.text).joined()
    let known = stable
    var result = text
    // 只有终帧内的分句可用于无损恢复，并且需要覆盖原来的全部文字。
    if Self.hasGap(joined, in: text) {
      let a = Self.compact(text), b = Self.compact(joined)
      guard !a.isEmpty, b.count > a.count, a.isSubsequence(of: b),
        !MoneyGuard.isBroken(text), MoneyGuard.preserves(original: text, output: joined)
      else { throw SpeechReview.incomplete }
      result = joined
    }
    if MoneyGuard.isBroken(result) || !MoneyGuard.preserves(original: known, output: result, allowExtra: true)
      || (!joined.isEmpty && !MoneyGuard.preserves(original: joined, output: result, allowExtra: true)) {
      throw SpeechReview.amount
    }
    // 长录音批量重转缺少有效时间证据时，不能仅凭非空就直接拼接。
    if requireTiming && !hasTiming(for: pcm) {
      throw SpeechReview.incomplete
    }
    guard !Self.hasGap(known, in: result), !uncovered(pcm) else { throw SpeechReview.incomplete }
    guard DictationGuard.agreesWithRecognition(known, result, prefix: true),
      DictationGuard.agreesWithRecognition(joined, result, prefix: true)
    else { throw SpeechReview.incomplete }
    return result
  }

  func checkedAfterRepair(_ repaired: String, pcm: Data) throws -> String {
    for source in [stable, phrases.map(\.text).joined()] where !MoneyGuard.isBroken(source) {
      guard MoneyGuard.preserves(original: source, output: repaired, allowExtra: true)
      else { throw SpeechReview.amount }
    }
    guard !MoneyGuard.isBroken(repaired), !uncovered(pcm),
      DictationGuard.agreesWithRecognition(stable, repaired, prefix: true),
      DictationGuard.agreesWithRecognition(phrases.map(\.text).joined(), repaired, prefix: true),
      !Self.hasGap(stable, in: repaired), !Self.hasGap(phrases.map(\.text).joined(), in: repaired)
    else { throw SpeechReview.incomplete }
    return repaired
  }

  func verified(_ candidate: String, pcm: Data) throws -> String {
    guard corroborates(candidate, pcm: pcm) else {
      guard !text.isEmpty else { throw SpeechReview.incomplete }
      throw SpeechReview.conflictingFacts(draft: "【以下分段未核实，请对照录音】\n" + text)
    }
    return candidate
  }

  func corroborates(_ candidate: String, pcm: Data) -> Bool {
    // 已发现有声空洞时，复核重复同一份残稿不构成补全。
    if uncovered(pcm) && Self.compact(candidate).count <= Self.compact(text).count { return false }
    return DictationGuard.agreesWithRecognition(text, candidate)
      && DictationGuard.agreesWithRecognition(stable, candidate, prefix: true)
      && DictationGuard.agreesWithRecognition(phrases.map(\.text).joined(), candidate, prefix: true)
      && !Self.hasGap(text, in: candidate) && !Self.hasGap(stable, in: candidate)
      && !Self.hasGap(phrases.map(\.text).joined(), in: candidate)
      && MoneyGuard.preserves(original: text, output: candidate, allowExtra: true)
      && MoneyGuard.preserves(original: stable, output: candidate, allowExtra: true)
      && MoneyGuard.preserves(original: phrases.map(\.text).joined(), output: candidate, allowExtra: true)
  }
}

extension String {
  func isSubsequence(of text: String) -> Bool {
    var it = text.makeIterator()
    for c in self {
      while true {
        guard let next = it.next() else { return false }
        if next == c { break }
      }
    }
    return true
  }
}

/// 在口述改口规则之前独立比较每一笔金额，保留顺序与重复次数。
public enum MoneyGuard {
  private static let broken = try! NSRegularExpression(
    pattern: #"[0-9０-９]{2,}\s*[。！？]\s*[0-9０-９]+(?:[.点]\d+)?(?:\s*[十百千万亿]\s*\d*)*\s*元"#)
  private static let amount = try! NSRegularExpression(
    pattern: #"[-−负]?(?:[0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?(?:\s*[十百千万亿](?:\s*[0-9]+(?:\.[0-9]+)?)?)*|[零〇一二两三四五六七八九十百千万亿点]+)\s*元"#)
  private static let group = try! NSRegularExpression(pattern: #"[0-9]+(?:\.[0-9]+)?[十百千万亿]?"#)
  private static let units: [Character: Decimal] = ["十":10, "百":100, "千":1000, "万":10000, "亿":100000000]
  private static func matches(_ regex: NSRegularExpression, _ text: String) -> [NSRange] {
    regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
  }

  public static func isBroken(_ text: String) -> Bool {
    text.contains("元") && !matches(broken, text).isEmpty
  }

  private static func canonical(_ raw: String) -> String {
    if let first = raw.first, "-−负".contains(first) {
      return "-" + canonical(String(raw.dropFirst()))
    }
    let s = String(raw.dropLast().filter { !$0.isWhitespace && $0 != "," })
    guard s.first?.isASCII == true else {
      guard let n = DictationGuard.parseChineseNumber(s), n.isFinite, n <= 1e14 else { return s }
      return NSDecimalNumber(value: n).stringValue
    }
    var sum: Decimal = 0, previous: Decimal = 1_000_000_000
    var consumed = 0
    for range in matches(group, s) {
      guard consumed == range.location else { return s }
      consumed += range.length
      var term = (s as NSString).substring(with: range)
      let scale = units[term.last!] ?? 1
      if scale > 1 { term.removeLast() }
      guard term.count <= 28, let number = Decimal(string: term, locale: Locale(identifier: "en_US_POSIX")),
        scale < previous else { return s }
      sum += number * scale
      previous = scale
    }
    guard consumed == s.utf16.count, !sum.isNaN else { return s }
    return NSDecimalNumber(decimal: sum).stringValue
  }

  static func values(_ text: String) -> [String] {
    guard text.contains("元") else { return [] }
    return matches(amount, text).map { canonical((text as NSString).substring(with: $0)) }
  }

  static func normalized(_ text: String) -> String {
    guard text.contains("元") else { return text }
    let result = NSMutableString(string: text)
    for range in matches(amount, text).reversed() {
      result.replaceCharacters(in: range, with: canonical(result.substring(with: range)) + "元")
    }
    return result as String
  }

  public static func preserves(original: String, output: String, allowExtra: Bool = false) -> Bool {
    let before = values(original)
    // 未带“元”的口语（如“预算一万五”）仍由 DictationGuard 的数字等值检查判断。
    if before.isEmpty { return true }
    let after = values(output)
    if !allowExtra { return before == after }
    var i = 0
    for n in after where i < before.count && before[i] == n { i += 1 }
    return i == before.count
  }

  /// 只替换被句号打断的金额本身。两次音频复核须逐笔一致且其他金额不得改变。
  static func repair(_ source: String, first: String, second: String) throws -> String {
    let fragments = matches(broken, source)
    guard fragments.count == 1, let bad = fragments.first, !isBroken(first), !isBroken(second)
    else { throw SpeechReview.amount }
    let original = source as NSString
    let left = original.substring(to: bad.location)
    let right = original.substring(from: NSMaxRange(bad))
    let prefix = values(left), suffix = values(right), numbers = values(first)
    guard numbers == values(second), numbers.count == prefix.count + 1 + suffix.count,
      numbers.starts(with: prefix), numbers.suffix(suffix.count).elementsEqual(suffix)
    else { throw SpeechReview.amount }
    let n = numbers[prefix.count]
    guard n.range(of: #"^[0-9]{1,15}(?:\.[0-9]{1,2})?$"#, options: .regularExpression) != nil
    else { throw SpeechReview.amount }
    // 两个核验结果也可能同样漏掉前缀。只有与断裂前的原始数字相容才采纳。
    let head = original.substring(with: bad).prefix(while: { $0.isNumber })
    let tail = values(original.substring(with: bad)).last
    guard !head.isEmpty, n.hasPrefix(head), let tail, n.hasSuffix(tail) else { throw SpeechReview.amount }
    return left + n + "元" + right
  }
}
