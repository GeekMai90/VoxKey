import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
  case overview = "概览"
  case skills = "技能"
  case history = "历史记录"
  case speech = "语音输入"
  case ai = "模型服务"
  case dictionary = "词典"
  case settings = "设置"

  var id: String { rawValue }

  var symbol: String {
    switch self {
    case .overview: "gauge.medium"
    case .history: "clock"
    case .speech: "mic"
    case .ai: "sparkles"
    case .skills: "square.grid.2x2"
    case .dictionary: "text.book.closed"
    case .settings: "gearshape"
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
    case .settings: .gray
    }
  }
}
