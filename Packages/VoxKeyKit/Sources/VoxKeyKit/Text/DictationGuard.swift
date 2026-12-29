import Foundation

/// 听写润色护栏触发回退的原因分类。
public enum DictationGuardViolation: String, Equatable, Sendable {
  case assistantReply
  case excessiveExpansion
  case incompleteTranscript
  case alteredURLOrEmail
  case fabricatedURLOrEmail
  case alteredNumber
  case fabricatedNumber
  case negationDropped
  case negationFabricated
  case alteredProtectedTerm
}

/// 听写润色护栏评估结果：若触发保护，则自动回退转写原文并附带脱敏原因。
public struct DictationGuardResult: Equatable, Sendable {
  public let text: String
  public let violation: DictationGuardViolation?

  public private(set) var restoredQuantity = false

  fileprivate init(restoring text: String) {
    self.init(text: text)
    restoredQuantity = true
  }

  public var didFallback: Bool { violation != nil }

  public init(text: String, violation: DictationGuardViolation? = nil) {
    self.text = text
    self.violation = violation
  }
}

/// 听写润色输出护栏：解析 JSON 响应、防止 LLM 越界回答或过度扩写，
/// 并在润色前后校验关键实体（数字、金额、百分比、版本号、网址、邮箱、否定极性与词典专名）。
public enum DictationGuard {
  private struct JSONPayload: Decodable {
    let text: String
  }

  private static let assistantPrefixes = [
    "好的，", "好的,", "好的！", "好的。",
    "当然，", "当然可以", "没问题，", "没问题,",
    "作为AI", "作为 AI", "作为一个AI", "作为一个 AI",
    "以下是", "下面为您", "下面为你", "我来帮你", "我可以帮你",
    "抱歉，我无法", "抱歉，作为", "很抱歉，",
    "Sure,", "Certainly,", "Here is", "Here's", "Of course,",
  ]

  /// 口述自我修正提示词：出现时说明前文数字/实体可能是口误被说话人主动改口。
  private static let selfCorrectionCues = [
    "不对", "不是", "说错了", "讲错了", "写错了", "打错了",
    "改一下", "改成", "算了", "重来", "重新说", "等一下", "等等",
    "我是说", "应该是", "准确来说", "更正", "哦不", "不好意思",
    "no wait", "i mean", "actually",
  ]

  /// 高置信度指令性否定短语（用于检测润色后是否完全丢失否定语义或无中生有）。
  private static let strongNegationPhrases = [
    "不要再", "千万不要", "千万别", "绝对不", "绝不",
    "不要", "不能", "不可", "不可以", "不得", "切勿", "禁止",
    "无需", "无须", "不需要", "不必", "不再", "不建议",
    "不允许", "不支持", "不包括", "不包含", "不开启", "不启用",
    "未开启", "未启用",
    "don't", "do not", "cannot", "can't", "must not", "should not", "never",
  ]

  /// 宽泛的否定/反向语义词集合（用于确认否定语义在润色后仍以等价形式保留，避免误拦如“不要显示”→“隐藏”）。
  private static let broadNegationIndicators = [
    "不", "别", "没", "无", "非", "勿", "禁", "否", "未", "免",
    "关闭", "停用", "取消", "跳过", "隐藏", "忽略", "拒绝", "阻止", "避免", "防止", "删除", "去掉", "移除",
    "no ", "not ", "never", "don't", "doesn't", "didn't", "can't", "cannot", "won't",
    "without", "avoid", "disable", "skip", "omit", "exclude", "stop", "hide", "off",
  ]

  private static let chineseNumeralChars: Set<Character> = Set("零〇一二两三四五六七八九十百千万亿半")

  private static let urlRegex = try! NSRegularExpression(
    pattern: #"(?:https?://|www\.)[^\s<>\"'，。！？；：、（）【】《》]+"#,
    options: [.caseInsensitive]
  )
  private static let emailRegex = try! NSRegularExpression(
    pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#,
    options: []
  )
  private static let versionOrIPRegex = try! NSRegularExpression(
    pattern: #"(?<![A-Za-z0-9.])v?\d+(?:\.\d+){2,}(?![A-Za-z0-9.])"#,
    options: [.caseInsensitive]
  )
  private static let listPrefixRegex = try! NSRegularExpression(
    pattern: #"(?m)^[ \t]*(?:\d{1,2}[.、)\）]|[（(]\d{1,2}[）)])[ \t]*"#,
    options: []
  )
  private static let arabicNumberRegex = try! NSRegularExpression(
    pattern: #"\d{1,3}(?:,\d{3})+(?:\.\d+)?%?|\d+(?:\.\d+)?%?"#,
    options: []
  )
  private static let chineseNumberSpanRegex = try! NSRegularExpression(
    pattern: #"(?:百分之)?[零〇一二两三四五六七八九十百千万亿]+(?:点[零〇一二三四五六七八九]+|半)?"#,
    options: []
  )

