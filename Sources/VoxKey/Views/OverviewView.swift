import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct OverviewView: View {
  var onOpenHistory: () -> Void = {}

  @State private var store = HistoryStore.shared
  @State private var trusted = AXIsProcessTrusted()
  @State private var mic = AVCaptureDevice.authorizationStatus(for: .audio)
  @State private var weekOffset = 0

  private var recentEntries: [HistoryEntry] {
    Array(store.entries.prefix(5))
  }

  private func refreshPermissions() {
    trusted = AXIsProcessTrusted()
    mic = AVCaptureDevice.authorizationStatus(for: .audio)
  }

  var body: some View {
    let stats = store.overviewStats
    ScrollView {
      VStack(alignment: .leading, spacing: 26) {
        Text("所言即所得")
          .font(.system(size: 36, weight: .bold))

        if !trusted || mic != .authorized {
          permissionBanner
        }

        VStack(alignment: .leading, spacing: 14) {
          Text("洞察")
            .font(.title3.weight(.semibold))
            .foregroundStyle(.secondary)

          LazyVGrid(
            columns: [
              GridItem(.flexible(), spacing: 14),
              GridItem(.flexible(), spacing: 14),
            ],
            spacing: 14
          ) {
            MetricCard(
              value: stats.totalWordsText.value,
              unit: stats.totalWordsText.unit,
              label: "口述字数"
            )
            MetricCard(
              value: stats.timeSavedText.value,
              unit: stats.timeSavedText.unit,
              label: "节省时间"
            )
            MetricCard(
              value: "\(stats.averageSpeed)",
              unit: "每分钟字数",
              label: "平均口述速度"
            )
            MetricCard(
              value: stats.totalDurationText.value,
              unit: stats.totalDurationText.unit,
              label: "总口述时间"
            )
          }

          ActivityCalendarCard(
            stats: stats,
            weekOffset: $weekOffset
          )
        }

        VStack(alignment: .leading, spacing: 14) {
          HStack {
            Text("最近转写")
              .font(.title3.weight(.semibold))
              .foregroundStyle(.secondary)
            Spacer()
            Button {
              onOpenHistory()
            } label: {
              HStack(spacing: 3) {
                Text("查看全部")
                Image(systemName: "chevron.right")
                  .font(.caption.weight(.semibold))
              }
              .font(.callout.weight(.medium))
              .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
          }

          RecentTranscriptionsCard(entries: recentEntries)
        }
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 28)
      .padding(.bottom, 36)
    }
    .ignoresSafeArea(.container, edges: .top)
    .scrollEdgeEffectStyle(.none, for: .top)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    .navigationTitle("")
    .onAppear(perform: refreshPermissions)
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in refreshPermissions() }
  }

  private var permissionBanner: some View {
    HStack(spacing: 12) {
      Image(systemName: "exclamationmark.shield.fill")
        .foregroundStyle(.orange)
        .font(.title3)
      VStack(alignment: .leading, spacing: 2) {
        Text("尚有系统权限未开启")
          .font(.callout.weight(.semibold))
        Text("开启麦克风与辅助功能权限后，即可随时按下快捷键语音输入。")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      if mic == .notDetermined {
        Button("允许麦克风") {
          Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            refreshPermissions()
          }
        }
        .controlSize(.small)
      } else if mic != .authorized {
        Link(
          "麦克风设置",
          destination: URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
          )!
        )
        .font(.callout)
      }
      if !trusted {
        Link(
          "辅助功能设置",
          destination: URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
          )!
        )
        .font(.callout)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(Color.orange.opacity(0.08))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.5)
    )
  }
}

private struct MetricCard: View {
  let value: String
  let unit: String
  let label: String

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Text(value)
          .font(.system(size: 26, weight: .bold))
          .monospacedDigit()
        Text(unit)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.primary.opacity(0.85))
      }
      Text(label)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 20)
    .padding(.vertical, 18)
    .background(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    )
  }
}

