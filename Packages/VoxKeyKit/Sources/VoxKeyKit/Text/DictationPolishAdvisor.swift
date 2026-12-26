import Foundation

/// 本地听写润色跳过策略的判断结果。
public enum SmartPolishDecisionReason: String, Equatable, Sendable {
  case belowShortThreshold
  case cleanShortUtterance
  case smartSkipDisabled
  case exceedsLengthLimit
  case multiSentenceOrMultiline
  case containsFiller
  case containsSelfCorrection
  case containsRepetition
  case containsFormattingOrListCue
  case needsPunctuationSegmentation
  case containsSpokenChineseNumber
}

public struct SmartPolishDecision: Equatable, Sendable {
  public let shouldSkip: Bool
  public let reason: SmartPolishDecisionReason

  public init(shouldSkip: Bool, reason: SmartPolishDecisionReason) {
    self.shouldSkip = shouldSkip
    self.reason = reason
  }
}

/// 纯本地、零延迟的听写跳过润色决策器：
/// 1. 优先执行“少于 N 字短句跳过”；
/// 2. 开启“智能跳过润色”时，对较短（≤32 字）且无口头禅、无改口、无口吃重复、无排版/列举指令的干净语句直接跳过 LLM 润色。
public enum DictationPolishAdvisor {
  public static let maxSmartSkipMeaningfulChars = 32
  public static let maxUnpunctuatedRunChars = 20

  /// 任何位置出现均表明需要润色清理的明显口语填充词。
  private static let strongFillerCues = [
    "嗯", "呃", "额", "唉", "哎呀", "就是说", "怎么说呢", "那啥", "啥来着", "emmm",
  ]

  /// 句首或分句开头出现后紧跟停顿/逗号时通常是口头填充词（避免误伤“把这个文件发我”中的指示代词）。
  private static let clauseStartFillerRegex = try! NSRegularExpression(
    pattern: #"(?:^|[，,。！？?!\s])(?:那个|就是|然后|反正|其实)[，,、\s]"#,
    options: []
  )

  private static let asciiFillerRegex = try! NSRegularExpression(
    pattern: #"(?i)(?:^|[\s,，])(?:uh+|um+|erm+|hmm+)(?:$|[\s,，.。!?！？])"#,
    options: []
  )

  /// 自我修正与改口提示词：出现时必须交给大模型整理为最终意思。
  private static let selfCorrectionCues = [
    "不对", "不是", "说错了", "讲错了", "写错了", "打错了",
    "改一下", "改成", "算了", "重来", "重新说", "等一下", "等等",
    "我是说", "应该是", "准确来说", "更正", "哦不", "不好意思",
    "no wait", "i mean", "actually",
  ]

  /// 口述排版指令与并列列举词：出现时适合交给大模型做分段或列表排版。
  private static let formattingOrListCues = [
    "换行", "另起一段", "新起一段", "空一行",
    "第一", "第二", "第三", "首先", "其次", "最后",
    "一方面", "另一方面", "一是", "二是", "三是",
  ]

  /// 口吃重复短语（2–4 字非空白片段紧邻重复，如“帮我帮我”“这个这个”）。
  private static let repeatedPhraseRegex = try! NSRegularExpression(
    pattern: #"([\p{Han}A-Za-z0-9]{2,4})[\s，,、]*\1"#,
    options: [.caseInsensitive]
  )

  /// 常见合法中文叠词/短语白名单，避免被误判为口吃重复。
  private static let allowedRepeatedPhrases: Set<String> = [
    "好的", "可以", "谢谢", "拜拜", "哈哈", "呵呵", "嘿嘿", "嗯嗯",
  ]

  /// 多位口语中文数字（如“一百二十五”“两千三百”），交给大模型做阿拉伯数字规范化。
  private static let spokenMultiUnitChineseNumberRegex = try! NSRegularExpression(
    pattern: #"[一二两三四五六七八九][十百千万][一二两三四五六七八九十百千万]+"#,
    options: []
  )

