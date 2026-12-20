import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
  case overview = "概览"
  case history = "历史记录"
  case speech = "语音输入"
  case ai = "模型服务"
  case skills = "技能"
  case dictionary = "自定义词典"
  case shortcuts = "快捷键"

  var id: String { rawValue }

  var symbol: String {
    switch self {
    case .overview: "waveform"
    case .history: "clock"
    case .speech: "mic"
    case .ai: "sparkles"
    case .skills: "square.grid.2x2"
    case .dictionary: "text.book.closed"
    case .shortcuts: "keyboard"
    }
  }

  var tint: Color {
    switch self {
    case .overview: .blue
    case .history: .teal
    case .speech: .orange
    case .ai: .purple
    case .skills: .indigo
    case .dictionary: .green
    case .shortcuts: .pink
    }
  }
}
