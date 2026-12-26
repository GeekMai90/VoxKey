import Foundation

public struct ParsedChineseSchedule: Equatable, Sendable {
  public enum RepeatRule: String, Sendable { case daily = "每天", weekly = "每周", monthly = "每月" }
  public let recurrence: RepeatRule?
  public let issue: String?
  public let title: String
  public let startDate: Date
  public let endDate: Date
  public let hasExplicitDate: Bool
  public let hasExplicitTime: Bool
  public let durationMinutes: Int

  public init(
    title: String,
    startDate: Date,
    endDate: Date,
    hasExplicitDate: Bool,
    hasExplicitTime: Bool,
    durationMinutes: Int, recurrence: RepeatRule? = nil, issue: String? = nil
  ) {
    self.recurrence = recurrence
    self.issue = issue
    self.title = title
    self.startDate = startDate
    self.endDate = endDate
    self.hasExplicitDate = hasExplicitDate
    self.hasExplicitTime = hasExplicitTime
    self.durationMinutes = durationMinutes
  }

  public var hasAnyScheduleTime: Bool {
    hasExplicitDate || hasExplicitTime
  }
}

/// 离线中文自然语言日期、时间与时长解析器（供内置提醒事项 / 日历行程动作共享）。
/// 支持：
/// - 相对日期：`今天/今晚/今早/明天/明早/明晚/后天/大后天`
/// - 相对偏移：`10分钟后/半小时后/2小时后/3天后`
/// - 星期表达：`本周X/这周X/下周X/周X/星期X`
/// - 显式日期：`2026年12月28日/12月28号`
/// - 时段与钟点：`凌晨/早上/上午/中午/下午/傍晚/晚上` + `4:30/16:30/4点半/4点一刻/4点三刻/4点30分/四点半/三点`
/// - 行程时长：`半小时/2小时/30分钟/45分钟`
/// 并自动清理标题中已解析的日期时间前缀，保留干净事项标题。
public enum ChineseDateTimeParser {
  public static let ambiguousTime = "时间表达不明确，请补充具体日期和时间"

