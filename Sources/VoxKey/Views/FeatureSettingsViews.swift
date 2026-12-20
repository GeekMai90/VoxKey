import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

struct InfoPopoverButton: View {
  let title: String?
  let message: String
  @State private var isPresented = false

  init(_ message: String, title: String? = nil) {
    self.title = title
    self.message = message
  }

  var body: some View {
    Button {
      isPresented.toggle()
    } label: {
      Image(systemName: "info.circle")
        .foregroundStyle(.secondary)
    }
    .buttonStyle(.plain)
    .popover(isPresented: $isPresented, arrowEdge: .trailing) {
      VStack(alignment: .leading, spacing: 6) {
        if let title {
          Text(title)
            .font(.headline)
        }
        Text(message)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(12)
      .frame(width: 260, alignment: .leading)
    }
  }
}

struct SettingsCard<Header: View, Content: View>: View {
  let header: Header
  let content: Content

  init(
    @ViewBuilder header: () -> Header,
    @ViewBuilder content: () -> Content
  ) {
    self.header = header()
    self.content = content()
  }

  init(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) where Header == Text {
    self.header = Text(title)
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      header
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)

      VStack(spacing: 0) {
        content
      }
      .background(
        Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
      )
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .shadow(color: .black.opacity(0.03), radius: 3, y: 1)
    }
  }
}

struct SettingsRow<Label: View, Control: View>: View {
  let label: Label
  let control: Control

  init(
    @ViewBuilder label: () -> Label,
    @ViewBuilder control: () -> Control
  ) {
    self.label = label()
    self.control = control()
  }

  init(
    _ title: String,
    @ViewBuilder control: () -> Control
  ) where Label == Text {
    self.label = Text(title)
    self.control = control()
  }

  var body: some View {
    HStack(spacing: 12) {
      label
        .font(.system(size: 13))
        .foregroundStyle(.primary)
      Spacer(minLength: 12)
      control
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 11)
  }
}

struct SettingsView: View {
  @AppStorage(DictationPolish.enabledKey) private var llmPolishEnabled = true
  @AppStorage(ShortDictation.key) private var polishThreshold = ShortDictation.defaultThreshold
  @AppStorage(CJKSpacing.enabledKey) private var cjkSpacingEnabled = true
  @AppStorage(TrailingPunctuationTrimmer.enabledKey) private var trimTrailingPeriod = true
  @AppStorage(ContextCapture.enabledKey) private var windowContextEnabled = true
  @AppStorage(SystemMuter.enabledKey) private var muteSystemAudio = false
  @AppStorage(DoubaoSpeechProviderAdapter.accuracyKey) private var accuracyFirst = false
  @AppStorage("mic") private var selectedMicrophone = ""
  @AppStorage(SoundFeedback.startSoundKey) private var startSoundRaw =
    SoundFeedback.defaultStartSound.rawValue
  @AppStorage(SoundFeedback.stopSoundKey) private var stopSoundRaw =
    SoundFeedback.defaultStopSound.rawValue
  @AppStorage(SoundFeedback.startVolumeKey) private var startSoundVolume =
    SoundFeedback.defaultVolume
  @AppStorage(SoundFeedback.stopVolumeKey) private var stopSoundVolume =
    SoundFeedback.defaultVolume
  @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
  @State private var launchAtLoginError: String?
  @State private var showingStartVolume = false
  @State private var showingStopVolume = false
  @State private var showingFailureLog = false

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

