import AVFoundation
import AppKit
import Carbon
import ServiceManagement
import SwiftUI
import VoxKeyKit

struct SettingsView: View {
  @AppStorage(ContextCapture.enabledKey) private var windowContextEnabled = true
  @State private var systemAudioMode = SystemMuter.mode
  @AppStorage(InsertionFallbackCopy.enabledKey) private var autoCopyOnInsertionFailure = true
  private var audioDevices: AudioDeviceManager { AudioDeviceManager.shared }
  @AppStorage(SoundFeedback.startSoundKey) private var startSoundRaw =
    SoundFeedback.defaultStartSound.rawValue
  @AppStorage(SoundFeedback.stopSoundKey) private var stopSoundRaw =
    SoundFeedback.defaultStopSound.rawValue
  @AppStorage(SoundFeedback.startVolumeKey) private var startSoundVolume =
    SoundFeedback.defaultVolume
  @AppStorage(SoundFeedback.stopVolumeKey) private var stopSoundVolume =
    SoundFeedback.defaultVolume
  @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
  @AppStorage(AppDockIcon.storageKey) private var showDockIcon = AppDockIcon.defaultValue
  @AppStorage(VoiceCommandRouting.matchingKey) private var commandMatching = VoiceCommandRouting.current().matching
  @AppStorage(VoiceCommandRouting.answerKey) private var commandAnswer = VoiceCommandRouting.current().answer
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
  @State private var launchAtLoginError: String?
  @State private var showingStartVolume = false
  @State private var showingStopVolume = false
  @State private var showingFailureLog = false
  @State private var showingDiagnostics = false

  private func speakerSymbol(for volume: Double) -> String {
    if volume <= 0.01 { return "speaker.slash.fill" }
    if volume < 0.34 { return "speaker.wave.1.fill" }
    if volume < 0.67 { return "speaker.wave.2.fill" }
    return "speaker.wave.3.fill"
  }

