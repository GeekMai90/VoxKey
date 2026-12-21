import Foundation

/// 听写润色输出护栏：解析 JSON 响应并防止 LLM 越界回答问题或过度扩写。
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

  public static func sanitize(polished: String, original: String) -> String {
    let cleaned = polished.trimmingCharacters(in: .whitespacesAndNewlines)
    let source = original.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, !source.isEmpty else { return original }

    let lowerCleaned = cleaned.lowercased()
    let lowerSource = source.lowercased()
    for prefix in assistantPrefixes {
      let lowerPrefix = prefix.lowercased()
      if lowerCleaned.hasPrefix(lowerPrefix) && !lowerSource.hasPrefix(lowerPrefix) {
        return original
      }
    }

    let sourceCount = meaningfulCount(source)
    let outputCount = meaningfulCount(cleaned)
    let maxAllowed =
      sourceCount <= 15
      ? sourceCount + 24
      : max(Int(Double(sourceCount) * 1.65), sourceCount + 30)
    if outputCount > maxAllowed {
      return original
    }

    return cleaned
  }

  public static func maxOutputTokens(for original: String) -> Int {
    let chars = original.count
    return min(3072, max(128, chars * 2 + 64))
  }

  private static func meaningfulCount(_ text: String) -> Int {
    text.lazy.filter { !$0.isWhitespace && !$0.isPunctuation }.count
  }
}