  private var polishThresholdOptions: [Int] {
    let presets = [0, 5, 10, 15, 20, 30]
    if presets.contains(polishThreshold) { return presets }
    return (presets + [polishThreshold]).sorted()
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
            Picker("", selection: $selectedMicrophone) {
              Text("系统默认").tag("")
              ForEach(Capture.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
          }
          Divider().padding(.leading, 16)
          SettingsRow("豆包识别模式") {
            Picker("", selection: $accuracyFirst) {
              Text("速度优先（流式 + 二遍顺滑）").tag(false)
              Text("准确率优先（非流式多语种）").tag(true)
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
              Text("录音时静音系统音频")
              InfoPopoverButton(
                "开始听写时临时静音电脑外放（如音乐或视频），避免背景人声干扰识别，结束时自动恢复原状态。",
                title: "录音时静音系统音频"
              )
            }
          } control: {
            Toggle("", isOn: $muteSystemAudio)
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

        SettingsCard("听写润色") {
          SettingsRow {
            HStack(spacing: 5) {
              Text("启用 AI 润色")
              InfoPopoverButton(
                "关闭后，语音听写将跳过大模型润色，直接输出语音识别结果（已开启豆包语义顺滑与二遍识别），实现松手即上屏。翻译和快速问答不受影响。",
                title: "启用 AI 润色"
              )
            }
          } control: {
            Toggle("", isOn: $llmPolishEnabled)
              .labelsHidden()
              .toggleStyle(.switch)
          }
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("短句跳过润色")
              InfoPopoverButton(
                "字数不含标点和空格。短句直接输入转写原文，选“关闭”则全部润色。翻译和快速问答不受影响。",
                title: "短句跳过润色"
              )
            }
          } control: {
            Picker("", selection: $polishThreshold) {
              ForEach(polishThresholdOptions, id: \.self) { count in
                Text(count == 0 ? "关闭" : "少于 \(count) 字").tag(count)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .disabled(!llmPolishEnabled)
          }
          .opacity(llmPolishEnabled ? 1 : 0.45)
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("中英文自动加空格")
              InfoPopoverButton(
                "在紧邻的中文与英文/数字之间自动插入空格（例如“在GitHub上”→“在 GitHub 上”），本地零延迟处理，不会改动标点。",
                title: "中英文自动加空格"
              )
            }
          } control: {
            Toggle("", isOn: $cjkSpacingEnabled)
              .labelsHidden()
              .toggleStyle(.switch)
          }
          Divider().padding(.leading, 16)
          SettingsRow {
            HStack(spacing: 5) {
              Text("聊天/搜索框去尾句号")
              InfoPopoverButton(
                "在微信、飞书、Slack、Raycast、Spotlight 或任意应用的搜索框中，自动去掉单句末尾多余的“。”，多句段落及问号/感叹号不受影响。",
                title: "聊天/搜索框去尾句号"
              )
            }
          } control: {
            Toggle("", isOn: $trimTrailingPeriod)
              .labelsHidden()
              .toggleStyle(.switch)
          }
        }

        RecordingSettings()

        SoftwareUpdateCard()

        SettingsCard {
          HStack(spacing: 5) {
            Text("故障日志")
            InfoPopoverButton(
              "记录语音转写或文本润色失败时的诊断信息。",
              title: "故障日志"
            )
          }
        } content: {
          SettingsRow("诊断信息") {
            Button("查看错误日志") { showingFailureLog = true }
          }
        }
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
  }
}

struct SoftwareUpdateCard: View {
  private let updater = AppUpdater.shared

  var body: some View {
    SettingsCard("软件更新") {
      SettingsRow {
        VStack(alignment: .leading, spacing: 2) {
          Text("当前版本")
          Text(updater.displayVersion)
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
      } control: {
        switch updater.state {
        case .idle, .upToDate, .failed:
          Button("检查更新") {
            updater.checkForUpdates()
          }
        case .checking:
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在检查…")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        case .available(let release):
          Button("下载并安装") {
            updater.install(release)
          }
          .disabled(Voice.shared.active != nil)
          .buttonStyle(.borderedProminent)
          .help("验证通过后会自动重启 VoxKey，请先结束语音输入。")
        case .installing(let status):
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(status)
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        }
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
        Divider().padding(.leading, 16)
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text("发现新版本 V\(release.version.raw)")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(Color.accentColor)
            Spacer(minLength: 8)
            Link("查看更新说明", destination: release.htmlURL)
              .font(.footnote)
          }
          if !release.notes.isEmpty {
            Text(release.notes)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(4)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

      case .idle, .checking, .installing:
        EmptyView()
      }
    }
  }
}

struct AISettingsView: View {
  private enum EditingTarget: Identifiable {
    case speech(UUID)
    case text(UUID)
    case quickAsk(UUID)

    var id: UUID {
      switch self {
      case .speech(let id), .text(let id), .quickAsk(let id): id
      }
    }
  }

  @State private var settings: AIServiceSettings
  @State private var storageWarning: String?
  @State private var editingTarget: EditingTarget?
  @State private var hoveredID: UUID?

