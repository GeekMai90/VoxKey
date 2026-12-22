import Foundation

struct OverviewStats: Sendable {
  let totalChars: Int
  let totalDuration: Double
  let averageSpeed: Int
  let savedSeconds: Double
  let dailyChars: [Date: Int]
  let maxDailyChars: Int
  let activeDays: Int
  let currentStreak: Int
  let longestStreak: Int

  init(entries: [HistoryEntry], today: Date = Calendar.current.startOfDay(for: Date())) {
    let calendar = Calendar.current
    var chars = 0
    var duration = 0.0
    var charsWithDuration = 0
    var byDay: [Date: Int] = [:]

    for entry in entries {
      let text = entry.output.isEmpty ? entry.original : entry.output
      let count = text.count
      chars += count

      if let d = entry.duration, d > 0 {
        duration += d
        charsWithDuration += count
      }

      if count > 0 || (entry.duration ?? 0) > 0 {
        let day = calendar.startOfDay(for: entry.date)
        byDay[day, default: 0] += max(count, 1)
      }
    }

    self.totalChars = chars
    self.totalDuration = duration
    self.averageSpeed =
      duration > 0 ? Int(round(Double(charsWithDuration) / (duration / 60.0))) : 0
    let estimatedTypingSeconds = Double(chars) / 45.0 * 60.0
    self.savedSeconds = max(0, estimatedTypingSeconds - duration)
    self.dailyChars = byDay
    self.maxDailyChars = byDay.values.max() ?? 0
    self.activeDays = byDay.count

    let sortedDays = byDay.keys.sorted()
    var longest = 0
    var run = 0
    var previous: Date?
    for day in sortedDays {
      if let prev = previous,
        let nextDay = calendar.date(byAdding: .day, value: 1, to: prev),
        calendar.isDate(day, inSameDayAs: nextDay)
      {
        run += 1
      } else {
        run = 1
      }
      longest = max(longest, run)
      previous = day
    }
    self.longestStreak = longest

    let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
    var current = 0
    var cursor: Date?
    if byDay[today] != nil {
      cursor = today
    } else if byDay[yesterday] != nil {
      cursor = yesterday
    }
    while let day = cursor, byDay[day] != nil {
      current += 1
      cursor = calendar.date(byAdding: .day, value: -1, to: day)
    }
    self.currentStreak = current
  }

  var totalWordsText: (value: String, unit: String) {
    if totalChars >= 10_000 {
      return ("\(totalChars / 1000)K", "字")
    } else if totalChars >= 1000 {
      return (String(format: "%.1fK", Double(totalChars) / 1000.0), "字")
    }
    return ("\(totalChars)", "字")
  }

  var timeSavedText: (value: String, unit: String) {
    Self.formatTime(savedSeconds)
  }

  var totalDurationText: (value: String, unit: String) {
    Self.formatTime(totalDuration)
  }

  private static func formatTime(_ seconds: Double) -> (value: String, unit: String) {
    if seconds >= 3600 {
      let hours = seconds / 3600.0
      return (hours >= 10 ? "\(Int(round(hours)))" : String(format: "%.1f", hours), "小时")
    } else if seconds >= 60 {
      return ("\(Int(round(seconds / 60.0)))", "分钟")
    }
    return ("\(Int(round(seconds)))", "秒")
  }
}