  @ViewBuilder
  private func soundControlRow(
    title: String,
    soundRaw: Binding<String>,
    volume: Binding<Double>,
    showingVolume: Binding<Bool>
  ) -> some View {
    let isEnabled = soundRaw.wrappedValue != RecordingSound.none.rawValue
    HStack(spacing: 8) {
      Picker("", selection: soundRaw) {
        ForEach(RecordingSound.allCases) { sound in
          Text(sound.title).tag(sound.rawValue)
        }
      }
      .labelsHidden()
      .pickerStyle(.menu)
      .fixedSize()
      .onChange(of: soundRaw.wrappedValue) { _, newValue in
        if let sound = RecordingSound(rawValue: newValue) {
          SoundFeedback.shared.preview(sound, volume: volume.wrappedValue)
        }
      }

      Button {
        if let sound = RecordingSound(rawValue: soundRaw.wrappedValue) {
          SoundFeedback.shared.preview(sound, volume: volume.wrappedValue)
        }
      } label: {
        Image(systemName: "play.fill")
          .font(.system(size: 11, weight: .semibold))
          .frame(width: 20, height: 20)
      }
      .buttonStyle(.borderless)
      .disabled(!isEnabled)
      .help("试听")

      Button {
        showingVolume.wrappedValue.toggle()
      } label: {
        Image(systemName: speakerSymbol(for: volume.wrappedValue))
          .font(.system(size: 12, weight: .semibold))
          .frame(width: 20, height: 20)
      }
      .buttonStyle(.borderless)
      .disabled(!isEnabled)
      .help("调节音量")
      .popover(isPresented: showingVolume, arrowEdge: .bottom) {
        VStack(alignment: .leading, spacing: 10) {
          HStack {
            Text(title)
              .font(.subheadline.weight(.semibold))
            Spacer(minLength: 12)
            Text("\(Int(round(volume.wrappedValue * 100)))%")
              .font(.subheadline)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
          Slider(value: volume, in: 0...1) { editing in
            if !editing, let sound = RecordingSound(rawValue: soundRaw.wrappedValue) {
              SoundFeedback.shared.preview(sound, volume: volume.wrappedValue)
            }
          }
        }
        .padding(14)
        .frame(width: 220)
      }
    }
  }

  private func refreshLaunchAtLogin() {
    launchAtLogin = SMAppService.mainApp.status == .enabled
  }

  private func setLaunchAtLogin(_ enabled: Bool) {
    launchAtLoginError = nil
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      launchAtLogin = SMAppService.mainApp.status == .enabled
      if enabled && SMAppService.mainApp.status == .requiresApproval {
        launchAtLoginError = "请在“系统设置 → 通用 → 登录项”中允许 VoxKey 开机启动。"
      }
    } catch {
      launchAtLogin = SMAppService.mainApp.status == .enabled
      launchAtLoginError = "设置开机启动失败：\(error.localizedDescription)"
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        SettingsCard("通用") {
          SettingsRow("主题") {
            Picker("", selection: $appearanceRaw) {
              ForEach(AppAppearance.allCases) { mode in
                Text(mode.title).tag(mode.rawValue)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
          }
          Divider().padding(.leading, 16)
          SettingsRow("开机自动启动") {
            Toggle(
              "",
              isOn: Binding(
                get: { launchAtLogin },
                set: { setLaunchAtLogin($0) }
              )
            )
            .labelsHidden()
            .toggleStyle(.switch)
          }
          if let launchAtLoginError {
            Divider().padding(.leading, 16)
            Text(launchAtLoginError)
              .font(.footnote)
              .foregroundStyle(.orange)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 16)
              .padding(.vertical, 10)
          }
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("Dock栏图标显示")
              InfoPopoverButton(
                "关闭后将隐藏程序坞中的 VoxKey 图标，仅保留顶部菜单栏图标。",
                title: "Dock栏图标显示"
              )
            }
          } control: {
            Toggle("", isOn: $showDockIcon)
              .labelsHidden()
              .toggleStyle(.switch)
              .onChange(of: showDockIcon) { _, newValue in
                AppDockIcon.apply(visible: newValue)
              }
          }
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("胶囊位置")
              InfoPopoverButton(
                "拖动胶囊后，每台显示器会分别记住位置。重置后，所有显示器上的胶囊都会回到底部居中。",
                title: "胶囊位置")
            }
          } control: {
            Button("重置胶囊位置") { Voice.shared.resetPanelPositions() }
          }
        }

        ShortcutsSettingsSections()

        SettingsCard {
          HStack(spacing: 5) {
            Text("语音输入")
            InfoPopoverButton(
              "录音会发送给模型服务中选定的语音转写服务。单次最长 5 分钟。",
              title: "语音输入"
            )
          }
        } content: {
          SettingsRow("麦克风") {
            Picker(
              "",
              selection: Binding(
                get: { audioDevices.selectedUID },
                set: { audioDevices.select(uid: $0) }
              )
            ) {
              Text(audioDevices.defaultOptionTitle).tag("")
              ForEach(audioDevices.devices, id: \.uid) { device in
                Text(device.name).tag(device.uid)
              }
              if let disconnected = audioDevices.disconnectedSelection {
                Text("\(disconnected.name)（未连接）").tag(disconnected.uid)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
          }
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("窗口上下文增强")
              InfoPopoverButton(
                "录音时并行读取当前光标前后文本与窗口标题发送给豆包识别，可显著提升人名、项目名和专业术语准确率。绝不读取密码框内容。",
                title: "窗口上下文增强"
              )
            }
          } control: {
            Toggle("", isOn: $windowContextEnabled)
              .labelsHidden()
              .toggleStyle(.switch)
          }
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("录音时系统音频")
              InfoPopoverButton(
                "开始听写时自动处理电脑外放或耳机音量，结束时恢复。\n• 压低音量：平滑降至原音量的 15%，适合听音乐、开会和佩戴蓝牙耳机；\n• 完全静音：彻底静音外放（蓝牙耳机不支持硬静音时自动降至 0），适合外放人声视频场景。",
                title: "录音时系统音频"
              )
            }
          } control: {
            Picker("", selection: $systemAudioMode) {
              ForEach(SystemAudioControlMode.allCases) { mode in
                Text(mode.title).tag(mode)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .onChange(of: systemAudioMode) { _, newValue in
              SystemMuter.mode = newValue
            }
          }
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("无法上屏时自动复制到剪贴板")
              InfoPopoverButton(
                "当焦点切走、处于密码框或未授予辅助功能权限导致无法直接上屏时，自动将结果写入剪贴板（保留结果浮窗），切回窗口直接 ⌘V 即可粘贴。",
                title: "无法上屏时自动复制到剪贴板"
              )
            }
          } control: {
            Toggle("", isOn: $autoCopyOnInsertionFailure)
              .labelsHidden()
              .toggleStyle(.switch)
          }
          Divider().padding(.leading, 16)
          SettingsRow("开始提示音") {
            soundControlRow(
              title: "开始提示音音量",
              soundRaw: $startSoundRaw,
              volume: $startSoundVolume,
              showingVolume: $showingStartVolume
            )
          }
          Divider().padding(.leading, 16)
          SettingsRow("结束提示音") {
            soundControlRow(
              title: "结束提示音音量",
              soundRaw: $stopSoundRaw,
              volume: $stopSoundVolume,
              showingVolume: $showingStopVolume
            )
          }
        }

        RecordingSettings()

        SettingsCard {
          HStack(spacing: 5) {
            Text("语音指令")
            InfoPopoverButton(
              "按下语音指令快捷键后，VoxKey 会先将已启用指令的触发词作为热词注入语音识别，并通过本地多层引擎（原文、口语前导词过滤、拼音同音字与模糊音容错）极速匹配。",
              title: "语音指令"
            )
          }
        } content: {
          SettingsRow("本地未命中时用 AI 匹配指令") {
            Toggle("", isOn: $commandMatching).labelsHidden().toggleStyle(.switch)
          }
          SettingsRow("未匹配到指令时进入快速问答") {
            Toggle("", isOn: $commandAnswer).labelsHidden().toggleStyle(.switch)
          }
          Text(VoiceCommandRouting(matching: commandMatching, answer: commandAnswer).summary)
            .font(.caption).foregroundStyle(.secondary)
        }

        SoftwareUpdateCard()

        SettingsCard {
          HStack(spacing: 5) {
            Text("故障日志")
            InfoPopoverButton(
              "记录语音转写或文本润色失败时的诊断信息，支持一键生成脱敏环境诊断报告。",
              title: "故障日志"
            )
          }
        } content: {
          SettingsRow("诊断信息") {
            HStack(spacing: 8) {
              Button("一键诊断") { showingDiagnostics = true }
              Button("查看错误日志") { showingFailureLog = true }
            }
          }
        }

        AboutSettingsCard()
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 20)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    .largeToolbarTitle("设置")
    .onAppear {
      refreshLaunchAtLogin()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      refreshLaunchAtLogin()
    }
    .sheet(isPresented: $showingFailureLog) { FailureLogView() }
    .sheet(isPresented: $showingDiagnostics) { DiagnosticsSheetView() }
  }
}