  init() {
    do {
      _settings = State(initialValue: try AIServiceStore.load())
      _storageWarning = State(initialValue: AIServiceStore.migrationWarning)
    } catch {
      _settings = State(initialValue: .defaults)
      _storageWarning = State(initialValue: "无法读取本地模型服务配置：\(error.localizedDescription)")
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 26) {
        if let storageWarning {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text(storageWarning)
              .font(.callout)
              .foregroundStyle(.primary)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          .background(
            Color.orange.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
          )
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.75)
          )
        }

        // 第一块：语音转写
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "语音转写", count: settings.speechServices.count) {
            Menu {
              ForEach(SpeechServiceProvider.allCases) { provider in
                Button {
                  let added = settings.addSpeechService(provider)
                  editingTarget = .speech(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.speechServices.enumerated()), id: \.element.id) { index, service in
              let isSelected = settings.selectedSpeechServiceID == service.id
              let isConfigured =
                !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.name.isEmpty ? service.provider.title : service.name,
                subtitle: speechSubtitle(for: service),
                statusBadge: isConfigured ? nil : "未配置",
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedSpeechServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .speech(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedSpeechServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .speech(service.id)
                }
                if settings.speechServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeSpeechService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.speechServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("单击切换当前使用的转写服务，双击列表项或点击“配置”设置 API Key 与资源 ID。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }

        // 第二块：文本润色
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "文本润色", count: settings.textServices.count) {
            Menu {
              ForEach(TextModelProvider.allCases) { provider in
                Button {
                  let added = settings.addTextService(provider)
                  editingTarget = .text(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.textServices.enumerated()), id: \.element.id) { index, service in
              let isSelected = settings.selectedTextServiceID == service.id
              let isConfigured =
                !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.name.isEmpty ? service.provider.title : service.name,
                subtitle: textSubtitle(for: service),
                statusBadge: isConfigured ? nil : "未配置",
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedTextServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .text(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedTextServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .text(service.id)
                }
                if settings.textServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeTextService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.textServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("听写技能和翻译使用当前启用的文本润色服务。双击列表项可修改 API Key 与模型名称。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }

        // 第三块：快速问答
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "快速问答", count: settings.quickAskServices.count) {
            Menu {
              ForEach(QuickAskProvider.allCases) { provider in
                Button {
                  let added = settings.addQuickAskService(provider)
                  editingTarget = .quickAsk(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.quickAskServices.enumerated()), id: \.element.id) {
              index, service in
              let isSelected = settings.selectedQuickAskServiceID == service.id
              let isConfigured = service.isConfigured

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.displayTitle,
                subtitle: quickAskSubtitle(for: service),
                statusBadge: isConfigured
                  ? nil
                  : (service.provider == .chatGPT
                    ? (service.chatGPTAuth?.isValid == true ? "未选模型" : "未登录")
                    : "未配置"),
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedQuickAskServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .quickAsk(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedQuickAskServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .quickAsk(service.id)
                }
                if settings.quickAskServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeQuickAskService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.quickAskServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("快速问答功能使用此处选定的模型，支持 ChatGPT 订阅登录与 DeepSeek 联网问答。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 20)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    .largeToolbarTitle("模型服务")
    .onChange(of: settings) { saveSettings() }
    .onReceive(NotificationCenter.default.publisher(for: AIServiceStore.didChangeNotification)) {
      _ in
      if let loaded = try? AIServiceStore.load(), loaded != settings {
        settings = loaded
      }
    }
    .sheet(item: $editingTarget) { target in
      switch target {
      case .speech(let id):
        if let binding = speechServiceBinding(for: id) {
          SpeechServiceConfigSheet(
            service: binding,
            canRemove: settings.speechServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeSpeechService(id: id)
            }
          )
        }
      case .text(let id):
        if let binding = textServiceBinding(for: id) {
          TextServiceConfigSheet(
            service: binding,
            canRemove: settings.textServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeTextService(id: id)
            }
          )
        }
      case .quickAsk(let id):
        if let binding = quickAskServiceBinding(for: id) {
          QuickAskServiceConfigSheet(
            service: binding,
            canRemove: settings.quickAskServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeQuickAskService(id: id)
            }
          )
        }
      }
    }
  }

  private func sectionHeader<Accessory: View>(
    title: String,
    count: Int,
    @ViewBuilder accessory: () -> Accessory
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(title)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
      Text("\(count)")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.tertiary)
      Spacer(minLength: 0)
      accessory()
    }
    .padding(.horizontal, 4)
  }

  private func serviceListCard<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(spacing: 0) {
      content()
    }
    .background(
      Color(nsColor: .controlBackgroundColor),
      in: RoundedRectangle(cornerRadius: 12, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .shadow(color: .black.opacity(0.03), radius: 3, y: 1)
  }

  private func speechSubtitle(for service: SpeechService) -> String {
    let resource = service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
    if resource.isEmpty {
      return "\(service.provider.title) · 未填模型资源 ID"
    }
    return "\(service.provider.title) · \(resource)"
  }

  private func textSubtitle(for service: TextModelService) -> String {
    let model = service.model.trimmingCharacters(in: .whitespacesAndNewlines)
    if model.isEmpty {
      return "\(service.provider.title) · 未填模型名称"
    }
    return "\(service.provider.title) · \(model)"
  }

  private func quickAskSubtitle(for service: QuickAskService) -> String {
    let modelText = service.displayModelName
    switch service.provider {
    case .chatGPT:
      if let auth = service.chatGPTAuth, auth.isValid {
        let searchText = service.enableWebSearch ? "联网搜索已开启" : "联网搜索已关闭"
        return "\(modelText) · \(auth.accountSummary) · \(searchText)"
      }
      return "需登录 ChatGPT 订阅账号"
    case .deepSeek:
      let searchText = service.enableWebSearch ? "联网搜索已开启" : "联网搜索已关闭"
      return "\(service.provider.title) · \(modelText) · \(searchText)"
    }
  }

  private func speechServiceBinding(for id: UUID) -> Binding<SpeechService>? {
    guard settings.speechServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.speechServices.first { $0.id == id } ?? SpeechService(id: id)
      },
      set: { updated in
        if let index = settings.speechServices.firstIndex(where: { $0.id == id }) {
          settings.speechServices[index] = updated
        }
      }
    )
  }

  private func textServiceBinding(for id: UUID) -> Binding<TextModelService>? {
    guard settings.textServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.textServices.first { $0.id == id } ?? TextModelService(id: id)
      },
      set: { updated in
        if let index = settings.textServices.firstIndex(where: { $0.id == id }) {
          settings.textServices[index] = updated
        }
      }
    )
  }

  private func quickAskServiceBinding(for id: UUID) -> Binding<QuickAskService>? {
    guard settings.quickAskServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.quickAskServices.first { $0.id == id } ?? QuickAskService(id: id)
      },
      set: { updated in
        if let index = settings.quickAskServices.firstIndex(where: { $0.id == id }) {
          settings.quickAskServices[index] = updated
        }
      }
    )
  }

  private func saveSettings() {
    do {
      try AIServiceStore.save(settings)
      storageWarning = nil
    } catch {
      storageWarning = "本地配置保存失败：\(error.localizedDescription)"
    }
  }
}

private struct ProviderIconBadge: View {
  let assetName: String
  var size: CGFloat = 36

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        .fill(Color(nsColor: .textBackgroundColor))
      Image(assetName)
        .resizable()
        .interpolation(.high)
        .scaledToFit()
        .padding(size * 0.17)
    }
    .frame(width: size, height: size)
    .overlay(
      RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
  }
}

private struct ServiceListRow: View {
  let iconAssetName: String
  let title: String
  let subtitle: String
  let statusBadge: String?
  let isSelected: Bool
  let isConfigured: Bool
  let isHovered: Bool
  let onSelect: () -> Void
  let onConfigure: () -> Void

