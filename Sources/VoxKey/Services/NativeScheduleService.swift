import EventKit
import Foundation
import VoxKeyKit

/// 原生 macOS EventKit 服务：直接写入系统「提醒事项」与「日历」，无需通过 AppleScript/Shell 绕行。
enum NativeScheduleService {
  static func addReminder(
    parsed: ParsedChineseSchedule,
    listName: String
  ) async throws -> String {
    let store = EKEventStore()
    let granted = try await requestRemindersAccess(store: store)
    guard granted else {
      throw VoxError("未获得“提醒事项”访问权限，请在系统设置 → 隐私与安全性 → 提醒事项中允许 VoxKey")
    }

    let calendar = Calendar.current

    let targetList: EKCalendar?
    let wantedName = listName.trimmingCharacters(in: .whitespacesAndNewlines)
    if !wantedName.isEmpty {
      targetList =
        store.calendars(for: .reminder).first {
          $0.allowsContentModifications
            && $0.title.compare(wantedName, options: [.caseInsensitive, .widthInsensitive])
              == .orderedSame
        }
      guard targetList != nil else { throw VoxError("找不到可写入的提醒事项列表「\(wantedName)」") }
    } else {
      targetList =
        store.defaultCalendarForNewReminders()
        ?? store.calendars(for: .reminder).first(where: \.allowsContentModifications)
    }

    guard let list = targetList else {
      throw VoxError("未找到可写入的提醒事项列表")
    }

    let reminder = EKReminder(eventStore: store)
    reminder.calendar = list
    reminder.title = parsed.title

    if parsed.hasAnyScheduleTime {
      let comps = calendar.dateComponents(
        [.year, .month, .day, .hour, .minute], from: parsed.startDate)
      reminder.dueDateComponents = comps
      reminder.startDateComponents = comps
      reminder.addAlarm(EKAlarm(absoluteDate: parsed.startDate))
    }

    try applySchedule(parsed, to: reminder)
    try store.save(reminder, commit: true)

    if parsed.hasAnyScheduleTime {
      return "已添加提醒：\(parsed.title)（\(ChineseDateTimeParser.formatReminderDate(parsed.startDate))）"
    }
    return "已添加提醒：\(parsed.title)"
  }

  static func addCalendarEvent(
    parsed: ParsedChineseSchedule,
    calendarName: String,
    alertLeadMinutes: Int?
  ) async throws -> String {
    let store = EKEventStore()
    let granted = try await requestCalendarAccess(store: store)
    guard granted else {
      throw VoxError("未获得“日历”访问权限，请在系统设置 → 隐私与安全性 → 日历中允许 VoxKey")
    }


    let targetCal: EKCalendar?
    let wantedName = calendarName.trimmingCharacters(in: .whitespacesAndNewlines)
    if !wantedName.isEmpty {
      targetCal =
        store.calendars(for: .event).first {
          $0.allowsContentModifications
            && $0.title.compare(wantedName, options: [.caseInsensitive, .widthInsensitive])
              == .orderedSame
        }
      guard targetCal != nil else { throw VoxError("找不到可写入的日历「\(wantedName)」") }
    } else {
      targetCal =
        store.defaultCalendarForNewEvents
        ?? store.calendars(for: .event).first(where: \.allowsContentModifications)
    }

    guard let cal = targetCal, cal.allowsContentModifications else {
      throw VoxError("未找到可写入的日历账户")
    }

    let event = EKEvent(eventStore: store)
    event.calendar = cal
    event.title = parsed.title
    event.startDate = parsed.startDate
    event.endDate = parsed.endDate
    if let lead = alertLeadMinutes, lead >= 0 {
      event.addAlarm(EKAlarm(relativeOffset: -TimeInterval(lead * 60)))
    }

    try applySchedule(parsed, to: event)
    try store.save(event, span: .thisEvent, commit: true)
    let rangeStr = ChineseDateTimeParser.formatCalendarRange(
      start: parsed.startDate, end: parsed.endDate)
    return "已添加日程：\(parsed.title)（\(rangeStr)）"
  }

  private static func applySchedule(_ parsed: ParsedChineseSchedule, to item: EKCalendarItem) throws {
    try Task.checkCancellation()
    if let issue = parsed.issue { throw VoxError(issue) }
    if (parsed.hasAnyScheduleTime || item is EKEvent) && parsed.startDate <= Date() {
      throw VoxError("开始时间已过，请重新指定")
    }
    guard let rule = parsed.recurrence else { return }
    let frequency: EKRecurrenceFrequency = switch rule {
    case .daily: .daily
    case .weekly: .weekly
    case .monthly: .monthly
    }
    item.addRecurrenceRule(EKRecurrenceRule(recurrenceWith: frequency, interval: 1, end: nil))
  }

  private static func requestRemindersAccess(store: EKEventStore) async throws -> Bool {
    let status = EKEventStore.authorizationStatus(for: .reminder)
    if status == .fullAccess { return true }
    if status == .denied || status == .restricted { return false }
    return try await store.requestFullAccessToReminders()
  }

  private static func requestCalendarAccess(store: EKEventStore) async throws -> Bool {
    let status = EKEventStore.authorizationStatus(for: .event)
    if status == .fullAccess || status == .writeOnly { return true }
    if status == .denied || status == .restricted { return false }
    return try await store.requestFullAccessToEvents()
  }
}
