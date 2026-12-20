import SwiftUI

@main
struct VoxKeyApp: App {
  @Environment(\.openWindow) var openWindow
  @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
  let voice = Voice.shared

  private var appearance: AppAppearance {
    AppAppearance(rawValue: appearanceRaw) ?? .system
  }

  init() {
    _ = HistoryStore.shared
    _ = DictionaryStore.shared
    _ = HotKeys.shared
    Capture.warmUp()
    AppAppearance.applyStored()
  }
  var body: some Scene {
    Window("VoxKey", id: "main") {
      MainWindowView()
        .frame(minWidth: 820, minHeight: 560)
        .preferredColorScheme(appearance.colorScheme)
        .onAppear { appearance.apply() }
        .onChange(of: appearanceRaw) { appearance.apply() }
    }.windowToolbarStyle(.unified)
    MenuBarExtra {
      if voice.active != nil {
        Text(voice.status)
        if voice.recording { Button("结束录音") { voice.stop() } }
        Button("取消") { voice.cancel() }
      } else {
        ForEach(VoiceAction.allCases) { action in
          Button(action.title) { voice.trigger(action) }
        }
      }
      Divider()
      Button("打开 VoxKey") {
        openWindow(id: "main")
        NSApp.activate()
      }
      Button("退出 VoxKey") { NSApp.terminate(nil) }
    } label: {
      if voice.recording {
        Image(systemName: "record.circle.fill")
      } else {
        Image("MenuBarIcon").accessibilityLabel("VoxKey")
      }
    }
  }
}