  public static func evaluate(
    text: String,
    shortThreshold: Int,
    smartSkipEnabled: Bool
  ) -> SmartPolishDecision {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let count = meaningfulCount(trimmed)

    if shortThreshold > 0 && count < shortThreshold {
      return SmartPolishDecision(shouldSkip: true, reason: .belowShortThreshold)
    }

    guard smartSkipEnabled else {
      return SmartPolishDecision(shouldSkip: false, reason: .smartSkipDisabled)
    }

    guard count <= maxSmartSkipMeaningfulChars else {
      return SmartPolishDecision(shouldSkip: false, reason: .exceedsLengthLimit)
    }

    // 多行或多于 2 句的表达交给大模型做断句和结构整理
    if trimmed.contains("\n") || terminalPunctuationCount(in: trimmed) > 2 {
      return SmartPolishDecision(shouldSkip: false, reason: .multiSentenceOrMultiline)
    }

    let lower = trimmed.lowercased()

    if containsSelfCorrection(in: lower) {
      return SmartPolishDecision(shouldSkip: false, reason: .containsSelfCorrection)
    }

    if containsFormattingOrListCue(in: lower) {
      return SmartPolishDecision(shouldSkip: false, reason: .containsFormattingOrListCue)
    }

    if containsFiller(in: trimmed, lower: lower) {
      return SmartPolishDecision(shouldSkip: false, reason: .containsFiller)
    }

    if containsStutterRepetition(in: trimmed) {
      return SmartPolishDecision(shouldSkip: false, reason: .containsRepetition)
    }

    if matches(spokenMultiUnitChineseNumberRegex, in: trimmed) {
      return SmartPolishDecision(shouldSkip: false, reason: .containsSpokenChineseNumber)
    }

    // 较长单句若全句中间毫无标点，可能存在需要逗号断句的长口语连句
    if count >= maxUnpunctuatedRunChars && !hasInternalPunctuation(in: trimmed) {
      return SmartPolishDecision(shouldSkip: false, reason: .needsPunctuationSegmentation)
    }

    return SmartPolishDecision(shouldSkip: true, reason: .cleanShortUtterance)
  }

  private static func meaningfulCount(_ text: String) -> Int {
    text.lazy.filter { !$0.isWhitespace && !$0.isPunctuation }.count
  }

  private static func terminalPunctuationCount(in text: String) -> Int {
    let terminals: Set<Character> = ["。", "！", "？", "!", "?"]
    return text.reduce(0) { $0 + (terminals.contains($1) ? 1 : 0) }
  }

  private static func hasInternalPunctuation(in text: String) -> Bool {
    guard text.count > 1 else { return false }
    let body = text.dropLast()
    let separators: Set<Character> = ["，", ",", "、", "：", ":", "；", ";", "。", "？", "?", "！", "!"]
    return body.contains { separators.contains($0) }
  }

  private static func containsSelfCorrection(in lower: String) -> Bool {
    selfCorrectionCues.contains { lower.contains($0) }
  }

  private static func containsFormattingOrListCue(in lower: String) -> Bool {
    formattingOrListCues.contains { lower.contains($0) }
  }

  private static func containsFiller(in text: String, lower: String) -> Bool {
    if strongFillerCues.contains(where: { lower.contains($0) }) {
      return true
    }
    // 句首孤立“啊”或句中带停顿的“啊，”
    if text.hasPrefix("啊") || text.contains("啊，") || text.contains("啊,") {
      return true
    }
    if matches(clauseStartFillerRegex, in: text) {
      return true
    }
    if matches(asciiFillerRegex, in: text) {
      return true
    }
    return false
  }

  private static func containsStutterRepetition(in text: String) -> Bool {
    let ns = text as NSString
    let found = repeatedPhraseRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    for match in found {
      let phrase = ns.substring(with: match.range(at: 1)).lowercased()
      if allowedRepeatedPhrases.contains(phrase) {
        continue
      }
      // 排除纯数字重复（如 2020、1010、1212）
      if phrase.allSatisfy(\.isNumber) {
        continue
      }
      return true
    }
    return false
  }

  private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
    let range = NSRange(location: 0, length: (text as NSString).length)
    return regex.firstMatch(in: text, range: range) != nil
  }
}