struct SoftwareUpdateCard: View {
  @Environment(\.openWindow) private var openWindow
  private let updater = AppUpdater.shared

  var body: some View {
    SettingsCard("软件更新") {
      SettingsRow {
        VStack(alignment: .leading, spacing: 2) {
          Text("当前版本")
          Text("\(updater.displayVersion) · 上次检查：\(updater.lastCheckSummary)")
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
      } control: {
        switch updater.state {
        case .idle, .upToDate, .failed:
          Button("检查更新") {
            updater.checkForUpdates(userInitiated: true)
          }
        case .checking:
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在检查…")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        case .available:
          Button("查看更新") {
            openWindow(id: "updates")
            NSApp.activate()
          }
          .buttonStyle(.borderedProminent)
        case .installing:
          Button("查看进度") {
            openWindow(id: "updates")
            NSApp.activate()
          }
        }
      }

      Divider().padding(.leading, 16)

      SettingsRow {
        HStack(spacing: 5) {
          Text("自动检查更新")
          InfoPopoverButton(
            "按所选频率在后台静默检查新版本。发现更新时会在侧边栏出现提醒卡片，不会打断你的使用。",
            title: "自动检查更新"
          )
        }
      } control: {
        Picker(
          "",
          selection: Binding(
            get: { updater.checkFrequency },
            set: { updater.checkFrequency = $0 }
          )
        ) {
          ForEach(UpdateCheckFrequency.allCases) { freq in
            Text(freq.title).tag(freq)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
      }

      switch updater.state {
      case .upToDate:
        Divider().padding(.leading, 16)
        HStack(spacing: 6) {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
          Text("当前已是最新版本")
            .font(.footnote)
            .foregroundStyle(.secondary)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)

      case .available(let release):
        let summary = ReleaseNotesFormatter.previewSummary(release.notes)
        Divider().padding(.leading, 16)
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 8) {
            Text("发现新版本")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.primary)
            Text("v\(release.version.raw)")
              .font(.caption.weight(.semibold))
              .monospacedDigit()
              .foregroundStyle(Color.accentColor)
              .padding(.horizontal, 7)
              .padding(.vertical, 1.5)
              .background(Color.accentColor.opacity(0.12), in: Capsule())
            Spacer(minLength: 8)
            Button("查看更新日志") {
              openWindow(id: "updates")
              NSApp.activate()
            }
            .buttonStyle(.link)
            .font(.footnote)
          }

          if !summary.isEmpty {
            Text(summary)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
              .fixedSize(horizontal: false, vertical: true)
          }

          HStack(spacing: 8) {
            Button("下载并安装") {
              updater.install(release)
              openWindow(id: "updates")
              NSApp.activate()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(Voice.shared.active != nil)
            .help("验证通过后会自动重启 VoxKey，请先结束语音输入。")

            Spacer(minLength: 0)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)

      case .installing(let status):
        Divider().padding(.leading, 16)
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(status)
              .font(.footnote)
              .foregroundStyle(.secondary)
            Spacer()
            if updater.canCancelInstall {
              Button("取消") {
                updater.cancelInstall()
              }
              .buttonStyle(.link)
              .font(.footnote)
            }
          }
          if let progress = updater.downloadProgress {
            ProgressView(value: progress, total: 1.0)
              .progressViewStyle(.linear)
          } else {
            ProgressView()
              .progressViewStyle(.linear)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)

      case .failed(let message):
        Divider().padding(.leading, 16)
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text(message)
            .font(.footnote)
            .foregroundStyle(.orange)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)

      case .idle, .checking:
        EmptyView()
      }
    }
  }
}


