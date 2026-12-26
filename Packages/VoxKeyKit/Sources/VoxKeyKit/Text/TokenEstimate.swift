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

// 先覆盖不同指令，再分配个人词典和高频别名。热词仅辅助识别，不能替代触发词。
public struct VoiceCommandHotwords: Sendable {
  private let cores: [String]
  private let alternatives: [String]

  public init(commands: [VoiceCommand], recentIDs: [String] = []) {
    let counts = recentIDs.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
    let ranked = commands.filter(\.isExecutable).sorted {
      counts[$0.id.uuidString, default: 0] > counts[$1.id.uuidString, default: 0]
    }
    cores = ranked.compactMap { command in
      let triggers = command.cleanedTriggers
      if command.savesGetNote && triggers.contains(where: { $0.contains("得到大脑") }) {
        return "得到大脑"
      }
      return triggers.min { TokenEstimate.count($0) < TokenEstimate.count($1) }
    }
    alternatives = ranked.flatMap { command in
      command.cleanedTriggers.filter { !(command.savesGetNote && $0.contains("得到大脑")) }
    }
  }

  public func merged(with dictionary: [String]) -> [String] {
    var seen = Set<String>()
    var candidates = cores
    for i in 0..<max(dictionary.count, alternatives.count) {
      if i < dictionary.count { candidates.append(dictionary[i]) }
      if i < alternatives.count { candidates.append(alternatives[i]) }
    }
    return TokenEstimate.fitHotwords(candidates.filter { seen.insert($0.lowercased()).inserted }).kept
  }
}
