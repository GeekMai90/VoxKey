import Observation
import SwiftUI

@MainActor @Observable final class MenuBarQuickState {
  static let shared = MenuBarQuickState()

  var speechServices: [SpeechService] = []
  var selectedSpeechServiceID: UUID?
  var modes: [DictationMode] = []

  private init() {
    reloadServices()
    reloadModes()
    NotificationCenter.default.addObserver(
      forName: AIServiceStore.didChangeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        MenuBarQuickState.shared.reloadServices()
      }
    }
    NotificationCenter.default.addObserver(
      forName: ModeStoreModel.didChangeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        MenuBarQuickState.shared.reloadModes()
      }
    }
  }

  func reloadServices() {
    if let settings = try? AIServiceStore.load() {
      speechServices = settings.speechServices
      selectedSpeechServiceID = settings.activeSpeechService?.id
    }
  }

  func reloadModes() {
    let store = ModeStoreModel.load()
    modes = store.modes.filter { $0.isDefault || $0.enabled }
  }

  func selectSpeechService(_ id: UUID) {
    guard var settings = try? AIServiceStore.load(),
      settings.speechServices.contains(where: { $0.id == id })
    else { return }
    settings.selectedSpeechServiceID = id
    try? AIServiceStore.save(settings)
  }

  func todayStats(from entries: [HistoryEntry]) -> (todayChars: Int, streakDays: Int) {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    var todayChars = 0
    var activeDays = Set<Date>()

    for entry in entries {
      let text = entry.output.isEmpty ? entry.original : entry.output
      let count = text.count
      if count > 0 || (entry.duration ?? 0) > 0 {
        let day = calendar.startOfDay(for: entry.date)
        activeDays.insert(day)
        if day == today {
          todayChars += count
        }
      }
    }

    let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
    var cursor: Date?
    if activeDays.contains(today) {
      cursor = today
    } else if activeDays.contains(yesterday) {
      cursor = yesterday
    }
    var streak = 0
    while let day = cursor, activeDays.contains(day) {
      streak += 1
      cursor = calendar.date(byAdding: .day, value: -1, to: day)
    }
    return (todayChars, streak)
  }
}

final class VoxKeyAppDelegate: NSObject, NSApplicationDelegate {
  func applicationWillFinishLaunching(_ notification: Notification) {
    AppDockIcon.applyStored()
  }
}

@main
struct VoxKeyApp: App {
  @NSApplicationDelegateAdaptor(VoxKeyAppDelegate.self) private var appDelegate
  @Environment(\.openWindow) var openWindow
  @State private var selection: SettingsSection? = .overview
  @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
  var voice: Voice { Voice.shared }
  var hotKeys: HotKeys { HotKeys.shared }
  var audioDevices: AudioDeviceManager { AudioDeviceManager.shared }
  var history: HistoryStore { HistoryStore.shared }
  var quickState: MenuBarQuickState { MenuBarQuickState.shared }

  private var appearance: AppAppearance {
    AppAppearance(rawValue: appearanceRaw) ?? .system
  }

  init() {
    if CommandLine.arguments.contains("--update-helper") {
      exit(UpdateSwapper.runCLI(arguments: CommandLine.arguments))
    }
    _ = HistoryStore.shared
    _ = DictionaryStore.shared
    _ = VoiceCommandStore.shared
    GetNoteQueue.shared.start()
    _ = HotKeys.shared
    _ = AudioDeviceManager.shared
    _ = MenuBarQuickState.shared
    _ = AppUpdater.shared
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

  private var shortcutSummaryText: String {
    let key = hotKeys.key(for: .primaryDictation) ?? "未设置"
    let mode = hotKeys.mode(for: .primaryDictation).title
    return "快捷键：\(key) · \(mode)"
  }

  private var todaySummaryText: String {
    let stats = quickState.todayStats(from: history.entries)
    let formattedChars = stats.todayChars.formatted(.number)
    return "今日：\(formattedChars) 字 · 连续 \(stats.streakDays) 天"
  }

  var body: some Scene {
    Window("VoxKey", id: "main") {
      MainWindowView(selection: $selection)
        .frame(minWidth: 820, minHeight: 560)
        .preferredColorScheme(appearance.colorScheme)
        .onAppear { appearance.apply() }
        .onChange(of: appearanceRaw) { appearance.apply() }
    }
    .windowToolbarStyle(.unified)
    .onChange(of: voice.modelSettingsRequest) {
      selection = .ai
      openWindow(id: "main")
      NSApp.activate()
    }
    .commands {
      CommandGroup(replacing: .appInfo) {
        Button("关于 VoxKey", systemImage: "info.circle") {
          openWindow(id: "about")
        }
      }
    }

    Window("关于 VoxKey", id: "about") {
      AboutWindowView()
        .preferredColorScheme(appearance.colorScheme)
    }
    .windowStyle(.hiddenTitleBar)
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)

    Window("软件更新", id: "updates") {
      SoftwareUpdateWindowView()
        .preferredColorScheme(appearance.colorScheme)
    }
    .windowResizability(.contentSize)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)