private struct AboutSettingsCard: View {
  private static let repositoryURL = URL(string: "https://github.com/\(Updater.repo)")!

  var body: some View {
    SettingsCard("关于") {
      SettingsRow("作者") {
        Text("麦先生")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
      }
      Divider().padding(.leading, 16)
      SettingsRow("GitHub") {
        Link(destination: Self.repositoryURL) {
          HStack(spacing: 4) {
            Text("github.com/\(Updater.repo)")
              .font(.system(size: 13))
            Image(systemName: "arrow.up.right")
              .font(.system(size: 10, weight: .semibold))
          }
        }
      }
    }
  }
}

private struct DiagnosticsSheetView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var report = Self.buildReport()
  @State private var copied = false

  private static func buildReport() -> String {
    let micStatus: String = switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: "已授权"
    case .denied: "已拒绝"
    case .restricted: "受限"
    case .notDetermined: "未请求"
    @unknown default: "未知"
    }
    let axStatus = AXIsProcessTrusted() ? "已授权" : "未授权"
    let secureInput = IsSecureEventInputEnabled() ? "开启（系统会拦截全局键鼠事件）" : "未开启"

    let audio = AudioDeviceManager.shared
    let activeMic =
      audio.selectedUID.isEmpty
      ? audio.defaultOptionTitle
      : (audio.devices.first { $0.uid == audio.selectedUID }?.name
        ?? audio.disconnectedSelection.map { "\($0.name)（未连接）" }
        ?? "未知设备")

    let hotKeys = HotKeys.shared
    let primaryKey = hotKeys.key(for: .primaryDictation) ?? "未设置"
    let primaryMode = hotKeys.mode(for: .primaryDictation).title
    let commandKey = hotKeys.key(for: .action(.voiceCommand)) ?? "未设置"
    let editKey = hotKeys.key(for: .action(.editSelection)) ?? "未设置"

    let aiSummary: String
    if let settings = try? AIServiceStore.load() {
      let speech = settings.activeSpeechService?.name ?? "未配置"
      let text = settings.activeTextService?.name ?? "未配置"
      let ask = settings.activeQuickAskService?.displayTitle ?? "未配置"
      let cmdModel = settings.resolvedVoiceCommandModel().displayLabel
      aiSummary = "语音转写：\(speech) | 文本润色：\(text) | 快速问答：\(ask) | 语音指令：\(cmdModel)"
    } else {
      aiSummary = "读取服务配置失败"
    }

    let entries = HistoryStore.shared.entries
    let pendingRecovery = entries.filter(\.needsRecovery).count
    let recordingsSize = Self.recordingsDirectorySizeString()
    let dictCount = DictionaryStore.shared.entries.count
    let pinnedCount = DictionaryStore.shared.entries.filter(\.pinned).count
    let rulesCount = DictionaryStore.shared.replacementRules.filter(\.enabled).count
    let voiceCommandsCount = VoiceCommandStore.shared.commands.count
    let enabledVoiceCommandsCount = VoiceCommandStore.shared.commands.filter(\.enabled).count

    return """
      VoxKey 环境诊断报告（已排除密钥、转写正文与录音内容）
      ==================================================
      应用版本：\(AppUpdater.shared.displayVersion)
      系统版本：\(ProcessInfo.processInfo.operatingSystemVersionString)
      Dock 图标：\(AppDockIcon.isVisible() ? "显示" : "隐藏")

      [权限与输入安全]
      - 麦克风权限：\(micStatus)
      - 辅助功能权限：\(axStatus)
      - 安全键盘输入：\(secureInput)

      [音频与快捷键]
      - 当前麦克风：\(activeMic)（可用输入设备 \(audio.devices.count) 台）
      - 主听写快捷键：\(primaryKey)（\(primaryMode)）
      - 语音指令快捷键：\(commandKey)
      - 选区语音编辑快捷键：\(editKey)
      - 窗口上下文增强：\(ContextCapture.isEnabled ? "开启" : "关闭")
      - 录音时系统音频：\(SystemMuter.mode.title)

      [模型服务（仅名称，不含密钥）]
      - \(aiSummary)

      [本地数据与词典]
      - 语音指令：\(voiceCommandsCount) 条（已启用 \(enabledVoiceCommandsCount) 条）
      - 历史记录：\(entries.count) 条（待恢复 \(pendingRecovery) 条）
      - 录音目录占用：\(recordingsSize)
      - 词典词条：\(dictCount) 条（置顶 \(pinnedCount) 条），启用替换规则 \(rulesCount) 条
      """
  }

  private static func recordingsDirectorySizeString() -> String {
    let dir = URL.applicationSupportDirectory.appending(path: "VoxKey/Recordings")
    guard
      let files = try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
    else { return "0 MB" }
    let totalBytes = files.reduce(Int64(0)) { sum, url in
      let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
      return sum + Int64(size)
    }
    return ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("一键诊断").font(.title2)
        Spacer()
        Text("仅本地检测，不含密钥与正文")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      TextEditor(text: .constant(report))
        .font(.system(.body, design: .monospaced))
        .frame(minWidth: 620, minHeight: 360)
      HStack {
        Button("刷新") {
          report = Self.buildReport()
          copied = false
        }
        Button(copied ? "已复制" : "复制诊断报告") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(report, forType: .string)
          copied = true
        }
        Spacer()
        Button("关闭") { dismiss() }
      }
    }
    .padding(20)
  }
}