  var body: some View {
    HStack(spacing: 14) {
      ProviderIconBadge(assetName: iconAssetName, size: 36)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if isSelected && isConfigured {
            Text("当前使用")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(Color.accentColor)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                Color.accentColor.opacity(0.12),
                in: Capsule()
              )
          } else if let statusBadge {
            Text(statusBadge)
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.orange)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                Color.orange.opacity(0.12),
                in: Capsule()
              )
          }
        }

        Text(subtitle)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 12)

      HStack(spacing: 10) {
        if !isConfigured {
          Button("配置") {
            onConfigure()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .buttonBorderShape(.capsule)
        } else if isHovered {
          Button {
            onConfigure()
          } label: {
            Label("设置", systemImage: "slider.horizontal.3")
              .font(.system(size: 12, weight: .medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .buttonBorderShape(.capsule)
          .transition(.opacity)
        }

        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 18, weight: .medium))
          .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.35))
          .help(isSelected ? "当前已启用" : "单击设为当前服务")
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(isHovered ? Color.primary.opacity(0.04) : Color.clear)
    .contentShape(Rectangle())
    .onTapGesture(count: 2) {
      onConfigure()
    }
    .onTapGesture(count: 1) {
      onSelect()
    }
    .animation(.easeOut(duration: 0.14), value: isHovered)
  }
}

