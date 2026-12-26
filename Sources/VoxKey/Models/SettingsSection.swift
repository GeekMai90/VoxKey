import AppKit
import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
  static let storageKey = "app.appearance"

  case system
  case light
  case dark

  var id: Self { self }

  var title: String {
    switch self {
    case .system: "跟随系统"
    case .light: "亮色"
    case .dark: "暗色"
    }
  }

  var colorScheme: ColorScheme? {
    switch self {
    case .system: nil
    case .light: .light
    case .dark: .dark
    }
  }

  var nsAppearance: NSAppearance? {
    switch self {
    case .system: nil
    case .light: NSAppearance(named: .aqua)
    case .dark: NSAppearance(named: .darkAqua)
    }
  }

  @MainActor
  func apply() {
    NSApp?.appearance = nsAppearance
  }

  @MainActor
  static func applyStored(store: UserDefaults = .standard) {
    let raw = store.string(forKey: storageKey) ?? AppAppearance.system.rawValue
    (AppAppearance(rawValue: raw) ?? .system).apply()
  }
}

enum AppDockIcon {
  static let storageKey = "app.showDockIcon"
  static let defaultValue = true

  static func isVisible(store: UserDefaults = .standard) -> Bool {
    if store.object(forKey: storageKey) == nil {
      return defaultValue
    }
    return store.bool(forKey: storageKey)
  }

  @MainActor
  static func apply(visible: Bool, preserveKeyWindow: Bool = true) {
    guard let app = NSApp else { return }
    let targetPolicy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
    guard app.activationPolicy() != targetPolicy else { return }

    let keyWindow = preserveKeyWindow ? app.keyWindow : nil
    app.setActivationPolicy(targetPolicy)

    if let keyWindow {
      Task { @MainActor in
        app.activate()
        keyWindow.makeKeyAndOrderFront(nil)
      }
    }
  }

  @MainActor
  static func applyStored(store: UserDefaults = .standard) {
    apply(visible: isVisible(store: store), preserveKeyWindow: false)
  }
}

enum SettingsSection: String, CaseIterable, Identifiable {
  case overview = "概览"
  case modes = "模式"
  case voiceCommands = "语音指令"
  case history = "历史记录"
  case ai = "模型服务"
  case dictionary = "词典"
  case settings = "设置"

  var id: String { rawValue }

  var symbol: String {
    switch self {
    case .overview: "gauge.medium"
    case .history: "clock"
    case .ai: "sparkles"
    case .modes: "square.grid.2x2"
    case .voiceCommands: "command"
    case .dictionary: "text.book.closed"
    case .settings: "gearshape"
    }
  }

  var tint: Color {
    switch self {
    case .overview: .blue
    case .history: .teal
    case .ai: .purple
    case .modes: .indigo
    case .voiceCommands: .orange
    case .dictionary: .green
    case .settings: .gray
    }
  }
}