private struct FailureLogView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var contents = FailureLog.read()
  @State private var showingMisses = false
  @State private var confirmingClear = false

  private func refresh() {
    contents = showingMisses ? VoiceCommandMissLog.shared.read() : FailureLog.read()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("日志类型", selection: $showingMisses) {
        Text("错误日志").tag(false)
        Text("语音指令未命中").tag(true)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .onChange(of: showingMisses) { refresh() }
      if showingMisses {
        Text("仅本机保留最近 20 条未命中记录，含转写原文，不纳入一键诊断。")
          .font(.callout).foregroundStyle(.secondary)
      }
      TextEditor(text: .constant(contents))
        .font(.system(.body, design: .monospaced))
        .frame(minWidth: 620, minHeight: 360)
      HStack {
        Button("刷新") { refresh() }
        if showingMisses {
          Button("清空记录") { confirmingClear = true }
            .confirmationDialog("清空所有未命中的语音指令记录？", isPresented: $confirmingClear) {
              Button("清空记录", role: .destructive) {
                do {
                  try VoiceCommandMissLog.shared.clear()
                  refresh()
                } catch {
                  contents = "清空失败：\(error.localizedDescription)"
                }
              }
            }
        }
        Button("复制") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(contents, forType: .string)
        }
        Spacer()
        Button("关闭") { dismiss() }
      }
    }
    .padding(20)
  }
}