private struct SpeechServiceConfigSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var service: SpeechService
  let canRemove: Bool
  let onRemove: () -> Void

  @State private var isValidating = false
  @State private var validationMessage: String?

  private var canValidate: Bool {
    !isValidating
      && !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        ProviderIconBadge(assetName: service.provider.iconAssetName, size: 40)
        VStack(alignment: .leading, spacing: 2) {
          Text(service.name.isEmpty ? service.provider.title : service.name)
            .font(.headline)
          Text("语音转写 · \(service.provider.title)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 20)
      .padding(.top, 18)
      .padding(.bottom, 12)

      Divider()

      Form {
        Section {
          TextField("服务名称", text: $service.name)
          LabeledContent("服务商", value: service.provider.title)
          SecureField("API Key", text: $service.apiKey)
            .textContentType(.password)
          TextField("模型资源 ID", text: $service.resourceID)
            .autocorrectionDisabled()
        } footer: {
          Text(
            "豆包 API Key 使用火山引擎账号凭证，资源 ID 可在火山引擎控制台查看。验证会发送约 2 秒的内置中文样音并消耗少量识别额度。密钥保存在 VoxKey 的本地配置文件中；识别时会发送给所选服务商。"
          )
        }

        if let validationMessage {
          Section {
            Label(
              validationMessage,
              systemImage: validationMessage.hasPrefix("识别成功")
                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(validationMessage.hasPrefix("识别成功") ? .green : .orange)
            .font(.callout)
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack(spacing: 10) {
        Button {
          Task { await validate() }
        } label: {
          if isValidating {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text("验证中…")
            }
          } else {
            Text("验证连接")
          }
        }
        .disabled(!canValidate)

        if canRemove {
          Button("移除服务", role: .destructive) {
            onRemove()
          }
        }

        Spacer(minLength: 0)

        Button("完成") {
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
    }
    .frame(width: 480, height: 390)
  }

  @MainActor
  private func validate() async {
    isValidating = true
    validationMessage = nil
    defer { isValidating = false }
    do {
      validationMessage =
        "识别成功 · " + (try await service.provider.makeAdapter().validate(service: service))
    } catch {
      validationMessage = error.localizedDescription
    }
  }
}

private struct TextServiceConfigSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var service: TextModelService
  let canRemove: Bool
  let onRemove: () -> Void

  @State private var isValidating = false
  @State private var validationMessage: String?

  private var canValidate: Bool {
    !isValidating
      && !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        ProviderIconBadge(assetName: service.provider.iconAssetName, size: 40)
        VStack(alignment: .leading, spacing: 2) {
          Text(service.name.isEmpty ? service.provider.title : service.name)
            .font(.headline)
          Text("文本润色 · \(service.provider.title)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 20)
      .padding(.top, 18)
      .padding(.bottom, 12)

      Divider()

      Form {
        Section {
          TextField("服务名称", text: $service.name)
          LabeledContent("服务商", value: service.provider.title)
          SecureField("API Key", text: $service.apiKey)
            .textContentType(.password)
          TextField("模型名称", text: $service.model)
            .autocorrectionDisabled()
        } footer: {
          Text("听写技能和翻译使用这里选定的服务。模型默认为 deepseek-flash，可按服务商提供的模型名称修改。连接验证会发送一条简短请求并消耗少量额度。")
        }

        if let validationMessage {
          Section {
            Label(
              validationMessage,
              systemImage: validationMessage.hasPrefix("连接成功")
                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(validationMessage.hasPrefix("连接成功") ? .green : .orange)
            .font(.callout)
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack(spacing: 10) {
        Button {
          Task { await validate() }
        } label: {
          if isValidating {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text("验证中…")
            }
          } else {
            Text("验证连接")
          }
        }
        .disabled(!canValidate)

        if canRemove {
          Button("移除服务", role: .destructive) {
            onRemove()
          }
        }

        Spacer(minLength: 0)

        Button("完成") {
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
    }
    .frame(width: 480, height: 380)
  }

  @MainActor
  private func validate() async {
    isValidating = true
    validationMessage = nil
    defer { isValidating = false }
    do {
      validationMessage = try await service.provider.makeAdapter().validate(service: service)
    } catch {
      validationMessage = error.localizedDescription
    }
  }
}

private struct QuickAskServiceConfigSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var service: QuickAskService
  let canRemove: Bool
  let onRemove: () -> Void

  @State private var isValidating = false
  @State private var validationMessage: String?
  @State private var isSigningIn = false
  @State private var authError: String?
  @State private var signInTask: Task<Void, Never>?
  @State private var isLoadingModels = false
  @State private var modelsError: String?

  private var canValidate: Bool {
    !isValidating && !isSigningIn && !isLoadingModels && service.isConfigured
  }

  private var selectedModelDescription: String? {
    service.availableModels.first(where: { $0.slug == service.model })?.description
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        ProviderIconBadge(assetName: service.provider.iconAssetName, size: 40)
        VStack(alignment: .leading, spacing: 2) {
          Text(service.displayTitle)
            .font(.headline)
          Text("快速问答 · \(service.provider.title)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 20)
      .padding(.top, 18)
      .padding(.bottom, 12)

      Divider()

      Form {
        if service.provider == .chatGPT {
          Section("ChatGPT 订阅账号") {
            if let auth = service.chatGPTAuth, auth.isValid {
              HStack(spacing: 10) {
                Label(auth.accountSummary, systemImage: "checkmark.circle.fill")
                  .foregroundStyle(.green)
                  .font(.callout)
                Spacer(minLength: 8)
                Button("重新登录") {
                  startSignIn()
                }
                .disabled(isSigningIn)
                Button("退出登录", role: .destructive) {
                  service.chatGPTAuth = nil
                  service.availableModels = []
                  service.model = ""
                  validationMessage = nil
                  authError = nil
                  modelsError = nil
                }
                .disabled(isSigningIn)
              }
            } else {
              HStack(spacing: 10) {
                if isSigningIn {
                  ProgressView().controlSize(.small)
                  Text("正在浏览器中等待授权…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                  Spacer(minLength: 8)
                  Button("取消") {
                    signInTask?.cancel()
                    signInTask = nil
                    isSigningIn = false
                  }
                } else {
                  Text("尚未登录 ChatGPT 订阅账号")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                  Spacer(minLength: 8)
                  Button("登录 ChatGPT 订阅") {
                    startSignIn()
                  }
                  .buttonStyle(.borderedProminent)
                }
              }
            }

            if let authError {
              Label(authError, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.callout)
            }
          }
        }

        Section {
          TextField("服务名称", text: $service.name)
          LabeledContent("服务商", value: service.provider.title)

          if service.provider == .chatGPT {
            chatGPTModelRow
            Toggle("启用联网搜索", isOn: $service.enableWebSearch)
            if let description = selectedModelDescription, !description.isEmpty {
              Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let modelsError {
              Label(modelsError, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
            }
          } else {
            SecureField("API Key", text: $service.apiKey)
              .textContentType(.password)

            HStack(spacing: 8) {
              TextField("模型名称", text: $service.model)
                .autocorrectionDisabled()
              Menu {
                ForEach(service.provider.presetModels, id: \.self) { preset in
                  Button(preset) {
                    service.model = preset
                  }
                }
              } label: {
                Image(systemName: "chevron.up.chevron.down")
                  .font(.caption)
              }
              .menuStyle(.borderlessButton)
              .fixedSize()
              .help("选择常用模型")
            }

            Toggle("启用联网搜索", isOn: $service.enableWebSearch)
          }
        } footer: {
          if service.provider == .chatGPT {
            Text("模型列表直接从当前登录的 ChatGPT 订阅服务端动态获取，点击右侧刷新按钮可随时拉取最新可用模型。")
          } else {
            Text("DeepSeek 联网问答默认使用 deepseek-v4-pro 并开启服务端联网搜索（deepseek_web_search），与文本润色所用的 deepseek-flash 相互独立。")
          }
        }

        if let validationMessage {
          Section {
            Label(
              validationMessage,
              systemImage: validationMessage.hasPrefix("连接成功")
                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(validationMessage.hasPrefix("连接成功") ? .green : .orange)
            .font(.callout)
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack(spacing: 10) {
        Button {
          Task { await validate() }
        } label: {
          if isValidating {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text("验证中…")
            }
          } else {
            Text("验证连接")
          }
        }
        .disabled(!canValidate)

        if canRemove {
          Button("移除服务", role: .destructive) {
            signInTask?.cancel()
            onRemove()
          }
        }

        Spacer(minLength: 0)

        Button("完成") {
          signInTask?.cancel()
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
    }
    .frame(width: 520, height: service.provider == .chatGPT ? 490 : 410)
    .task {
      if service.provider == .chatGPT, service.chatGPTAuth?.isValid == true {
        await refreshChatGPTModels()
      }
    }
    .onDisappear {
      signInTask?.cancel()
    }
  }

  @ViewBuilder
  private var chatGPTModelRow: some View {
    if service.chatGPTAuth?.isValid != true {
      LabeledContent("模型") {
        Text("登录后自动获取")
          .foregroundStyle(.secondary)
      }
    } else if isLoadingModels && service.availableModels.isEmpty {
      LabeledContent("模型") {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("正在获取可用模型…")
            .foregroundStyle(.secondary)
        }
      }
    } else if !service.availableModels.isEmpty {
      HStack(spacing: 8) {
        Picker("模型", selection: $service.model) {
          if !service.model.isEmpty
            && !service.availableModels.contains(where: { $0.slug == service.model })
          {
            Text(service.model).tag(service.model)
          }
          ForEach(service.availableModels) { option in
            Text(option.pickerTitle).tag(option.slug)
          }
        }
        .pickerStyle(.menu)

        Button {
          Task { await refreshChatGPTModels() }
        } label: {
          if isLoadingModels {
            ProgressView().controlSize(.small)
          } else {
            Image(systemName: "arrow.clockwise")
          }
        }
        .buttonStyle(.borderless)
        .disabled(isLoadingModels)
        .help("从 ChatGPT 服务端刷新模型列表")
      }
    } else {
      HStack(spacing: 8) {
        LabeledContent("模型") {
          Text("未能获取模型列表")
            .foregroundStyle(.secondary)
        }
        Button("重新获取") {
          Task { await refreshChatGPTModels() }
        }
        .controlSize(.small)
        .disabled(isLoadingModels)
      }
    }
  }

  @MainActor
  private func startSignIn() {
    signInTask?.cancel()
    authError = nil
    validationMessage = nil
    modelsError = nil
    isSigningIn = true
    signInTask = Task {
      defer {
        isSigningIn = false
        signInTask = nil
      }
      do {
        let session = try await ChatGPTAuthService.signIn()
        service.chatGPTAuth = session
        await refreshChatGPTModels()
      } catch is CancellationError {
        // 用户主动取消登录，无需提示错误
      } catch {
        authError = error.localizedDescription
      }
    }
  }

  @MainActor
  private func refreshChatGPTModels() async {
    guard service.provider == .chatGPT, service.chatGPTAuth?.isValid == true else { return }
    isLoadingModels = true
    modelsError = nil
    defer { isLoadingModels = false }
    do {
      let models = try await ChatGPTQuickAskProviderAdapter.fetchModels(service: service)
      service.availableModels = models
      if service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !models.contains(where: { $0.slug == service.model })
      {
        service.model = models.first?.slug ?? ""
      }
    } catch is CancellationError {
      // ignore
    } catch {
      modelsError = error.localizedDescription
    }
  }

  @MainActor
  private func validate() async {
    isValidating = true
    validationMessage = nil
    defer { isValidating = false }
    do {
      validationMessage = try await service.provider.makeAdapter().validate(service: service)
    } catch {
      validationMessage = error.localizedDescription
    }
  }
}

private struct FailureLogView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var contents = FailureLog.read()

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("错误日志").font(.title2)
      TextEditor(text: .constant(contents))
        .font(.system(.body, design: .monospaced))
        .frame(minWidth: 620, minHeight: 360)
      HStack {
        Button("刷新") { contents = FailureLog.read() }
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
