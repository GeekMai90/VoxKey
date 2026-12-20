import SwiftUI

@main
struct VoxKeyApp: App {
  @Environment(\.openWindow) var openWindow
  let voice = Voice.shared
  init() {
    UserDefaults.standard.register(defaults: ["hold": true])
    _ = HistoryStore.shared
    _ = HotKeys.shared
    Capture.warmUp()
  }
  var body: some Scene {
    Window("VoxKey", id: "main") {
      MainWindowView().frame(minWidth: 820, minHeight: 560)
    }.windowToolbarStyle(.unified).commands { SidebarCommands() }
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
