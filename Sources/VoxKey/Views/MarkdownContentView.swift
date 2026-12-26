import AppKit
import SwiftUI

struct MarkdownContentView: View, Equatable {
  let markdown: String
  var fontSize: CGFloat = 13.5
  var lineSpacing: CGFloat = 4.5
  var isDarkHUD: Bool = false

  private enum ColumnAlignment {
    case leading
    case center
    case trailing

    var horizontalAlignment: HorizontalAlignment {
      switch self {
      case .leading: .leading
      case .center: .center
      case .trailing: .trailing
      }
    }

    var textAlignment: TextAlignment {
      switch self {
      case .leading: .leading
      case .center: .center
      case .trailing: .trailing
      }
    }

    var frameAlignment: Alignment {
      switch self {
      case .leading: .leading
      case .center: .center
      case .trailing: .trailing
      }
    }
  }

  private enum Block: Identifiable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case bulletItem(id: Int, indent: Int, text: String)
    case taskItem(id: Int, indent: Int, checked: Bool, text: String)
    case orderedItem(id: Int, indent: Int, number: String, text: String)
    case quote(id: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String)
    case table(id: Int, headers: [String], alignments: [ColumnAlignment], rows: [[String]])
    case divider(id: Int)

    var id: Int {
      switch self {
      case .heading(let id, _, _),
        .paragraph(let id, _),
        .bulletItem(let id, _, _),
        .taskItem(let id, _, _, _),
        .orderedItem(let id, _, _, _),
        .quote(let id, _),
        .codeBlock(let id, _, _),
        .table(let id, _, _, _),
        .divider(let id):
        id
      }
    }
  }

  private var primaryTextColor: Color {
    isDarkHUD ? Color.white.opacity(0.94) : .primary
  }

  private var secondaryTextColor: Color {
    isDarkHUD ? Color.white.opacity(0.65) : .secondary
  }

  private var codeBackgroundColor: Color {
    isDarkHUD ? Color.white.opacity(0.08) : Color.primary.opacity(0.06)
  }

  private var quoteBarColor: Color {
    isDarkHUD ? Color(red: 0.56, green: 0.84, blue: 1).opacity(0.65) : Color.accentColor.opacity(0.55)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(Self.parseBlocks(markdown)) { block in
        blockView(block)
      }
    }
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private func blockView(_ block: Block) -> some View {
    switch block {
    case .heading(_, let level, let text):
      inlineText(text)
        .font(.system(size: headingSize(for: level), weight: .semibold))
        .foregroundStyle(primaryTextColor)
        .lineSpacing(lineSpacing)
        .padding(.top, level <= 2 ? 4 : 2)

    case .paragraph(_, let text):
      inlineText(text)
        .font(.system(size: fontSize))
        .foregroundStyle(primaryTextColor)
        .lineSpacing(lineSpacing)

    case .bulletItem(_, let indent, let text):
      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Text("•")
          .font(.system(size: fontSize, weight: .semibold))
          .foregroundStyle(secondaryTextColor)
        inlineText(text)
          .font(.system(size: fontSize))
          .foregroundStyle(primaryTextColor)
          .lineSpacing(lineSpacing)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.leading, CGFloat(indent) * 14)

    case .taskItem(_, let indent, let checked, let text):
      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Image(systemName: checked ? "checkmark.square.fill" : "square")
          .font(.system(size: max(12, fontSize - 1)))
          .foregroundStyle(
            checked
              ? (isDarkHUD ? Color(red: 0.36, green: 0.88, blue: 0.56) : Color.accentColor)
              : secondaryTextColor
          )
        inlineText(text)
          .font(.system(size: fontSize))
          .foregroundStyle(checked ? secondaryTextColor : primaryTextColor)
          .strikethrough(checked)
          .lineSpacing(lineSpacing)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.leading, CGFloat(indent) * 14)

    case .orderedItem(_, let indent, let number, let text):
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(number + ".")
          .font(.system(size: fontSize, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(secondaryTextColor)
        inlineText(text)
          .font(.system(size: fontSize))
          .foregroundStyle(primaryTextColor)
          .lineSpacing(lineSpacing)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.leading, CGFloat(indent) * 14)

    case .quote(_, let text):
      HStack(alignment: .top, spacing: 10) {
        RoundedRectangle(cornerRadius: 1.5)
          .fill(quoteBarColor)
          .frame(width: 3)
        inlineText(text)
          .font(.system(size: fontSize))
          .foregroundStyle(secondaryTextColor)
          .lineSpacing(lineSpacing)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.vertical, 2)

    case .codeBlock(_, let language, let code):
      MarkdownCodeBlockView(
        language: language,
        code: code,
        fontSize: fontSize,
        primaryTextColor: primaryTextColor,
        secondaryTextColor: secondaryTextColor,
        codeBackgroundColor: codeBackgroundColor,
        isDarkHUD: isDarkHUD
      )

    case .table(_, let headers, let alignments, let rows):
      tableView(headers: headers, alignments: alignments, rows: rows)

    case .divider:
      Divider()
        .overlay(isDarkHUD ? Color.white.opacity(0.14) : Color.primary.opacity(0.12))
        .padding(.vertical, 2)
    }
  }

  private func tableView(
    headers: [String],
    alignments: [ColumnAlignment],
    rows: [[String]]
  ) -> some View {
    let borderColor = isDarkHUD ? Color.white.opacity(0.12) : Color.primary.opacity(0.12)
    let headerBackground = isDarkHUD ? Color.white.opacity(0.08) : Color.primary.opacity(0.06)
    let zebraBackground = isDarkHUD ? Color.white.opacity(0.025) : Color.primary.opacity(0.02)
    let cellFontSize = max(12, fontSize - 1)
    let colCount = headers.count

    return ScrollView(.horizontal, showsIndicators: colCount > 4) {
      Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
        GridRow {
          ForEach(0..<colCount, id: \.self) { col in
            let align = col < alignments.count ? alignments[col] : .leading
            inlineText(headers[col])
              .font(.system(size: cellFontSize, weight: .semibold))
              .foregroundStyle(primaryTextColor)
              .multilineTextAlignment(align.textAlignment)
              .lineSpacing(3)
              .frame(maxWidth: .infinity, alignment: align.frameAlignment)
              .padding(.horizontal, 10)
              .padding(.vertical, 8)
              .background(headerBackground)
          }
        }

        ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
          Rectangle()
            .fill(borderColor)
            .frame(height: 0.75)
            .gridCellUnsizedAxes(.horizontal)

          GridRow {
            ForEach(0..<colCount, id: \.self) { col in
              let align = col < alignments.count ? alignments[col] : .leading
              let value = col < row.count ? row[col] : ""
              inlineText(value)
                .font(.system(size: cellFontSize))
                .foregroundStyle(primaryTextColor)
                .multilineTextAlignment(align.textAlignment)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: align.frameAlignment)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(rowIndex.isMultiple(of: 2) ? Color.clear : zebraBackground)
            }
          }
        }
      }
      .frame(minWidth: colCount <= 4 ? 460 : CGFloat(colCount) * 130, alignment: .leading)
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(borderColor, lineWidth: 0.75)
      )
    }
    .padding(.vertical, 2)
  }

  private func headingSize(for level: Int) -> CGFloat {
    switch level {
    case 1: fontSize + 4
    case 2: fontSize + 2.5
    case 3: fontSize + 1.5
    default: fontSize + 0.5
    }
  }

  private func inlineText(_ source: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace)
    if let attributed = try? AttributedString(markdown: source, options: options) {
      return Text(attributed)
    }
    return Text(source)
  }

  private static func parseBlocks(_ input: String) -> [Block] {
    let normalized = input
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.components(separatedBy: "\n")

    var blocks: [Block] = []
    var nextID = 0
    func makeID() -> Int {
      defer { nextID += 1 }
      return nextID
    }

    var index = 0
    while index < lines.count {
      let rawLine = lines[index]
      let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

      if trimmed.isEmpty {
        index += 1
        continue
      }

      // 围栏代码块（支持 ``` 与 ~~~）
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        let fence = trimmed.hasPrefix("```") ? "```" : "~~~"
        let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        index += 1
        var codeLines: [String] = []
        while index < lines.count {
          if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
            index += 1
            break
          }
          codeLines.append(lines[index])
          index += 1
        }
        blocks.append(
          .codeBlock(
            id: makeID(),
            language: language.isEmpty ? nil : language,
            code: codeLines.joined(separator: "\n")))
        continue
      }

      // GFM 表格（表头行 + 分隔对齐行 + 数据行）
      if let table = parseTable(startingAt: index, in: lines) {
        blocks.append(
          .table(
            id: makeID(),
            headers: table.headers,
            alignments: table.alignments,
            rows: table.rows))
        index = table.nextIndex
        continue
      }

      // 分隔线
      if isHorizontalRule(trimmed) {
        blocks.append(.divider(id: makeID()))
        index += 1
        continue
      }

      // 标题
      if let (level, headingText) = parseHeading(trimmed) {
        blocks.append(.heading(id: makeID(), level: level, text: headingText))
        index += 1
        continue
      }

      // 引用块
      if trimmed.hasPrefix(">") {
        var quoteLines: [String] = []
        while index < lines.count {
          let currentTrimmed = lines[index].trimmingCharacters(in: .whitespaces)
          guard currentTrimmed.hasPrefix(">") else { break }
          var content = String(currentTrimmed.dropFirst())
          if content.hasPrefix(" ") { content.removeFirst() }
          quoteLines.append(content)
          index += 1
        }
        blocks.append(.quote(id: makeID(), text: quoteLines.joined(separator: "\n")))
        continue
      }

      // 任务列表项（- [ ] / - [x]）
      if let (indent, checked, itemText) = parseTaskItem(rawLine) {
        blocks.append(.taskItem(id: makeID(), indent: indent, checked: checked, text: itemText))
        index += 1
        continue
      }

      // 无序列表项
      if let (indent, itemText) = parseBulletItem(rawLine) {
        blocks.append(.bulletItem(id: makeID(), indent: indent, text: itemText))
        index += 1
        continue
      }

      // 有序列表项
      if let (indent, number, itemText) = parseOrderedItem(rawLine) {
        blocks.append(.orderedItem(id: makeID(), indent: indent, number: number, text: itemText))
        index += 1
        continue
      }

      // 普通段落：合并连续非空普通行
      var paragraphLines = [trimmed]
      index += 1
      while index < lines.count {
        let nextRaw = lines[index]
        let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespaces)
        if nextTrimmed.isEmpty
          || nextTrimmed.hasPrefix("```")
          || nextTrimmed.hasPrefix("~~~")
          || nextTrimmed.hasPrefix(">")
          || isHorizontalRule(nextTrimmed)
          || parseHeading(nextTrimmed) != nil
          || parseTaskItem(nextRaw) != nil
          || parseBulletItem(nextRaw) != nil
          || parseOrderedItem(nextRaw) != nil
          || isTableStart(at: index, in: lines)
        {
          break
        }
        paragraphLines.append(nextTrimmed)
        index += 1
      }
      blocks.append(.paragraph(id: makeID(), text: paragraphLines.joined(separator: "\n")))
    }

    return blocks
  }

  private static func isHorizontalRule(_ trimmed: String) -> Bool {
    guard trimmed.count >= 3 else { return false }
    let stripped = trimmed.filter { !$0.isWhitespace }
    guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_"
    else { return false }
    return stripped.allSatisfy { $0 == first }
  }

  private static func parseHeading(_ trimmed: String) -> (Int, String)? {
    let hashes = trimmed.prefix(while: { $0 == "#" })
    guard (1...6).contains(hashes.count) else { return nil }
    let rest = trimmed.dropFirst(hashes.count)
    guard rest.first == " " else { return nil }
    let text = rest.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return nil }
    return (hashes.count, text)
  }

  private static func leadingIndentLevel(_ line: String) -> Int {
    let spaces = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { total, ch in
      total + (ch == "\t" ? 2 : 1)
    }
    return min(3, spaces / 2)
  }

  private static func parseTaskItem(_ line: String) -> (Int, Bool, String)? {
    let indent = leadingIndentLevel(line)
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    for bullet in ["- ", "* ", "+ "] {
      guard trimmed.hasPrefix(bullet) else { continue }
      let rest = trimmed.dropFirst(bullet.count)
      if rest.hasPrefix("[ ] ") {
        return (indent, false, String(rest.dropFirst(4)))
      }
      if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
        return (indent, true, String(rest.dropFirst(4)))
      }
    }
    return nil
  }

  private static func splitTableCells(_ line: String) -> [String]? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard trimmed.contains("|") else { return nil }
    var inner = trimmed
    if inner.hasPrefix("|") { inner.removeFirst() }
    if inner.hasSuffix("|") { inner.removeLast() }
    let cells = inner.split(separator: "|", omittingEmptySubsequences: false).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    return cells.count >= 2 ? cells : nil
  }

  private static func parseTableSeparator(_ line: String) -> [ColumnAlignment]? {
    guard let cells = splitTableCells(line) else { return nil }
    var alignments: [ColumnAlignment] = []
    for cell in cells {
      guard !cell.isEmpty else { return nil }
      let startsColon = cell.hasPrefix(":")
      let endsColon = cell.hasSuffix(":")
      let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
      guard core.count >= 3, core.allSatisfy({ $0 == "-" }) else { return nil }
      if startsColon && endsColon {
        alignments.append(.center)
      } else if endsColon {
        alignments.append(.trailing)
      } else {
        alignments.append(.leading)
      }
    }
    return alignments
  }

  private static func isTableStart(at index: Int, in lines: [String]) -> Bool {
    guard index + 1 < lines.count,
      let headers = splitTableCells(lines[index]),
      let alignments = parseTableSeparator(lines[index + 1])
    else { return false }
    return headers.count == alignments.count
  }

  private static func parseTable(
    startingAt startIndex: Int,
    in lines: [String]
  ) -> (headers: [String], alignments: [ColumnAlignment], rows: [[String]], nextIndex: Int)? {
    guard startIndex + 1 < lines.count,
      let headers = splitTableCells(lines[startIndex]),
      let alignments = parseTableSeparator(lines[startIndex + 1]),
      headers.count == alignments.count
    else { return nil }

    var rows: [[String]] = []
    var cursor = startIndex + 2
    while cursor < lines.count {
      let trimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { break }
      guard let cells = splitTableCells(trimmed) else { break }
      var normalized = cells
      if normalized.count < headers.count {
        normalized.append(contentsOf: Array(repeating: "", count: headers.count - normalized.count))
      } else if normalized.count > headers.count {
        normalized = Array(normalized.prefix(headers.count))
      }
      rows.append(normalized)
      cursor += 1
    }
    return (headers, alignments, rows, cursor)
  }

  private static func parseBulletItem(_ line: String) -> (Int, String)? {
    let indent = leadingIndentLevel(line)
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    for prefix in ["- ", "* ", "+ ", "• "] {
      if trimmed.hasPrefix(prefix) {
        return (indent, String(trimmed.dropFirst(prefix.count)))
      }
    }
    return nil
  }

  private static func parseOrderedItem(_ line: String) -> (Int, String, String)? {
    let indent = leadingIndentLevel(line)
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    let digits = trimmed.prefix(while: \.isNumber)
    guard !digits.isEmpty else { return nil }
    let afterDigits = trimmed.dropFirst(digits.count)
    guard afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") else { return nil }
    let text = String(afterDigits.dropFirst(2))
    return (indent, String(digits), text)
  }
}