  public static func extractText(from rawResponse: String) -> String {
    var trimmed = rawResponse.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("```") {
      if let firstNewline = trimmed.firstIndex(of: "\n") {
        trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
      }
      if trimmed.hasSuffix("```") {
        trimmed = String(trimmed.dropLast(3))
      }
      trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let data = trimmed.data(using: .utf8),
      let payload = try? JSONDecoder().decode(JSONPayload.self, from: data)
    {
      return payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return trimmed
  }

  public static func sanitize(
    polished: String,
    original: String,
    protectedTerms: [String] = [],
    enableIntegrityGuard: Bool = true
  ) -> String {
    evaluate(
      polished: polished,
      original: original,
      protectedTerms: protectedTerms,
      enableIntegrityGuard: enableIntegrityGuard
    ).text
  }

  public static func evaluate(
    polished: String,
    original: String,
    protectedTerms: [String] = [],
    enableIntegrityGuard: Bool = true
  ) -> DictationGuardResult {
    let result = assess(polished: polished, original: original, protectedTerms: protectedTerms,
                        enableIntegrityGuard: enableIntegrityGuard)
    guard enableIntegrityGuard, result.violation == .alteredNumber,
      let restored = restoreQuantity(source: original, candidate: polished, terms: protectedTerms)
    else { return result }
    return DictationGuardResult(restoring: restored)
  }

  private static func assess(
    polished: String, original: String, protectedTerms: [String], enableIntegrityGuard: Bool
  ) -> DictationGuardResult {
    let cleaned = polished.trimmingCharacters(in: .whitespacesAndNewlines)
    let source = original.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, !source.isEmpty else {
      return DictationGuardResult(text: original)
    }

    let lowerCleaned = cleaned.lowercased()
    let lowerSource = source.lowercased()
    for prefix in assistantPrefixes {
      let lowerPrefix = prefix.lowercased()
      if lowerCleaned.hasPrefix(lowerPrefix) && !lowerSource.hasPrefix(lowerPrefix) {
        return DictationGuardResult(text: original, violation: .assistantReply)
      }
    }

    // 其他位置的“应该是/不对”不授权模型改写、删除或对调金额。
    if MoneyGuard.isBroken(cleaned) || !MoneyGuard.preserves(original: source, output: cleaned) {
      return DictationGuardResult(text: original, violation: .alteredNumber)
    }
    let hasSelfCorrection = containsSelfCorrection(in: lowerSource)
    let coverage = hasSelfCorrection ? removingOldQuantity(source) : source
    if enableIntegrityGuard && coverage.count >= 24 && cleaned.count * 4 < coverage.count * 3
      && TranscriptIntegrity.hasGap(coverage, in: cleaned)
      && (coverage.count >= 60 || TranscriptIntegrity.compact(cleaned).isSubsequence(of: TranscriptIntegrity.compact(coverage))) {
      return DictationGuardResult(text: original, violation: .incompleteTranscript)
    }

    let sourceCount = meaningfulCount(source)
    let outputCount = meaningfulCount(cleaned)
    let maxAllowed =
      sourceCount <= 15
      ? sourceCount + 24
      : max(Int(Double(sourceCount) * 1.65), sourceCount + 30)
    if outputCount > maxAllowed {
      return DictationGuardResult(text: original, violation: .excessiveExpansion)
    }

    guard enableIntegrityGuard else {
      return DictationGuardResult(text: cleaned)
    }

    // 1. 网址与邮箱防篡改 / 防虚构
    if let urlViolation = checkURLsAndEmails(
      original: source, polished: cleaned, hasSelfCorrection: hasSelfCorrection)
    {
      return DictationGuardResult(text: original, violation: urlViolation)
    }

    // 2. 多段版本号与 IP 地址防篡改（如 v0.2.5 / 192.168.0.122）
    if !hasSelfCorrection {
      let origVersions = extractVersionsAndIPs(in: source)
      if !origVersions.isEmpty {
        let polVersions = Set(extractVersionsAndIPs(in: cleaned))
        for token in origVersions where !polVersions.contains(token) {
          return DictationGuardResult(text: original, violation: .alteredNumber)
        }
      }
    }

    // 3. 数字、金额、百分比与长号段防篡改 / 防虚构
    if let numberViolation = checkNumbers(
      original: MoneyGuard.normalized(source), polished: MoneyGuard.normalized(cleaned),
      hasSelfCorrection: hasSelfCorrection)
    {
      return DictationGuardResult(text: original, violation: numberViolation)
    }

    // 改口只允许合并明示的旧数量。其他条件仍需按顺序比较，不能只看数字集合。
    let quantities = facts(source, collapseCorrection: hasSelfCorrection)
    let revised = facts(cleaned, collapseCorrection: hasSelfCorrection)
    // 口语的“一个”可以是冠词。仅在润色时允许删去，明确写出的数字仍受上面的数字检查保护。
    if quantities != revised && !(source.contains("一个") &&
      quantities.filter({ $0 != "1个" }) == revised.filter({ $0 != "1个" }) &&
      revised.count < quantities.count) {
      return DictationGuardResult(text: original, violation: .alteredNumber)
    }
    let before = negations(source), after = negations(cleaned)
    if before == after, !before.isEmpty, movedNegation(source, cleaned) {
      return DictationGuardResult(text: original, violation: .negationDropped)
    }
    if before != after {
      // 保留已有的单条件同义改写，但不能凭其他句中的否定词放行。
      let compact = TranscriptIntegrity.compact(cleaned)
      let hide = before == ["不要"] && after.isEmpty &&
        TranscriptIntegrity.compact(source.replacingOccurrences(of: "不要显示", with: "隐藏")) == compact
      let correction = before == ["不"] && after.isEmpty && source.hasPrefix("不是")
        && source.components(separatedBy: "，是").count == 2
        && source.components(separatedBy: "，是").last.map {
          let revision = TranscriptIntegrity.compact($0)
          return revision.count >= 2 && compact.contains(revision)
            && !compact.contains(TranscriptIntegrity.compact(String(source.dropFirst(2).prefix { $0 != "，" })))
        } == true
      if !hide && !correction {
        return DictationGuardResult(text: original, violation:
          before.count < after.count ? .negationFabricated : .negationDropped)
      }
    }

    // 4. 否定极性反转防护（自修正语句不做严格拦截）
    if !hasSelfCorrection,
      let negationViolation = checkNegationPolarity(original: lowerSource, polished: lowerCleaned)
    {
      return DictationGuardResult(text: original, violation: negationViolation)
    }

    // 5. 词典专名保护（原文已准确出现过的词条，润色不得擅自改写或删除）
    if !hasSelfCorrection && !protectedTerms.isEmpty {
      if hasAlteredProtectedTerm(original: source, polished: cleaned, terms: protectedTerms) {
        return DictationGuardResult(text: original, violation: .alteredProtectedTerm)
      }
    }

    return DictationGuardResult(text: cleaned)
  }

  // 日期、比例、数量均保留单位、次序与重复次数。金额另由 MoneyGuard 精确核对。
  private static let fact = try! NSRegularExpression(
    pattern: #"(百分之)?([负−-]?(?:\d+(?:,\d{3})*(?:\.\d+)?|[零〇一二两三四五六七八九十百千万亿点]+))\s*(%|％|年|月|日|号|台|件|套|份|本|个|人|次|天|周|小时|分钟|千克|公斤|公里|厘米|毫米|米|吨|页|条|组|批|箱|张|辆|只|支|部|块|项|万台|万件|万人)?"#)
  private static let correction = try! NSRegularExpression(
    pattern: #"(\d{1,6})\s*(台|件|套|个|份|本|人|次|天)[\s，,。]*(?:(?:呃|嗯)[\s，,。]*)?(?:(?:不对|我?说错了|应该是|改成|更正为|我是说|准确来说|哦不)[\s，,。]*)+(?=\d{1,6}\s*\2)"#)
  private static let quantity = try! NSRegularExpression(
    pattern: #"(?<![\d.+%负\-])\d{1,6}[ \t]*(台|件|套|份|本|个|人|次)(?:[\s，,。]*(?:对|不对|说错了|更正为|应该是|改成|我是说)(?:[\s，,。]*应该是)?[\s，,。]*\d{1,6}[ \t]*\1)?"#)
  private static let negatives = try! NSRegularExpression(
    pattern: #"不允许|不要求|不需要|不可以|不要|不能|不得|不必|无需|无须|禁止|切勿|不(?!对[，,。\s]|对$)|没有|没|未|别(?!人)|勿|(?i:(?<![a-z])(?:not|never|cannot|don't|can't)(?![a-z]))"#)

  // 只在比较时统一常见的单位年限。“三年”与“3 年”不能让其他已核对的局部修复失效。
  private static let singleYear = try! NSRegularExpression(
    pattern: #"(?<![\d零〇一二两三四五六七八九十百千万亿点])[一二两三四五六七八九](?=\s*年)"#)

  private static let echoedYear = try! NSRegularExpression(
    pattern: #"(?<![\d.])([1-9])\s*年([，。]\s*([一二两三四五六七八九])\s*年)(?=[，。；]|$)"#)

  private static func comparisonText(_ text: String) -> String {
    let normalized = MoneyGuard.normalized(text).replacingOccurrences(
      of: #"(?<!\d)(\d{4})[-/](\d{1,2})[-/](\d{1,2})(?!\d)"#, with: "$1年$2月$3日", options: .regularExpression)
    let result = NSMutableString(string: normalized)
    // 仅认同值的混写复述，如“3年。三年，”。“三年后”另有含义，必须单独保留。
    for item in echoedYear.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)).reversed() {
      if let number = parseChineseNumber(result.substring(with: item.range(at: 3))),
        String(Int(number)) == result.substring(with: item.range(at: 1)) {
        result.deleteCharacters(in: item.range(at: 2))
      }
    }
    let value = result as String
    for item in singleYear.matches(in: value, range: NSRange(value.startIndex..., in: value)).reversed() {
      if let number = parseChineseNumber(result.substring(with: item.range)) {
        result.replaceCharacters(in: item.range, with: String(Int(number)))
      }
    }
    return result as String
  }

  private static func removingOldQuantity(_ text: String) -> String {
    correction.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
  }

  private static func facts(_ text: String, collapseCorrection: Bool) -> [String] {
    var value = comparisonText(text)
    if collapseCorrection {
      value = removingOldQuantity(value)
    }
    let ns = value as NSString
    return fact.matches(in: value, range: NSRange(location: 0, length: ns.length)).compactMap {
      guard $0.range(at: 1).location != NSNotFound || $0.range(at: 3).location != NSNotFound else { return nil }
      let raw = ns.substring(with: $0.range(at: 2)).replacingOccurrences(of: ",", with: "")
      let unit = $0.range(at: 3).location == NSNotFound ? "%" : ns.substring(with: $0.range(at: 3))
      let sign = raw.first.map { "负−-".contains($0) } == true ? "-" : ""
      let body = String(raw.dropFirst(sign.count))
      let number = Decimal(string: body, locale: Locale(identifier: "en_US_POSIX")).map { NSDecimalNumber(decimal: $0).stringValue }
        ?? parseChineseNumber(body).map { NSDecimalNumber(value: $0).stringValue } ?? body
      return sign + number + ($0.range(at: 1).location != NSNotFound || unit == "％" ? "%" : unit)
    }
  }

  // 复核不是润色。保留改口前后的原话，不允许用一份看似完整的新稿覆盖有冲突的原稿。
  static func agreesWithRecognition(_ source: String, _ candidate: String, prefix: Bool = false) -> Bool {
    guard !source.isEmpty, source != candidate else { return true }
    // 仅当新增内容确实位于定稿正文之后才允许多出条件；不能让一句中间插入的“不”冒充新尾句。
    func agrees(_ a: [String], _ b: [String]) -> Bool {
      if a == b { return true }
      guard prefix, b.starts(with: a) else { return false }
      return TranscriptIntegrity.compact(comparisonText(candidate))
        .hasPrefix(TranscriptIntegrity.compact(comparisonText(source)))
    }
    let before = negations(source)
    guard agrees(before, negations(candidate)), before.isEmpty || !movedNegation(source, candidate),
      agrees(facts(source, collapseCorrection: false), facts(candidate, collapseCorrection: false))
    else { return false }
    if !prefix {
      guard MoneyGuard.values(source) == MoneyGuard.values(candidate),
        checkNumbers(original: comparisonText(source), polished: comparisonText(candidate),
                     hasSelfCorrection: false) == nil else { return false }
    }
    return true
  }

  // 正反问句本身没有否定断言。“能不能”后的真正否定条件仍需单独检查。
  private static let question = try! NSRegularExpression(pattern: #"([\p{Han}])不\1|有没有"#)
  private static func negations(_ text: String) -> [String] {
    let value = question.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    return extractNormalizedMatches(negatives, in: value).map { $0 == "没有" ? "没" : $0 }
  }

  // 否定词数量没变，但除它之外正文完全一样，说明否定的对象变了。
  private static func movedNegation(_ source: String, _ output: String) -> Bool {
    func stripped(_ text: String) -> String {
      TranscriptIntegrity.compact(negatives.stringByReplacingMatches(
        in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""))
    }
    let a = source.replacingOccurrences(of: "没有", with: "没")
    let b = output.replacingOccurrences(of: "没有", with: "没")
    return TranscriptIntegrity.compact(a) != TranscriptIntegrity.compact(b) && stripped(a) == stripped(b)
  }

  /// 两边都能唯一定位同一个数量短语时，原样放回整处改口。不能依据“对，应该是”猜测漏掉了“不”。
  private static func restoreQuantity(source: String, candidate: String, terms: [String]) -> String? {
    func spans(_ text: String) -> [Range<String.Index>] {
      quantity.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
        Range($0.range, in: text)
      }
    }
    func compact(_ text: Substring) -> String {
      String(text.filter { !$0.isWhitespace && !"，。；、".contains($0) })
    }
    let before = spans(source), after = spans(candidate)
    guard !before.isEmpty, before.count == after.count else { return nil }
    let changed = zip(before, after).filter { compact(source[$0]) != compact(candidate[$1]) }
    guard changed.count == 1, let (a, b) = changed.first,
      source[a].last == candidate[b].last else { return nil }
    // 避免把不同条目的数字拼到一起。短锚点、重复锚点、单位改变和多处争议一律整篇回退。
    let left = String(compact(source[..<a.lowerBound]).suffix(5))
    let right = String(compact(source[a.upperBound...]).prefix(5))
    let raw = compact(source[...]), output = compact(candidate[...])
    guard left.count >= 4, right.count >= 4,
      compact(candidate[..<b.lowerBound]).hasSuffix(left),
      compact(candidate[b.upperBound...]).hasPrefix(right),
      [left, right].allSatisfy({ key in
        [raw, output].allSatisfy { $0.range(of: key) == $0.range(of: key, options: .backwards) }
      }) else { return nil }

    let fixed = candidate.replacingCharacters(in: b, with: source[a])
    let src = comparisonText(source), dst = comparisonText(fixed)
    guard extractNumericTokens(in: src) == extractNumericTokens(in: dst),
      facts(source, collapseCorrection: false) == facts(fixed, collapseCorrection: false), negations(source) == negations(fixed),
      extractVersionsAndIPs(in: source) == extractVersionsAndIPs(in: fixed),
      checkURLsAndEmails(original: source, polished: fixed, hasSelfCorrection: false) == nil,
      !hasAlteredProtectedTerm(original: source, polished: fixed, terms: terms),
      !TranscriptIntegrity.hasGap(src, in: dst) else { return nil }
    let checked = assess(polished: fixed, original: source, protectedTerms: terms,
                         enableIntegrityGuard: true)
    return checked.didFallback ? nil : checked.text
  }

  public static func maxOutputTokens(for original: String) -> Int {
    let chars = original.count
    return min(3072, max(128, chars * 2 + 64))
  }

  // MARK: - Integrity Checks

  private static func containsSelfCorrection(in lowerText: String) -> Bool {
    selfCorrectionCues.contains { lowerText.contains($0) }
  }

  private static func checkURLsAndEmails(
    original: String,
    polished: String,
    hasSelfCorrection: Bool
  ) -> DictationGuardViolation? {
    let origURLs = Set(extractNormalizedMatches(urlRegex, in: original))
    let polURLs = Set(extractNormalizedMatches(urlRegex, in: polished))
    if !polURLs.subtracting(origURLs).isEmpty {
      return .fabricatedURLOrEmail
    }
    if !hasSelfCorrection && !origURLs.subtracting(polURLs).isEmpty {
      return .alteredURLOrEmail
    }

    let origEmails = Set(extractNormalizedMatches(emailRegex, in: original))
    let polEmails = Set(extractNormalizedMatches(emailRegex, in: polished))
    if !polEmails.subtracting(origEmails).isEmpty {
      return .fabricatedURLOrEmail
    }
    if !hasSelfCorrection && !origEmails.subtracting(polEmails).isEmpty {
      return .alteredURLOrEmail
    }
    return nil
  }

  private static func extractNormalizedMatches(_ regex: NSRegularExpression, in text: String)
    -> [String]
  {
    let ns = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    let trimChars = CharacterSet(charactersIn: ".,;:!?)】」》\"'")
    return matches.map {
      ns.substring(with: $0.range)
        .trimmingCharacters(in: trimChars)
        .lowercased()
    }.filter { !$0.isEmpty }
  }

  private static func extractVersionsAndIPs(in text: String) -> [String] {
    let ns = text as NSString
    return versionOrIPRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
      var token = ns.substring(with: $0.range).lowercased()
      if token.hasPrefix("v") { token.removeFirst() }
      return token
    }
  }

  private struct NumericToken: Equatable {
    let raw: String
    let normalizedDigits: String
    let value: Double?
    let isPercent: Bool
    let scaleMultiplier: Double
    let isLongIdentifier: Bool

    var scaledValue: Double? {
      guard let value else { return nil }
      return value * scaleMultiplier
    }
  }

  private static func checkNumbers(
    original: String,
    polished: String,
    hasSelfCorrection: Bool
  ) -> DictationGuardViolation? {
    // 剔除润色后行首新增的有序列表编号（如 "1. "、"2、"），以及已由专属规则核验过的网址、邮箱和版本号/IP。
    let originalBody = maskStructuredEntities(in: original)
    let polishedBody = maskStructuredEntities(in: stripLeadingListNumbers(from: polished))
    let origTokens = extractNumericTokens(in: originalBody)
    let polTokens = extractNumericTokens(in: polishedBody)
    let origHasChineseNumerals = originalBody.contains { chineseNumeralChars.contains($0) }
    let polHasChineseNumerals = polishedBody.contains { chineseNumeralChars.contains($0) }

    // A. 检查原文中的阿拉伯数字是否被润色篡改或丢弃
    if !origTokens.isEmpty {
      // “120 台，不对，应该是 128 台”只允许略去 120，不影响同段其他数字。
      let ranges = hasSelfCorrection ? arabicNumberRegex.matches(in: originalBody,
        range: NSRange(originalBody.startIndex..., in: originalBody)).map(\.range) : []
      let polChineseValues = polHasChineseNumerals ? extractChineseNumericValues(in: polishedBody) : []
      for (index, orig) in origTokens.enumerated() {
        if matchesAnyToken(orig, in: polTokens) { continue }
        if index + 1 < ranges.count, !orig.isPercent, !orig.isLongIdentifier,
          matchesAnyToken(origTokens[index + 1], in: polTokens) {
          let start = NSMaxRange(ranges[index])
          let between = (originalBody as NSString).substring(with:
            NSRange(location: start, length: ranges[index + 1].location - start))
          if between.count <= 24, between.range(
            of: #"^\s*(?:台|个|件|套|点|分|天|人|次|份|本)?[\s，,。]*(?:(?:呃|嗯)[\s，,。]*)?(?:(?:不对|我?说错了|应该是|改成|更正为|我是说|准确来说|哦不|no wait|i mean)[\s，,。]*)+$"#,
            options: [.regularExpression, .caseInsensitive]) != nil {
            let gap = between.trimmingCharacters(in: .whitespacesAndNewlines)
            if let unit = gap.first, "台个件套点分天人次份本".contains(unit) {
              let after = (originalBody as NSString).substring(from: NSMaxRange(ranges[index + 1]))
              let revised = origTokens[index + 1].raw + String(unit)
              let compact = String(polishedBody.filter { !$0.isWhitespace })
              guard after.trimmingCharacters(in: .whitespacesAndNewlines).first == unit,
                compact.range(of: #"(?<![\d.])"# + NSRegularExpression.escapedPattern(for: revised),
                              options: .regularExpression) != nil else { return .alteredNumber }
            }
            continue
          }
        }
        // 允许极少数等价的中文数字写法（如 10 -> 十），但长号段（手机号/订单号等 >=7 位整数）与百分比必须保留精确阿拉伯数字。
        if !orig.isLongIdentifier && !orig.isPercent,
          let origVal = orig.scaledValue,
          polChineseValues.contains(where: { approxEqual($0, origVal) })
        {
          continue
        }
        return .alteredNumber
      }
    }

    // B. 检查润色结果是否无中生有编造了全新数字
    if !polTokens.isEmpty {
      if origTokens.isEmpty && !origHasChineseNumerals {
        return .fabricatedNumber
      }
      let origChineseValues = origHasChineseNumerals ? extractChineseNumericValues(in: originalBody) : []
      for pol in polTokens {
        if matchesAnyToken(pol, in: origTokens) {
          continue
        }
        if let polVal = pol.scaledValue,
          origChineseValues.contains(where: { approxEqual($0, polVal) })
        {
          continue
        }
        // 允许“三点半” -> “3:30” / “3点30分”中的 30
        if pol.normalizedDigits == "30" && !pol.isPercent && originalBody.contains("半") {
          continue
        }
        return .fabricatedNumber
      }
    }

    return nil
  }

  private static func maskStructuredEntities(in text: String) -> String {
    var result = text
    for regex in [urlRegex, emailRegex, versionOrIPRegex] {
      let range = NSRange(location: 0, length: (result as NSString).length)
      result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
    }
    return result
  }

  private static func stripLeadingListNumbers(from text: String) -> String {
    let range = NSRange(location: 0, length: (text as NSString).length)
    return listPrefixRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
  }

  private static func extractNumericTokens(in text: String) -> [NumericToken] {
    let ns = text as NSString
    let matches = arabicNumberRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    return matches.map { match in
      let raw = ns.substring(with: match.range)
      let isPercent = raw.hasSuffix("%")
      let stripped = raw
        .replacingOccurrences(of: ",", with: "")
        .replacingOccurrences(of: "%", with: "")
      let value = Double(stripped)
      let isLongIdentifier = !stripped.contains(".") && stripped.count >= 7 && !raw.contains(",")

      // 检查紧跟其后的中文量级单位（百/千/万/亿），以支持“1.5万”与“15000”等价比对
      let afterLocation = match.range.location + match.range.length
      var scale = 1.0
      if !isPercent, afterLocation < ns.length {
        var nextChar = ns.substring(with: NSRange(location: afterLocation, length: 1))
        if nextChar == " " && afterLocation + 1 < ns.length {
          nextChar = ns.substring(with: NSRange(location: afterLocation + 1, length: 1))
        }
        switch nextChar {
        case "百": scale = 100
        case "千": scale = 1_000
        case "万": scale = 10_000
        case "亿": scale = 100_000_000
        default: break
        }
      }

      return NumericToken(
        raw: raw,
        normalizedDigits: stripped,
        value: value,
        isPercent: isPercent,
        scaleMultiplier: scale,
        isLongIdentifier: isLongIdentifier
      )
    }
  }

  private static func matchesAnyToken(_ needle: NumericToken, in haystack: [NumericToken]) -> Bool {
    for candidate in haystack {
      if needle.isLongIdentifier || candidate.isLongIdentifier {
        if needle.normalizedDigits == candidate.normalizedDigits
          && needle.isPercent == candidate.isPercent
        {
          return true
        }
        continue
      }
      if needle.isPercent != candidate.isPercent {
        continue
      }
      if needle.normalizedDigits == candidate.normalizedDigits
        && approxEqual(needle.scaleMultiplier, candidate.scaleMultiplier)
      {
        return true
      }
      if let a = needle.scaledValue, let b = candidate.scaledValue, approxEqual(a, b) {
        return true
      }
    }
    return false
  }

  private static func approxEqual(_ a: Double, _ b: Double) -> Bool {
    let tolerance = max(1e-6, max(abs(a), abs(b)) * 1e-6)
    return abs(a - b) <= tolerance
  }

  private static func extractChineseNumericValues(in text: String) -> [Double] {
    let ns = text as NSString
    let matches = chineseNumberSpanRegex.matches(
      in: text, range: NSRange(location: 0, length: ns.length))
    var values: [Double] = []
    for match in matches {
      var span = ns.substring(with: match.range)
      if span.hasPrefix("百分之") {
        span = String(span.dropFirst(3))
      }
      if span.hasSuffix("半") {
        let base = String(span.dropLast())
        if let v = parseChineseNumber(base) {
          values.append(v)
          values.append(v + 0.5)
          values.append(30)
        }
        continue
      }
      if let v = parseChineseNumber(span) {
        values.append(v)
        // 支持口语“一万五” -> 15000 与 1.5 万两种等价表达
        if v >= 10_000 {
          values.append(v / 10_000)
        }
      }
    }
    return values
  }

  static func parseChineseNumber(_ text: String) -> Double? {
    guard !text.isEmpty else { return nil }
    let digits: [Character: Double] = [
      "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3,
      "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]
    let units: [Character: Double] = ["十": 10, "百": 100, "千": 1_000]

    let parts = text.split(separator: "点", maxSplits: 1, omittingEmptySubsequences: false)
    let intPart = String(parts[0])
    var fracValue = 0.0
    if parts.count == 2 {
      var factor = 0.1
      for ch in parts[1] {
        guard let d = digits[ch] else { return nil }
        fracValue += d * factor
        factor *= 0.1
      }
    }

    // 纯数字连读（如“二零二六” -> 2026）
    if intPart.count >= 2 && intPart.allSatisfy({ digits[$0] != nil }) {
      var value = 0.0
      for ch in intPart {
        value = value * 10 + (digits[ch] ?? 0)
      }
      return value + fracValue
    }

    var total = 0.0
    var section = 0.0
    var current: Double?
    var lastUnit: Double = 0
    var sawZero = false

    for ch in intPart {
      if let d = digits[ch] {
        if d == 0 {
          sawZero = true
          current = 0
        } else {
          current = d
        }
      } else if let u = units[ch] {
        let base = current ?? 1
        section += base * u
        current = nil
        lastUnit = u
        sawZero = false
      } else if ch == "万" {
        if let c = current { section += c }
        total += (section == 0 ? 1 : section) * 10_000
        section = 0
        current = nil
        lastUnit = 10_000
        sawZero = false
      } else if ch == "亿" {
        if let c = current { section += c }
        total += (section == 0 ? 1 : section) * 100_000_000
        section = 0
        current = nil
        lastUnit = 100_000_000
        sawZero = false
      } else {
        return nil
      }
    }

    if let c = current {
      // 处理“一万五”“两千三”“三百五”等口语省略末位单位
      if !sawZero && lastUnit >= 100 && c > 0 && c < 10 {
        section += c * (lastUnit / 10)
      } else {
        section += c
      }
    }

    return total + section + fracValue
  }

  private static func checkNegationPolarity(original: String, polished: String)
    -> DictationGuardViolation?
  {
    let origStrongNeg = containsAnyPhrase(strongNegationPhrases, in: original)
    let polStrongNeg = containsAnyPhrase(strongNegationPhrases, in: polished)
    let origBroadNeg = containsAnyPhrase(broadNegationIndicators, in: original)
    let polBroadNeg = containsAnyPhrase(broadNegationIndicators, in: polished)

    if origStrongNeg && !polBroadNeg {
      return .negationDropped
    }
    if !origBroadNeg && polStrongNeg {
      return .negationFabricated
    }
    return nil
  }

  private static func containsAnyPhrase(_ phrases: [String], in lowerText: String) -> Bool {
    for phrase in phrases {
      if phrase.unicodeScalars.allSatisfy(\.isASCII) {
        if containsASCIITerm(phrase, in: lowerText) { return true }
      } else if lowerText.contains(phrase) {
        return true
      }
    }
    return false
  }

  private static func hasAlteredProtectedTerm(
    original: String,
    polished: String,
    terms: [String]
  ) -> Bool {
    let lowerOrig = original.lowercased()
    let lowerPol = polished.lowercased()
    for rawTerm in terms {
      let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
      let asciiOnly = term.unicodeScalars.allSatisfy(\.isASCII)
      if asciiOnly {
        guard term.count >= 3 else { continue }
        let lowerTerm = term.lowercased()
        if containsASCIITerm(lowerTerm, in: lowerOrig) && !containsASCIITerm(lowerTerm, in: lowerPol)
        {
          return true
        }
      } else {
        guard term.count >= 2 else { continue }
        if lowerOrig.contains(term.lowercased()) && !lowerPol.contains(term.lowercased()) {
          return true
        }
      }
    }
    return false
  }

  private static func containsASCIITerm(_ lowerTerm: String, in lowerText: String) -> Bool {
    var cursor = lowerText.startIndex
    while cursor < lowerText.endIndex,
      let range = lowerText.range(of: lowerTerm, range: cursor..<lowerText.endIndex)
    {
      let leftOK: Bool = {
        guard range.lowerBound > lowerText.startIndex else { return true }
        let prev = lowerText[lowerText.index(before: range.lowerBound)]
        return !isASCIIWordChar(prev)
      }()
      let rightOK: Bool = {
        guard range.upperBound < lowerText.endIndex else { return true }
        let next = lowerText[range.upperBound]
        return !isASCIIWordChar(next)
      }()
      if leftOK && rightOK { return true }
      cursor = range.upperBound
    }
    return false
  }

  private static func isASCIIWordChar(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, scalar.isASCII else {
      return false
    }
    return CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
  }

  private static func meaningfulCount(_ text: String) -> Int {
    text.lazy.filter { !$0.isWhitespace && !$0.isPunctuation }.count
  }
}
