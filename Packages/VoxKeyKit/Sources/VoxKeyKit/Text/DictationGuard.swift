import Foundation

/// 听写润色护栏触发回退的原因分类。
public enum DictationGuardViolation: String, Equatable, Sendable {
  case assistantReply
  case excessiveExpansion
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

    let hasSelfCorrection = containsSelfCorrection(in: lowerSource)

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
      original: source, polished: cleaned, hasSelfCorrection: hasSelfCorrection)
    {
      return DictationGuardResult(text: original, violation: numberViolation)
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
    if !hasSelfCorrection && !origTokens.isEmpty {
      let polChineseValues = polHasChineseNumerals ? extractChineseNumericValues(in: polishedBody) : []
      for orig in origTokens {
        if matchesAnyToken(orig, in: polTokens) {
          continue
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

  private static func parseChineseNumber(_ text: String) -> Double? {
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
