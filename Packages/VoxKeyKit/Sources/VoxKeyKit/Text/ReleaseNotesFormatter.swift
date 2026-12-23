import Foundation

public enum ReleaseNotesFormatter {
  private static let ignoredSectionTitles: Set<String> = [
    "安装与升级",
    "安装说明",
    "下载与安装",
    "校验与签名说明",
    "校验信息",
    "签名说明",
    "installation",
    "verification",
    "checksums",
  ]

  /// 清理 GitHub Release 文本中的冗余下载链接、安装说明和 SHA-256 校验块，
  /// 仅保留面向用户的更新内容 Markdown，供应用内富文本渲染使用。
  public static func cleanForInAppDisplay(_ raw: String) -> String {
    let normalized = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.components(separatedBy: "\n")

    var output: [String] = []
    var skippingSectionLevel: Int?

    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if let (level, title) = parseHeading(trimmed) {
        if let skipLevel = skippingSectionLevel, level > skipLevel {
          continue
        }
        if isIgnoredSectionTitle(title) {
          skippingSectionLevel = level
          continue
        }
        skippingSectionLevel = nil
      }

      if skippingSectionLevel != nil {
        continue
      }

      if isStandaloneDownloadLink(trimmed) {
        continue
      }

      output.append(line)
    }

    // 移除首尾空行以及孤立的分隔线（如「校验与签名说明」前留下的 ---）
    while let first = output.first?.trimmingCharacters(in: .whitespaces),
      first.isEmpty || isHorizontalRule(first)
    {
      output.removeFirst()
    }
    while let last = output.last?.trimmingCharacters(in: .whitespaces),
      last.isEmpty || isHorizontalRule(last)
    {
      output.removeLast()
    }

    // 合并连续超过 2 行的空行
    var compacted: [String] = []
    var emptyRun = 0
    for line in output {
      if line.trimmingCharacters(in: .whitespaces).isEmpty {
        emptyRun += 1
        if emptyRun <= 1 {
          compacted.append("")
        }
      } else {
        emptyRun = 0
        compacted.append(line)
      }
    }

    return compacted.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 提取不含任何 Markdown 符号的简明摘要，适用于侧边栏通知卡片与设置页预览。
  public static func previewSummary(_ raw: String, maxHighlights: Int = 2) -> String {
    let cleaned = cleanForInAppDisplay(raw)
    guard !cleaned.isEmpty else { return "" }

    let lines = cleaned.components(separatedBy: "\n")
    var bullets: [String] = []
    var paragraphs: [String] = []

    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || isHorizontalRule(trimmed) || parseHeading(trimmed) != nil {
        continue
      }
      if let item = stripListPrefix(trimmed) {
        let plain = stripMarkdownInline(item)
        if !plain.isEmpty {
          bullets.append(plain)
        }
      } else {
        let plain = stripMarkdownInline(trimmed)
        if !plain.isEmpty {
          paragraphs.append(plain)
        }
      }
    }

    if !bullets.isEmpty {
      let picked = bullets.prefix(max(1, maxHighlights)).map { item -> String in
        // 若条目包含多个句子，在多条预览时仅取首句，保持卡片精炼
        if maxHighlights > 1, let firstSentence = firstSentence(of: item) {
          return firstSentence
        }
        return item
      }
      return picked.joined(separator: " ")
    }

    return paragraphs.first ?? ""
  }

  /// 去除常见行内 Markdown 语法（链接、加粗、斜体、行内代码、删除线）。
  public static func stripMarkdownInline(_ text: String) -> String {
    var result = text

    // [label](url) -> label
    if let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#) {
      let range = NSRange(result.startIndex..., in: result)
      result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1")
    }

    // **bold** / __bold__ / ~~strike~~ / `code` / *italic* / _italic_
    let patterns = [
      #"\*\*([^*]+)\*\*"#,
      #"__([^_]+)__"#,
      #"~~([^~]+)~~"#,
      #"`([^`]+)`"#,
      #"\*([^*]+)\*"#,
    ]
    for pattern in patterns {
      if let regex = try? NSRegularExpression(pattern: pattern) {
        let range = NSRange(result.startIndex..., in: result)
        result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1")
      }
    }

    // 清理残留的引用符号与多余空格
    if result.hasPrefix(">") {
      result = String(result.dropFirst()).trimmingCharacters(in: .whitespaces)
    }

    return result
      .replacingOccurrences(of: "  ", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func parseHeading(_ trimmed: String) -> (Int, String)? {
    let hashes = trimmed.prefix(while: { $0 == "#" })
    guard (1...6).contains(hashes.count) else { return nil }
    let rest = trimmed.dropFirst(hashes.count)
    guard rest.first == " " else { return nil }
    let title = rest.trimmingCharacters(in: .whitespaces)
    guard !title.isEmpty else { return nil }
    return (hashes.count, title)
  }

  private static func isIgnoredSectionTitle(_ title: String) -> Bool {
    let normalized = title
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    return ignoredSectionTitles.contains(normalized)
  }

  private static func isStandaloneDownloadLink(_ trimmed: String) -> Bool {
    guard trimmed.hasPrefix("["), trimmed.hasSuffix(")"),
      let split = trimmed.range(of: "](")
    else { return false }
    let label = String(trimmed[trimmed.index(after: trimmed.startIndex)..<split.lowerBound])
    let url = String(trimmed[split.upperBound..<trimmed.index(before: trimmed.endIndex)]).lowercased()
    let looksLikeDMG = url.hasSuffix(".dmg") || url.contains("/releases/download/")
    let looksLikeDownloadLabel = label.contains("下载") || label.lowercased().contains("download")
    return looksLikeDMG && looksLikeDownloadLabel
  }

  private static func isHorizontalRule(_ trimmed: String) -> Bool {
    let compact = trimmed.filter { !$0.isWhitespace }
    guard compact.count >= 3, let first = compact.first,
      first == "-" || first == "*" || first == "_"
    else { return false }
    return compact.allSatisfy { $0 == first }
  }

  private static func stripListPrefix(_ trimmed: String) -> String? {
    for prefix in ["- ", "* ", "+ ", "• "] {
      if trimmed.hasPrefix(prefix) {
        return String(trimmed.dropFirst(prefix.count))
      }
    }
    let digits = trimmed.prefix(while: \.isNumber)
    if !digits.isEmpty {
      let rest = trimmed.dropFirst(digits.count)
      if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
        return String(rest.dropFirst(2))
      }
    }
    return nil
  }

  private static func firstSentence(of text: String) -> String? {
    for (idx, ch) in text.enumerated() {
      if ch == "。" || ch == "！" || ch == "？" {
        let end = text.index(text.startIndex, offsetBy: idx + 1)
        return String(text[..<end])
      }
    }
    return nil
  }
}