    MenuBarExtra {
      if voice.phase == .processing {
        Button("正在处理…") {}
          .disabled(true)
      } else if voice.active != nil {
        Button("停止听写") {
          voice.stop()
        }
      } else {
        Button("开始听写") {
          voice.trigger(.dictation)
        }
      }

      Text(shortcutSummaryText)
      Text(todaySummaryText)

      Divider()

      if let lastEntry = voice.latestUsableHistoryEntry {
        let previewSource = !lastEntry.output.isEmpty ? lastEntry.output : lastEntry.original
        let previewLine = previewSource
          .replacingOccurrences(of: "\n", with: " ")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        let shortPreview =
          previewLine.count > 18 ? String(previewLine.prefix(18)) + "…" : previewLine
        Menu("最近一次操作") {
          if !shortPreview.isEmpty {
            Text(shortPreview)
            Divider()
          }
          Button("重贴上次结果") {
            voice.reinsertLastResult()
          }
          .disabled(voice.isCapturingOrProcessing)

          if !lastEntry.output.isEmpty {
            Button("复制上次结果") {
              voice.copyLastResult()
            }
          }

          if !lastEntry.original.isEmpty {
            Button("复制上次原文") {
              voice.copyLastOriginal()
            }

            Divider()

            Menu("换模式重新处理") {
              ForEach(quickState.modes) { mode in
                Button(mode.name.isEmpty ? "未命名模式" : mode.name) {
                  voice.reprocessLastEntry(withMode: mode)
                }
              }
            }
            .disabled(voice.isCapturingOrProcessing)
          }
        }
      }

      Menu("听写模式") {
        ForEach(quickState.modes) { mode in
          let isCurrent =
            voice.active == .dictation
            ? voice.activeMode?.id == mode.id
            : mode.isDefault
          Button {
            if voice.active == .dictation, voice.recording || voice.phase == .preparingMicrophone {
              voice.selectMode(mode)
            } else if voice.active == nil {
              voice.trigger(.dictation, held: false, forcedModeID: mode.id)
            }
          } label: {
            if isCurrent {
              Label(mode.name.isEmpty ? "未命名模式" : mode.name, systemImage: "checkmark")
            } else {
              Text(mode.name.isEmpty ? "未命名模式" : mode.name)
            }
          }
          .disabled(voice.phase == .processing)
        }
      }

      Menu("语音服务") {
        ForEach(quickState.speechServices) { service in
          let isSelected = service.id == quickState.selectedSpeechServiceID
          Button {
            quickState.selectSpeechService(service.id)
          } label: {
            if isSelected {
              Label(service.name, systemImage: "checkmark")
            } else {
              Text(service.name)
            }
          }
        }
      }

      Menu("麦克风") {
        Button {
          audioDevices.select(uid: "")
        } label: {
          if audioDevices.selectedUID.isEmpty {
            Label(audioDevices.defaultOptionTitle, systemImage: "checkmark")
          } else {
            Text(audioDevices.defaultOptionTitle)
          }
        }

        ForEach(audioDevices.devices, id: \.uid) { device in
          Button {
            audioDevices.select(uid: device.uid)
          } label: {
            if audioDevices.selectedUID == device.uid {
              Label(device.name, systemImage: "checkmark")
            } else {
              Text(device.name)
            }
          }
        }

        if let disconnected = audioDevices.disconnectedSelection {
          Divider()
          Button {
            audioDevices.select(uid: disconnected.uid)
          } label: {
            Label("\(disconnected.name)（未连接）", systemImage: "checkmark")
          }
        }
      }

      Divider()

      Button("设置…") {
        openWindow(id: "main")
        NSApp.activate()
      }
      .keyboardShortcut(",", modifiers: .command)

      Button("关于 VoxKey") {
        openWindow(id: "about")
        NSApp.activate()
      }

      if let release = AppUpdater.shared.availableRelease {
        Button("发现新版本 v\(release.version.raw)…") {
          openWindow(id: "updates")
          NSApp.activate()
        }
      } else {
        Button("检查更新…") {
          AppUpdater.shared.checkForUpdates(userInitiated: true)
          openWindow(id: "updates")
          NSApp.activate()
        }
      }

      Divider()

      Button("退出 VoxKey") { NSApp.terminate(nil) }
        .keyboardShortcut("q", modifiers: .command)
    } label: {
      if voice.recording {
        Image(systemName: "record.circle.fill")
      } else if voice.phase == .processing {
        Image("MenuBarIcon")
          .renderingMode(.template)
          .opacity(0.45)
          .accessibilityLabel("VoxKey 正在处理")
      } else {
        Image("MenuBarIcon")
          .renderingMode(.template)
          .accessibilityLabel("VoxKey")
      }
    }
  }
}