  public static func parseReminder(
    _ raw: String,
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> ParsedChineseSchedule {
    parse(raw, defaultDurationMinutes: 60, isCalendarEvent: false, now: now, calendar: calendar)
  }

  public static func parseCalendarEvent(
    _ raw: String,
    defaultDurationMinutes: Int = 60,
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> ParsedChineseSchedule {
    parse(
      raw,
      defaultDurationMinutes: max(15, defaultDurationMinutes),
      isCalendarEvent: true,
      now: now,
      calendar: calendar
    )
  }

  public static func formatReminderDate(_ date: Date, calendar: Calendar = .current) -> String {
    let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
    let m = comps.month ?? 1
    let d = comps.day ?? 1
    let h = comps.hour ?? 0
    let min = comps.minute ?? 0
    return String(format: "%d月%d日 %02d:%02d", m, d, h, min)
  }

  public static func formatCalendarRange(
    start: Date,
    end: Date,
    calendar: Calendar = .current
  ) -> String {
    if !calendar.isDate(start, inSameDayAs: end) {
      return formatReminderDate(start, calendar: calendar) + " 至 " + formatReminderDate(end, calendar: calendar)
    }
    let sc = calendar.dateComponents([.month, .day, .hour, .minute], from: start)
    let ec = calendar.dateComponents([.hour, .minute], from: end)
    return String(
      format: "%d月%d日 %02d:%02d-%02d:%02d",
      sc.month ?? 1,
      sc.day ?? 1,
      sc.hour ?? 0,
      sc.minute ?? 0,
      ec.hour ?? 0,
      ec.minute ?? 0
    )
  }

  // MARK: - Core Parsing

  private static func parse(
    _ raw: String,
    defaultDurationMinutes: Int,
    isCalendarEvent: Bool,
    now: Date,
    calendar: Calendar
  ) -> ParsedChineseSchedule {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    var baseComps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
    baseComps.second = 0
    let base = calendar.date(from: baseComps) ?? now

    var target = base
    var hasDate = false
    var hasTime = false
    var durationMinutes = defaultDurationMinutes

    var recurrence: ParsedChineseSchedule.RepeatRule?
    var issue: String?
    var weekdayToday = false
    var monthlyDay: Int?
    var periodHint: String?
    let number = #"(?:[0-9]+|[零〇一二两三四五六七八九十]+)"#
    let day = #"([0-9]{1,2}|[一二两三四五六七八九十]{1,3})"#
    func take(_ match: NSTextCheckingResult) {
      text = replaceRange(text, match.range, with: " ")
    }
    func value(_ m: NSTextCheckingResult, _ i: Int) -> Int? {
      group(text, m, i).flatMap(chineseOrArabicInt)
    }
    func exactDay(_ year: Int, _ month: Int, _ day: Int) -> Date? {
      let parts = DateComponents(year: year, month: month, day: day)
      guard let date = calendar.date(from: parts), calendar.date(date, matchesComponents: parts) else { return nil }
      return date
    }
    let currentYear = calendar.component(.year, from: now)
    let currentMonth = calendar.component(.month, from: now)
    if let m = firstMatch(#"每个?月\s*"# + day + #"\s*[日号]"#, in: text), let d = value(m, 1) {
      recurrence = .monthly
      monthlyDay = d
      hasDate = true
      take(m)
    } else if let m = firstMatch(#"每(?:天|日)"#, in: text) {
      recurrence = .daily
      hasDate = true
      take(m)
    } else if let m = firstMatch(#"每个?(?=周[一二三四五六日天]|星期[一二三四五六日天])"#, in: text) {
      recurrence = .weekly
      take(m)
    }

    // 整段提取时长，避免「一个半小时」被当作「半小时」，或把相对时间当成会议时长。
    // 先换算小数小时，避免整数匹配从小数点后开始。
    while let m = firstMatch(#"([0-9]+[.．][0-9]+)\s*个?\s*小时"#, in: text) {
      guard let raw = group(text, m, 1),
        let hours = Double(raw.replacingOccurrences(of: "．", with: ".")),
        hours <= 8760, hours * 60 >= 1 else {
        issue = "时长无效，请重新指定"
        break
      }
      text = replaceRange(text, m.range, with: "\(Int((hours * 60).rounded()))分钟")
    }
    let amount = #"("# + number + #")"#
    let span = #"(?:时长|持续|大约|大概)?\s*(?:"# + amount + #"\s*个?\s*(半)?\s*小时(?:\s*"# + amount
      + #"\s*分钟)?|半\s*个?\s*小时|"# + amount + #"\s*分钟|"# + amount + #"\s*天(?=\s*(?:之?后|以后)))\s*(之?后|以后)?"#
    for _ in 0..<2 {
      guard let m = firstMatch(span, in: text) else { break }
      let relative = group(text, m, 6) != nil
      if !relative && !isCalendarEvent { break }
      let hours = value(m, 1) ?? 0
      let minutes = value(m, 3) ?? value(m, 4) ?? 0
      let days = value(m, 5)
      guard hours <= 8760, minutes <= 525600, (days ?? 0) < 3660 else {
        issue = "时间跨度过大，请重新指定"; break
      }
      let total = hours * 60 + minutes + (substring(text, m.range).contains("半") ? 30 : 0)
      guard (days ?? total) > 0 else { issue = "时长无效，请重新指定"; break }
      if relative {
        if hasDate { issue = "包含多个时间，请分别创建"; break }
        target = calendar.date(byAdding: days == nil ? .minute : .day, value: days ?? total, to: base) ?? base
        hasDate = true
        hasTime = days == nil
      } else {
        durationMinutes = total
      }
      take(m)
    }

    let monthPattern = #"(下个?月|本月|这个月)\s*"# + day + #"\s*[日号]"#
    let absolute = #"(?:(\d{4}|明|后|今)\s*年\s*)?"# + day + #"\s*月\s*"# + day + #"\s*[日号]"#
    if !hasDate, let m = firstMatch(monthPattern, in: text), let d = value(m, 2) {
      let month = currentMonth + (substring(text, m.range).hasPrefix("下") ? 1 : 0)
      if let date = exactDay(currentYear + (month - 1) / 12, (month - 1) % 12 + 1, d) {
        target = date; hasDate = true
      } else { issue = "日期不存在，请检查月份和日期" }
      take(m)
    } else if !hasDate, let m = firstMatch(absolute, in: text), let mo = value(m, 2), let d = value(m, 3) {
      let year = group(text, m, 1)
      let inferredYear = year == nil
      let y = year.flatMap(Int.init) ?? currentYear + (year == "明" ? 1 : year == "后" ? 2 : 0)
      let useNext = inferredYear && (mo < currentMonth || (mo == currentMonth && d < calendar.component(.day, from: now)))
      if let date = exactDay(y + (useNext ? 1 : 0), mo, d) {
        target = date; hasDate = true
      } else { issue = "日期不存在，请检查年份、月份和日期" }
      take(m)
    } else if !hasDate, let m = firstMatch(#"大后天|后天|明晚|明早|明天|今晚|今早|今天"#, in: text) {
      let word = substring(text, m.range)
      let offset = word == "大后天" ? 3 : word == "后天" ? 2 : word.hasPrefix("明") ? 1 : 0
      if word.contains("晚") { periodHint = "晚上" }
      if word.contains("早") { periodHint = "早上" }
      target = calendar.date(byAdding: .day, value: offset, to: base) ?? base
      hasDate = true
      take(m)
    } else if !hasDate, let m = firstMatch(#"(下下个?|下个?|这|本)?(?:周|星期)([一二三四五六日天])"#, in: text),
      let wd = group(text, m, 2) {
      let prefix = group(text, m, 1) ?? ""
      let desired = ["一","二","三","四","五","六","日"].firstIndex(of: wd) ?? 6
      let today = (calendar.component(.weekday, from: now) + 5) % 7
      var diff = desired - today
      if prefix.hasPrefix("下") { diff += prefix.hasPrefix("下下") ? 14 : 7 }
      if prefix.isEmpty && diff < 0 { diff += 7 }
      weekdayToday = prefix.isEmpty && diff == 0
      target = calendar.date(byAdding: .day, value: diff, to: base) ?? base
      hasDate = true
      take(m)
    }

    let period = #"(凌晨|早上|上午|中午|下午|傍晚|晚上)"#
    let clock = period + #"?\s*"# + day + #"\s*(?:[:：]\s*(\d{1,2})|点(?:\s*(半|一刻|三刻|[0-9]{1,2}|[零〇一二三四五六七八九十]{1,3})\s*分?)?)"#
    func clockMinutes(_ m: NSTextCheckingResult, hint: String?) -> Int? {
      guard var h = value(m, 2), h < 24 else { return nil }
      let fraction = group(text, m, 4) ?? ""
      let minute = value(m, 3) ?? ["半":30, "一刻":15, "三刻":45][fraction] ?? value(m, 4) ?? (fraction.isEmpty ? 0 : 60)
      guard minute < 60 else { return nil }
      if ["下午","晚上","傍晚"].contains(hint ?? "") && (1...11).contains(h) { h += 12 }
      if hint == "中午" && (1...5).contains(h) { h += 12 }
      if (hint == "凌晨" || hint == "晚上") && h == 12 { h = 0 }
      return h * 60 + minute
    }
    var startMinutes: Int?
    var endMinutes: Int?
    var overnight = false
    if let first = firstMatch(clock, in: text) {
      periodHint = group(text, first, 1) ?? periodHint
      startMinutes = clockMinutes(first, hint: periodHint)
      if startMinutes == nil { issue = "开始时间无效" }
      let tail = (text as NSString).substring(from: NSMaxRange(first.range))
      let separator = #"^\s*(?:到|至|[-—–~～])\s*(?:次日|第二天)?\s*"#
      if let end = firstMatch(separator + clock, in: tail) {
        let range = NSRange(location: NSMaxRange(first.range), length: end.range.length)
        let part = substring(text, range)
        overnight = part.contains("次日") || part.contains("第二天")
        if let second = firstMatch(clock, in: text, range: range) {
          let explicit = group(text, second, 1)
          overnight = overnight || explicit == "凌晨"
          endMinutes = clockMinutes(second, hint: explicit ?? (overnight ? nil : periodHint))
        }
        if endMinutes == nil || !isCalendarEvent { issue = "请为日程指定有效区间，提醒事项只支持单个时间" }
        text = replaceRange(text, range, with: " ")
      }
      take(first)
    } else {
      if let m = firstMatch(period, in: text) { periodHint = substring(text, m.range); take(m) }
      if let hint = periodHint {
        startMinutes = (["凌晨":6,"早上":8,"上午":9,"中午":12,"下午":14,"傍晚":18,"晚上":20][hint] ?? 9) * 60
      }
    }
    if let start = startMinutes {
      if let end = endMinutes {
        durationMinutes = end - start + (overnight ? 1440 : 0)
        if durationMinutes <= 0 { issue = "结束时间需晚于开始时间，跨夜请说明次日" }
      }
      hasTime = true
    }
    let time = startMinutes ?? 540
    if let d = monthlyDay {
      for offset in 0...12 {
        let month = currentMonth + offset
        if let date = exactDay(currentYear + (month - 1) / 12, (month - 1) % 12 + 1, d),
          let candidate = calendar.date(byAdding: .minute, value: time, to: date), candidate > now {
          target = candidate; break
        }
      }
      if target <= now { issue = "每月日期无效" }
    } else if startMinutes != nil || (hasDate && !hasTime) {
      target = calendar.date(bySettingHour: time / 60, minute: time % 60, second: 0, of: target) ?? target
    } else if !hasDate && !hasTime && isCalendarEvent {
      target = calendar.dateInterval(of: .hour, for: now)?.end ?? now
    }
    if target <= now {
      if weekdayToday { target = calendar.date(byAdding: .day, value: 7, to: target) ?? target }
      else if recurrence == .daily || (!hasDate && hasTime) {
        target = calendar.date(byAdding: .day, value: 1, to: target) ?? target
      } else if hasDate && issue == nil { issue = "指定的时间已经过去，请重新指定" }
    }
    if issue == nil && (firstMatch(clock, in: text) != nil ||
      firstMatch(#"每(?:个)?(?:年|月|周|星期|工作日|天)|下(?:个)?(?:月|季度|星期|周)|明年|月底|月末|周末|下班前|下班后|饭后|下旬|上旬|中旬|倒数|最后一个|工作日|节后|年底|年初|明天下午|每隔|礼拜|后年|明天|后天|今天|\d+月\d+[日号]|[0-9]+[:：]\d+|下周|周[一二三四五六日天]|[一二三四五六七八九十0-9]+[日号](?:上午|下午|晚上)?"#, in: text) != nil) {
      issue = ambiguousTime
    }
    let cleanedTitle = cleanTitle(text, fallback: "", isCalendarEvent: isCalendarEvent)
    if cleanedTitle.isEmpty { issue = "请补充事项内容" }
    let endDate = calendar.date(byAdding: .minute, value: durationMinutes, to: target) ?? target
    return ParsedChineseSchedule(title: cleanedTitle, startDate: target, endDate: endDate,
      hasExplicitDate: hasDate, hasExplicitTime: hasTime, durationMinutes: durationMinutes,
      recurrence: recurrence, issue: issue)
  }

  private static func cleanTitle(_ text: String, fallback: String, isCalendarEvent: Bool) -> String {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let leadingPunct = CharacterSet(charactersIn: "，,、。：:;；-— \t\n")
    s = s.trimmingCharacters(in: leadingPunct)

    let leadWords = isCalendarEvent
      ? ["请帮我", "帮我", "安排一个", "安排", "预约一个", "预约", "新建", "添加", "的", "去", "要"]
      : ["请帮我", "帮我", "提醒我", "记一下", "添加提醒", "添加待办", "的", "去", "要"]

    for _ in 0..<2 {
      var changed = false
      for word in leadWords {
        if s.hasPrefix(word) {
          let rest = String(s.dropFirst(word.count)).trimmingCharacters(in: leadingPunct)
          if !rest.isEmpty {
            s = rest
            changed = true
            break
          }
        }
      }
      if !changed { break }
    }

    s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: leadingPunct)
    let fallbackClean = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? fallbackClean : s
  }

  private static func chineseOrArabicInt(_ s: String) -> Int? {
    if let n = Int(s) { return n }
    let map: [Character: Int] = [
      "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
      "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]
    if s.count == 2, s.first == "零" || s.first == "〇" { return map[s.last!] }
    if s == "十" { return 10 }
    if let tenIdx = s.firstIndex(of: "十") {
      let before = s[..<tenIdx]
      let after = s[s.index(after: tenIdx)...]
      let tens: Int
      if before.isEmpty {
        tens = 1
      } else if before.count == 1, let v = map[before.first!] {
        tens = v
      } else {
        return nil
      }
      let ones: Int
      if after.isEmpty {
        ones = 0
      } else if after.count == 1, let v = map[after.first!] {
        ones = v
      } else {
        return nil
      }
      return tens * 10 + ones
    }
    if s.count == 1, let v = map[s.first!] { return v }
    return nil
  }

  private static func firstMatch(_ pattern: String, in text: String, range: NSRange? = nil) -> NSTextCheckingResult? {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = range ?? NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.firstMatch(in: text, range: range)
  }

  private static func substring(_ text: String, _ nsRange: NSRange) -> String {
    guard let r = Range(nsRange, in: text) else { return "" }
    return String(text[r])
  }

  private static func group(_ text: String, _ match: NSTextCheckingResult, _ index: Int) -> String? {
    guard index < match.numberOfRanges else { return nil }
    let r = match.range(at: index)
    guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return nil }
    return String(text[swiftRange])
  }

  private static func replaceRange(_ text: String, _ nsRange: NSRange, with replacement: String)
    -> String
  {
    guard let r = Range(nsRange, in: text) else { return text }
    var copy = text
    copy.replaceSubrange(r, with: replacement)
    return copy
  }
}
