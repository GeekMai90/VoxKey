import SwiftUI

@main
struct VoxKeyApp: App {
  @Environment(\.openWindow) var openWindow
  @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
  var voice: Voice { Voice.shared }

  private var appearance: AppAppearance {
    AppAppearance(rawValue: appearanceRaw) ?? .system
  }

  init() {
    if CommandLine.arguments.contains("--update-helper") {
      exit(UpdateSwapper.runCLI(arguments: CommandLine.arguments))
    }
    _ = HistoryStore.shared
    _ = DictionaryStore.shared
    _ = HotKeys.shared
    Capture.warmUp()
    ContextCapture.startPreparingElectronApps()
    AppAppearance.applyStored()
    DispatchQueue.main.async {
      UpdateSwapper.writeLaunchConfirmationIfRequested()
      if let failure = Updater.consumeSwapFailure() {
        let alert = NSAlert()
        alert.messageText = "VoxKey 更新未完成"
        alert.informativeText = failure
        alert.runModal()
      }
    }
  }
  var body: some Scene {
    Window("VoxKey", id: "main") {
      MainWindowView()
        .frame(minWidth: 820, minHeight: 560)
        .preferredColorScheme(appearance.colorScheme)
        .onAppear { appearance.apply() }
        .onChange(of: appearanceRaw) { appearance.apply() }
    }.windowToolbarStyle(.unified)
    Window("VoxKey 更新", id: "updates") {
      SoftwareUpdateCard()
        .padding(20)
        .frame(width: 440)
        .preferredColorScheme(appearance.colorScheme)
    }
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)

    MenuBarExtra {
      Button("设置") {
        openWindow(id: "main")
        NSApp.activate()
      }
      Button("检查更新") {
        AppUpdater.shared.checkForUpdates()
        openWindow(id: "updates")
        NSApp.activate()
      }
      Divider()
      Button("退出") { NSApp.terminate(nil) }
    } label: {
      if voice.recording {
        Image(systemName: "record.circle.fill")
      } else {
        Image("MenuBarIcon")
          .renderingMode(.template)
          .accessibilityLabel("VoxKey")
      }
    }
  }
}