private struct MarkdownCodeBlockView: View {
  let language: String?
  let code: String
  let fontSize: CGFloat
  let primaryTextColor: Color
  let secondaryTextColor: Color
  let codeBackgroundColor: Color
  let isDarkHUD: Bool

  @State private var copied = false
  @State private var hovered = false
  @State private var resetTask: Task<Void, Never>?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        if let language, !language.isEmpty {
          Text(language)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(secondaryTextColor)
        } else {
          Text("code")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(secondaryTextColor.opacity(0.65))
        }
        Spacer(minLength: 0)
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(code, forType: .string)
          resetTask?.cancel()
          withAnimation(.easeOut(duration: 0.16)) {
            copied = true
          }
          resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) {
              copied = false
            }
          }
        } label: {
          HStack(spacing: 3.5) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
              .font(.system(size: 10, weight: .semibold))
            Text(copied ? "已复制" : "复制代码")
              .font(.system(size: 10.5, weight: .medium))
          }
          .foregroundStyle(
            copied
              ? (isDarkHUD ? Color(red: 0.36, green: 0.88, blue: 0.56) : Color.green)
              : secondaryTextColor
          )
          .padding(.horizontal, 7)
          .padding(.vertical, 2.5)
          .background(
            (isDarkHUD ? Color.white : Color.primary).opacity(hovered || copied ? 0.12 : 0.06),
            in: Capsule()
          )
        }
        .buttonStyle(.plain)
        .opacity(hovered || copied ? 1 : 0.72)
        .help("复制代码块")
      }

      ScrollView(.horizontal, showsIndicators: false) {
        Text(code)
          .font(.system(size: max(12, fontSize - 1), design: .monospaced))
          .foregroundStyle(primaryTextColor)
          .lineSpacing(3)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 9)
    .background(codeBackgroundColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    .onHover { hovered = $0 }
    .onDisappear {
      resetTask?.cancel()
      resetTask = nil
      copied = false
      hovered = false
    }
  }
}
