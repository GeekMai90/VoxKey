import Foundation

/// 流式 ASR 热词与上下文的粗略 token 估算。
/// 保守估算：宽字符（中日韩等）约 1 token/字，ASCII 约 4 字符/token。
public enum TokenEstimate {
  /// 豆包双向流式接口内联 hotwords 的有效上限约为 100 tokens。
  public static let hotwordBudget = 100

  public static func count(_ text: String) -> Int {
    var wide = 0
    var narrow = 0
    for scalar in text.unicodeScalars {
      if scalar.value >= 0x2E80 {
        wide += 1
      } else {
        narrow += 1
      }
    }
    return wide + (narrow + 3) / 4
  }

  /// 按顺序保留词条直到达到预算上限（新添加的词在前面，天然优先保留最新词条）。
  public static func fitHotwords(_ words: [String], budget: Int = hotwordBudget) -> (
    kept: [String], tokens: Int, dropped: Int
  ) {
    var kept: [String] = []
    var used = 0
    for word in words {
      let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let cost = max(1, count(trimmed))
      guard used + cost <= budget else { continue }
      kept.append(trimmed)
      used += cost
    }
    return (kept, used, max(0, words.count - kept.count))
  }
}
