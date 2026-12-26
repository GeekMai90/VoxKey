import Foundation

/// 搜索只对名称、别名与触发词建拼音索引，不接触用户脚本、凭据或转写。
public struct StoreSearchIndex: Sendable {
  private struct Entry: Sendable {
    let name: String
    let words: [String]
    let pinyin: String
    let initials: String
    let other: String
  }
  private let entries: [String: Entry]
  private static let aliases = [
    "key.screenshot_area": "截屏 截图 录屏截图 screenshot",
    "key.screenshot_full": "截屏 截图 screenshot",
    "util.save_getnote": "记笔记 笔记 记录灵感 getnote get笔记",
    "shortcut.save_inspiration": "记笔记 记录灵感",
    "app.notes": "记笔记 苹果笔记 notes",
    "search.google": "google 谷歌 互联网搜索",
    "search.tianyancha": "查公司 查企业 工商信息 企业查询",
    "search.qichacha": "查公司 查企业 工商信息 企业查询",
    "util.add_calendar_event": "开会 会议 日程 日历 预约",
    "util.add_reminder": "待办 提醒 todo",
    "media.set_volume": "开会 音量 声音",
    "system.hide_desktop_files": "开会 演示 隐藏桌面",
    "util.word_count": "写文章 统计字数",
    "util.plain_clipboard": "写文章 去格式 纯文本粘贴",
    "util.copy_md_link": "写文章 markdown 链接",
    "text.markdown_todo": "写文章 待办",
    "app.obsidian": "笔记 黑曜石",
    "local-app.com.rrd.ideashell": "闪念贝壳 记笔记",
    "local-app.com.iget.biji.app": "getnote get笔记 记笔记"
  ]

  public init(_ presets: [VoiceCommandPreset], appNames: [String: String] = [:]) {
    var map: [String: Entry] = [:]
    for p in presets {
      let extra = Self.aliases[p.id] ?? ""
      let words = ([p.name, p.requiredAppBundleID.flatMap { appNames[$0] } ?? ""]
        + p.triggers + extra.components(separatedBy: " ")).filter { !$0.isEmpty }.map(Self.fold)
      let joined = words.joined(separator: " | ")
      let latin = (joined.applyingTransform(.toLatin, reverse: false) ?? joined)
        .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
      let syllables = latin.components(separatedBy: "|").map { $0.split(whereSeparator: \.isWhitespace) }
      map[p.id] = Entry(name: Self.fold(p.name), words: words,
        pinyin: syllables.map { $0.joined() }.joined(separator: " "),
        initials: syllables.map { String($0.compactMap(\.first)) }.joined(separator: " "),
        other: Self.fold(p.summary + " " + p.actionType.title))
    }
    entries = map
  }

  private static func fold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
  }

  public func search(_ query: String, in presets: [VoiceCommandPreset]) -> [VoiceCommandPreset] {
    let terms = Self.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
    guard !terms.isEmpty else { return presets }
    var hits: [(index: Int, score: Int)] = []
    for (i, preset) in presets.enumerated() {
      guard let e = entries[preset.id] else { continue }
      var score = 0
      for term in terms {
        if e.name == term { score += 120 }
        else if e.words.contains(term) { score += 100 }
        else if e.name.contains(term) { score += 90 }
        else if e.words.contains(where: { $0.contains(term) }) { score += 80 }
        else if e.other.contains(term) { score += 60 }
        else if term.count >= 2 && (e.pinyin.contains(term) || e.initials.contains(term)) { score += 45 }
        else if term.count >= 4, term.allSatisfy({ $0.isASCII && $0.isLetter }),
          e.words.contains(where: { word in
            var rest = word[...]
            for ch in term {
              guard let pos = rest.firstIndex(of: ch) else { return false }
              rest = rest[rest.index(after: pos)...]
            }
            return true
          }) { score += 20 }
        else { score = 0; break }
      }
      if score > 0 { hits.append((i, score)) }
    }
    return hits.sorted { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }.map { presets[$0.index] }
  }
}

public struct StoreUsage: Sendable {
  public let recent: [UUID]
  public let frequent: [UUID]
  public let counts: [UUID: Int]

  public init(ids: [String], commands: [VoiceCommand]) {
    let available = Set(commands.map(\.id))
    var order: [UUID] = []
    var totals: [UUID: Int] = [:]
    for raw in ids.prefix(64) {
      guard let id = UUID(uuidString: raw), available.contains(id) else { continue }
      if totals[id] == nil { order.append(id) }
      totals[id, default: 0] += 1
    }
    recent = order
    counts = totals
    frequent = order.sorted { totals[$0, default: 0] > totals[$1, default: 0] }
  }
}

public extension StorePresetPreview {
  func schedule(for content: String) -> ParsedChineseSchedule? {
    guard draft.actionType == .builtIn, !draft.savesGetNote else { return nil }
    let config = draft.actionConfig.builtIn
    return config.kind == .addReminder ? ChineseDateTimeParser.parseReminder(content)
      : ChineseDateTimeParser.parseCalendarEvent(content, defaultDurationMinutes: config.defaultDurationMinutes)
  }

  func localValues(_ content: String) -> [String: String] {
    guard draft.sourcePresetID == "media.set_volume" else { return [:] }
    let value = content.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "％", with: "%")
    let number = value.hasSuffix("%") ? String(value.dropLast()) : value
    guard Double(number) != nil else { return [:] }
    return ["volume": number]
  }

  func validatedValues(_ content: String, extracted: [String: String]) throws -> [String] {
    let values = try VoiceCommandParameterValidator.resolveAndValidate(parameters: draft.parameters,
      context: VoiceCommandRuntimeContext(content: content), extractedValues: extracted)
    return draft.parameters.compactMap { param in
      values[param.name].map { param.displayName + "  " + $0.stringValue }
    }
  }
}