private struct ActivityCalendarCard: View {
  private static let weekdayLabels = ["S", "M", "T", "W", "T", "F", "S"]
  private static let sundayCalendar: Calendar = {
    var cal = Calendar.current
    cal.firstWeekday = 1  // Sunday
    return cal
  }()
  private static let monthFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "MMMM"
    return formatter
  }()
  private static let dayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "yyyy年M月d日"
    return formatter
  }()

  private struct HoveredDay: Equatable {
    let weekIndex: Int
    let dayIndex: Int
    let date: Date
    let count: Int
  }

  let stats: OverviewStats
  @Binding var weekOffset: Int

  @State private var gridWidth: CGFloat = 0
  @State private var hoveredDay: HoveredDay?

  private let cellSize: CGFloat = 13
  private let cellSpacing: CGFloat = 4

  private var weekCount: Int {
    guard gridWidth > 0 else { return 26 }
    let step = cellSize + cellSpacing
    return max(12, Int(floor((gridWidth + cellSpacing) / step)))
  }

  private func startWeekStart(today: Date, weekCount: Int) -> Date {
    let cal = Self.sundayCalendar
    let thisWeekStart = cal.dateInterval(of: .weekOfYear, for: today)?.start ?? today
    let endWeekStart =
      cal.date(byAdding: .weekOfYear, value: weekOffset * weekCount, to: thisWeekStart)
      ?? thisWeekStart
    return cal.date(byAdding: .weekOfYear, value: -(weekCount - 1), to: endWeekStart)
      ?? endWeekStart
  }

  private func dateAt(startWeek: Date, weekIndex: Int, dayIndex: Int) -> Date {
    Self.sundayCalendar.date(byAdding: .day, value: weekIndex * 7 + dayIndex, to: startWeek)
      ?? startWeek
  }

  private func monthMarkers(startWeek: Date, weekCount: Int) -> [(weekIndex: Int, title: String)] {
    let cal = Self.sundayCalendar
    var markers: [(Int, String)] = []
    var lastMonth = -1
    for index in 0..<weekCount {
      let firstDay = dateAt(startWeek: startWeek, weekIndex: index, dayIndex: 0)
      let month = cal.component(.month, from: firstDay)
      if month != lastMonth {
        if let prev = markers.last, index - prev.0 < 3 {
          // Avoid overlapping month labels on narrow edges.
        } else {
          markers.append((index, Self.monthFormatter.string(from: firstDay)))
        }
        lastMonth = month
      }
    }
    return markers
  }

  private func intensityLevel(for count: Int) -> Int {
    guard count > 0 else { return 0 }
    let maxDaily = max(stats.maxDailyChars, 200)
    let ratio = Double(count) / Double(maxDaily)
    switch ratio {
    case ..<0.25: return 1
    case ..<0.55: return 2
    case ..<0.80: return 3
    default: return 4
    }
  }

  private func cellColor(level: Int) -> Color {
    switch level {
    case 0: Color.primary.opacity(0.05)
    case 1: Color.blue.opacity(0.22)
    case 2: Color.blue.opacity(0.45)
    case 3: Color.blue.opacity(0.72)
    default: Color.blue
    }
  }

  private func hoveredText(for hovered: HoveredDay) -> String {
    let formatted = Self.dayFormatter.string(from: hovered.date)
    return hovered.count > 0 ? "\(formatted) · \(hovered.count) 字" : "\(formatted) · 无记录"
  }

  var body: some View {
    let step = cellSize + cellSpacing
    let gridHeight = 7 * cellSize + 6 * cellSpacing
    let today = Self.sundayCalendar.startOfDay(for: Date())
    let countOfWeeks = weekCount
    let startWeek = startWeekStart(today: today, weekCount: countOfWeeks)
    let markers = monthMarkers(startWeek: startWeek, weekCount: countOfWeeks)

    VStack(alignment: .leading, spacing: 18) {
      HStack(spacing: 0) {
        streakMetric(value: "\(stats.activeDays)", label: "活跃天数")
        streakMetric(value: "\(stats.currentStreak)", label: "当前连续天数")
        streakMetric(value: "\(stats.longestStreak)", label: "最长连续天数")
      }

      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .top, spacing: 8) {
          VStack(spacing: cellSpacing) {
            ForEach(0..<7, id: \.self) { row in
              Text(Self.weekdayLabels[row])
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .frame(width: 14, height: cellSize)
            }
          }

          Canvas { context, _ in
            let radius: CGFloat = 3.5
            for weekIndex in 0..<countOfWeeks {
              let x = CGFloat(weekIndex) * step
              for dayIndex in 0..<7 {
                let y = CGFloat(dayIndex) * step
                let date = dateAt(startWeek: startWeek, weekIndex: weekIndex, dayIndex: dayIndex)
                let rect = CGRect(x: x, y: y, width: cellSize, height: cellSize)
                let path = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
                if date > today {
                  let insetPath = Path(
                    roundedRect: rect.insetBy(dx: 0.375, dy: 0.375),
                    cornerRadius: radius,
                    style: .continuous
                  )
                  context.stroke(insetPath, with: .color(.primary.opacity(0.08)), lineWidth: 0.75)
                } else {
                  let count = stats.dailyChars[date] ?? 0
                  let level = intensityLevel(for: count)
                  context.fill(path, with: .color(cellColor(level: level)))
                  if let hoveredDay,
                    hoveredDay.weekIndex == weekIndex,
                    hoveredDay.dayIndex == dayIndex
                  {
                    let insetPath = Path(
                      roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                      cornerRadius: radius,
                      style: .continuous
                    )
                    context.stroke(insetPath, with: .color(.primary.opacity(0.45)), lineWidth: 1)
                  }
                }
              }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .frame(height: gridHeight)
          .contentShape(Rectangle())
          .onContinuousHover { phase in
            switch phase {
            case .active(let location):
              let weekIndex = Int(floor(location.x / step))
              let dayIndex = Int(floor(location.y / step))
              let localX = location.x - CGFloat(weekIndex) * step
              let localY = location.y - CGFloat(dayIndex) * step
              guard weekIndex >= 0, weekIndex < countOfWeeks,
                dayIndex >= 0, dayIndex < 7,
                localX >= 0, localX <= cellSize,
                localY >= 0, localY <= cellSize
              else {
                if hoveredDay != nil { hoveredDay = nil }
                return
              }
              let date = dateAt(startWeek: startWeek, weekIndex: weekIndex, dayIndex: dayIndex)
              guard date <= today else {
                if hoveredDay != nil { hoveredDay = nil }
                return
              }
              let count = stats.dailyChars[date] ?? 0
              let next = HoveredDay(
                weekIndex: weekIndex, dayIndex: dayIndex, date: date, count: count)
              if hoveredDay != next {
                hoveredDay = next
              }
            case .ended:
              if hoveredDay != nil { hoveredDay = nil }
            }
          }
          .background(
            GeometryReader { geo in
              Color.clear
                .onAppear {
                  if abs(gridWidth - geo.size.width) > 1 {
                    gridWidth = geo.size.width
                  }
                }
                .onChange(of: geo.size.width) { _, newWidth in
                  if abs(gridWidth - newWidth) > 1 {
                    gridWidth = newWidth
                  }
                }
            }
          )
        }

        HStack(spacing: 8) {
          Button {
            hoveredDay = nil
            weekOffset -= 1
          } label: {
            Image(systemName: "chevron.left")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .frame(width: 14)
          .help("更早")

          ZStack(alignment: .leading) {
            ForEach(markers, id: \.weekIndex) { marker in
              Text(marker.title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .offset(x: CGFloat(marker.weekIndex) * step)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .frame(height: 16)

          Button {
            if weekOffset < 0 {
              hoveredDay = nil
              weekOffset += 1
            }
          } label: {
            Image(systemName: "chevron.right")
              .font(.caption.weight(.semibold))
              .foregroundStyle(weekOffset < 0 ? .secondary : .quaternary)
          }
          .buttonStyle(.plain)
          .disabled(weekOffset >= 0)
          .help("更近")
        }

        HStack(spacing: 5) {
          Text("更少")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
          ForEach(0..<5, id: \.self) { level in
            RoundedRectangle(cornerRadius: 3, style: .continuous)
              .fill(cellColor(level: level))
              .frame(width: 12, height: 12)
          }
          Text("更多")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
          Spacer(minLength: 12)
          if let hoveredDay {
            Text(hoveredText(for: hoveredDay))
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .monospacedDigit()
          }
        }
        .padding(.top, 2)
      }
    }
    .padding(20)
    .background(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    )
  }

  private func streakMetric(value: String, label: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline, spacing: 3) {
        Text(value)
          .font(.system(size: 24, weight: .bold))
          .monospacedDigit()
        Text("天")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.primary.opacity(0.85))
      }
      Text(label)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct RecentTranscriptionsCard: View {
  let entries: [HistoryEntry]

  private func formatDuration(_ seconds: Double?) -> String {
    guard let seconds, seconds > 0 else { return "" }
    let total = Int(round(seconds))
    return String(format: "%d:%02d", total / 60, total % 60)
  }

  var body: some View {
    VStack(spacing: 0) {
      if entries.isEmpty {
        HStack(spacing: 10) {
          Image(systemName: "waveform")
            .foregroundStyle(.secondary)
          Text("还没有转写记录，按下快捷键开始说话吧。")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
      } else {
        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
          HStack(alignment: .top, spacing: 14) {
            ZStack {
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
                .frame(width: 32, height: 32)
              Image(systemName: entry.action == .dictation ? "waveform" : "text.bubble")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
              let primary = entry.output.isEmpty ? entry.original : entry.output
              let secondary =
                !entry.output.isEmpty && !entry.original.isEmpty && entry.original != entry.output
                ? entry.original : ""

              Text(primary.isEmpty ? (entry.failure ?? "处理中…") : primary)
                .font(.body.weight(.medium))
                .lineLimit(1)

              if !secondary.isEmpty {
                Text(secondary)
                  .font(.callout)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
            }

            Spacer(minLength: 16)

            VStack(alignment: .trailing, spacing: 4) {
              Text(entry.date, format: .dateTime.hour().minute())
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
              let durationText = formatDuration(entry.duration)
              if !durationText.isEmpty {
                Text(durationText)
                  .font(.caption)
                  .foregroundStyle(.tertiary)
                  .monospacedDigit()
              }
            }
          }
          .padding(.horizontal, 18)
          .padding(.vertical, 14)

          if index < entries.count - 1 {
            Divider()
              .padding(.leading, 64)
          }
        }
      }
    }
    .background(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    )
  }
}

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
