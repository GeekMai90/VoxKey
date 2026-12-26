import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers
import VoxKeyKit

/// 语音指令右侧滑出编辑抽屉：采用草稿模式，取消不改动已保存配置，保存前执行全字段校验。
struct VoiceCommandInspectorDrawer: View {
  let isNew: Bool
  let existingCommands: [VoiceCommand]
  let installedApps: [InstalledAppInfo]
  let onSave: (VoiceCommand) -> Void
  let onTest: (VoiceCommand) -> Void
  let onDelete: (() -> Void)?
  let onClose: () -> Void

  @State private var draft: VoiceCommand
  @State private var newTriggerText = ""
  @State private var pickingIcon = false
  @State private var showingAppPicker = false
  @State private var showingBrowserPicker = false
  @State private var showingTargetAppPicker = false
  @State private var showingShortcutPicker = false
  @State private var isRecordingKeystroke = false
  @State private var keystrokeMonitor: Any?
  @State private var policyResetNotice: String?
  @State private var validationIssues: [VoiceCommandConfigIssue] = []
  @State private var showStructuredParams = false

  private let availableSymbols: [String] = [
    "command", "magnifyingglass", "globe", "app.badge", "folder", "square.stack.3d.up",
    "applescript", "terminal", "keyboard", "text.cursor", "bolt.fill", "sparkles",
    "speaker.wave.2", "lightbulb", "doc.text", "paperplane", "calendar", "bell",
    "bookmark", "gearshape", "play.circle", "wand.and.stars", "music.note", "camera",
  ]

  init(
    initialDraft: VoiceCommand,
    isNew: Bool,
    existingCommands: [VoiceCommand],
    installedApps: [InstalledAppInfo],
    onSave: @escaping (VoiceCommand) -> Void,
    onTest: @escaping (VoiceCommand) -> Void,
    onDelete: (() -> Void)?,
    onClose: @escaping () -> Void
  ) {
    self.isNew = isNew
    self.existingCommands = existingCommands
    self.installedApps = installedApps
    self.onSave = onSave
    self.onTest = onTest
    self.onDelete = onDelete
    self.onClose = onClose
    _draft = State(initialValue: initialDraft)
    _validationIssues = State(initialValue:
      VoiceCommandConfigValidator.triggerConflicts(initialDraft, against: existingCommands))
    _showStructuredParams = State(initialValue: !initialDraft.parameters.isEmpty)
  }

  private func addTriggerWord() {
    let cleaned = newTriggerText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return }
    if !draft.triggers.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) {
      draft.triggers.append(cleaned)
    }
    newTriggerText = ""
  }

  private func handleActionTypeChange(to newType: VoiceCommandActionType) {
    let previousDefaultSymbol = draft.actionType.symbol
    draft.actionType = newType
    if draft.symbol == previousDefaultSymbol || draft.symbol.isEmpty {
      draft.symbol = newType.symbol
    }
    draft.matchMode = newType.defaultMatchMode
    let recommended = draft.effectiveDefaultConfirmationPolicy
    if !draft.confirmationPolicyCustomized || draft.confirmationPolicy != recommended {
      draft.confirmationPolicy = recommended
      draft.confirmationPolicyCustomized = false
      policyResetNotice = "已按「\(newType.title)」推荐策略设为「\(recommended.title)」，请核对"
    }
  }

  private func handleURLTemplateChange(_ newValue: String) {
    let isScheme = draft.actionConfig.openURL.isURLScheme
    let recommended = VoiceCommandActionType.openURL.defaultConfirmationPolicy(isURLScheme: isScheme)
    if !draft.confirmationPolicyCustomized && draft.confirmationPolicy != recommended {
      draft.confirmationPolicy = recommended
      policyResetNotice =
        isScheme
        ? "检测到 URL Scheme，已将默认确认策略更新为「\(recommended.title)」"
        : "已按普通网页设为「\(recommended.title)」"
    }
  }

  private func refreshConflicts() {
    validationIssues.removeAll { $0.field == "triggers" }
    validationIssues += VoiceCommandConfigValidator.triggerConflicts(draft, against: existingCommands)
  }

  private func attemptSave() {
    stopKeystrokeRecording()
    if !newTriggerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      addTriggerWord()
    }
    let issues = VoiceCommandConfigValidator.validate(draft, against: existingCommands)
    validationIssues = issues
    guard issues.isEmpty else { return }
    onSave(draft)
  }

  private func pickFileOrFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "选择"
    if panel.runModal() == .OK, let url = panel.url {
      var isDir: ObjCBool = false
      FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
      draft.actionConfig.openPath.path = url.path
      draft.actionConfig.openPath.displayName = url.lastPathComponent
      draft.actionConfig.openPath.isDirectory = isDir.boolValue
    }
  }

  private func pickScriptFile(forAppleScript: Bool) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.prompt = "选择脚本"
    if panel.runModal() == .OK, let url = panel.url {
      let modDate =
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
      if forAppleScript {
        draft.actionConfig.runAppleScript.scriptFilePath = url.path
        draft.actionConfig.runAppleScript.scriptFileModifiedAt = modDate
      } else {
        draft.actionConfig.runShellScript.scriptFilePath = url.path
        draft.actionConfig.runShellScript.scriptFileModifiedAt = modDate
      }
    }
  }

  private func startKeystrokeRecording() {
    stopKeystrokeRecording()
    isRecordingKeystroke = true
    keystrokeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      let code = Int(event.keyCode)
      if code == kVK_Escape {
        stopKeystrokeRecording()
        return nil
      }
      var mods: [KeystrokeModifier] = []
      if event.modifierFlags.contains(.control) { mods.append(.control) }
      if event.modifierFlags.contains(.option) { mods.append(.option) }
      if event.modifierFlags.contains(.shift) { mods.append(.shift) }
      if event.modifierFlags.contains(.command) { mods.append(.command) }

      let keyName = Self.displayKeyName(for: code, fallback: event.charactersIgnoringModifiers)
      let modPrefix = mods.map(\.symbol).joined()
      draft.actionConfig.simulateKeystroke.keyCode = code
      draft.actionConfig.simulateKeystroke.modifiers = mods
      draft.actionConfig.simulateKeystroke.keyDisplay = modPrefix + keyName
      stopKeystrokeRecording()
      return nil
    }
  }

  private func stopKeystrokeRecording() {
    isRecordingKeystroke = false
    if let keystrokeMonitor {
      NSEvent.removeMonitor(keystrokeMonitor)
      self.keystrokeMonitor = nil
    }
  }

  private static func displayKeyName(for keyCode: Int, fallback: String?) -> String {
    let table: [Int: String] = [
      36: "↩", 48: "⇥", 49: "空格", 51: "⌫", 53: "Esc",
      115: "↖", 119: "↘", 123: "←", 124: "→", 125: "↓", 126: "↑",
      122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
      98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]
    if let hit = table[keyCode] { return hit }
    if let fallback, !fallback.isEmpty {
      return fallback.uppercased()
    }
    return "Key\(keyCode)"
  }

  private func issues(for field: String) -> [VoiceCommandConfigIssue] {
    validationIssues.filter { $0.field == field }
  }

  var body: some View {
    VStack(spacing: 0) {
      // Header
      HStack(spacing: 10) {
        Button {
          pickingIcon.toggle()
        } label: {
          ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(Color.orange.opacity(0.14))
              .frame(width: 32, height: 32)
            Image(systemName: draft.symbol)
              .font(.system(size: 14, weight: .semibold))
              .foregroundStyle(.orange)
          }
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
          )
        }
        .buttonStyle(.plain)
        .help("点击更换图标")
        .popover(isPresented: $pickingIcon, arrowEdge: .bottom) {
          iconPicker
        }

        TextField("指令名称（例如：谷歌搜索）", text: $draft.name)
          .textFieldStyle(.plain)
          .font(.system(size: 15.5, weight: .bold))

        Spacer(minLength: 8)

        Button {
          stopKeystrokeRecording()
          onClose()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 26)
            .background(Color.primary.opacity(0.07), in: Circle())
        }
        .buttonStyle(.plain)
        .help("取消并关闭")
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 14)

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          if !validationIssues.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
              ForEach(validationIssues) { issue in
                HStack(spacing: 6) {
                  Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 11))
                  Text(issue.message)
                    .font(.caption)
                }
                .foregroundStyle(.red)
              }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            .overlay(
              RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.red.opacity(0.25), lineWidth: 0.75)
            )
          }

          // 1. 基本信息
          inspectorSection("基本信息") {
            inspectorRow("动作类型") {
              Picker(
                "",
                selection: Binding(
                  get: { draft.actionType },
                  set: { handleActionTypeChange(to: $0) }
                )
              ) {
                ForEach(VoiceCommandActionType.allCases) { type in
                  Label(type.title, systemImage: type.symbol).tag(type)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .frame(maxWidth: 210, alignment: .trailing)
            }
            Divider().padding(.leading, 14)
            inspectorRow("启用指令") {
              Toggle("", isOn: $draft.enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
          }

          // 2. 触发方式
          inspectorSection("触发方式") {
            VStack(alignment: .leading, spacing: 8) {
              HStack(spacing: 6) {
                TextField("输入触发词（如：谷歌、帮我搜一下）", text: $newTriggerText)
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
                  .onSubmit { addTriggerWord() }
                Button("添加") { addTriggerWord() }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                  .disabled(newTriggerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
              }

              if !draft.triggers.isEmpty {
                FlowChipsView(items: draft.triggers) { word in
                  HStack(spacing: 5) {
                    Text(word)
                      .font(.system(size: 11.5, weight: .medium))
                      .lineLimit(1)
                    Button {
                      draft.triggers.removeAll { $0 == word }
                    } label: {
                      Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                  }
                  .fixedSize()
                  .padding(.horizontal, 9)
                  .padding(.vertical, 4)
                  .background(Color.primary.opacity(0.07), in: Capsule())
                }
              }
            }
            .padding(14)

            Divider().padding(.leading, 14)
            inspectorRow("匹配方式") {
              Picker("", selection: $draft.matchMode) {
                ForEach(VoiceCommandMatchMode.allCases) { mode in
                  Text(mode.title).tag(mode)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .frame(maxWidth: 210, alignment: .trailing)
            }

            Divider().padding(.leading, 14)
            inspectorRow {
              HStack(spacing: 5) {
                Text("AI 智能匹配")
                InfoPopoverButton(
                  "开启后，本地触发词未命中时 AI 可根据你的口述意图选择此指令；关闭后仅通过上方触发词本地触发。",
                  title: "AI 智能匹配"
                )
              }
            } control: {
              Toggle("", isOn: $draft.aiMatchingEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if draft.aiMatchingEnabled {
              Divider().padding(.leading, 14)
              VStack(alignment: .leading, spacing: 6) {
                Text("AI 匹配说明（可选）")
                  .font(.system(size: 12))
                  .foregroundStyle(.secondary)
                TextField(
                  "留空时自动根据名称、触发词与动作类型判断用途",
                  text: $draft.aiDescription,
                  axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .lineLimit(2...4)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 10)
            }
          }

          // 3. 执行动作（按动作类型动态展示）
          actionConfigSection

          // 3.5 结构化参数（高级可选，普通用户无需碰 JSON）
          if draft.actionType.supportsStructuredParameters {
            structuredParametersSection
          }

          // 4. 确认与结果
          inspectorSection("确认与结果") {
            inspectorRow {
              HStack(spacing: 5) {
                Text("执行前确认")
                InfoPopoverButton(
                  "可逐条设置确认策略。脚本、快捷指令、快捷键、路径、文字输入和 URL Scheme 只接受原文触发词，AI 选择这些操作时始终需要确认。仅由 AI 提取参数仍视为本地命中。",
                  title: "执行前确认策略"
                )
              }
            } control: {
              Picker(
                "",
                selection: Binding(
                  get: { draft.confirmationPolicy },
                  set: { newVal in
                    draft.confirmationPolicy = newVal
                    draft.confirmationPolicyCustomized = true
                    policyResetNotice = nil
                  }
                )
              ) {
                ForEach(VoiceCommandConfirmationPolicy.allCases) { policy in
                  Text(policy.title).tag(policy)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .frame(maxWidth: 205, alignment: .trailing)
            }

            if let policyResetNotice {
              Divider().padding(.leading, 14)
              HStack(spacing: 6) {
                Image(systemName: "info.circle.fill")
                  .font(.system(size: 11))
                  .foregroundStyle(.orange)
                Text(policyResetNotice)
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 14)
              .padding(.vertical, 8)
            }

            if draft.actionType.supportsOutputBehavior {
              Divider().padding(.leading, 14)
              inspectorRow("结果去向") {
                Picker("", selection: outputBehaviorBinding) {
                  ForEach(VoiceCommandOutputBehavior.allCases) { behavior in
                    Text(behavior.title).tag(behavior)
                  }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
              }
            }
          }
        }
        .padding(18)
      }

      Divider()

      if let warning = VoiceCommandStore.shared.storageWarning {
        Text(warning).font(.caption).foregroundStyle(.orange).padding(.horizontal)
      }

      // Footer
      HStack(spacing: 8) {
        if let onDelete {
          Button("删除", role: .destructive) {
            stopKeystrokeRecording()
            onDelete()
          }
          .buttonStyle(.bordered)
          .controlSize(.regular)
        }

        Button {
          stopKeystrokeRecording()
          onTest(draft)
        } label: {
          Label("测试", systemImage: "play.circle")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)

        Spacer(minLength: 0)

        Button("取消") {
          stopKeystrokeRecording()
          onClose()
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)

        Button("保存") {
          attemptSave()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 12)
    }
    .frame(width: 448)
    .frame(maxHeight: .infinity)
    .background(Color(nsColor: .windowBackgroundColor))
    .overlay(alignment: .leading) {
      Rectangle()
        .fill(Color.primary.opacity(0.09))
        .frame(width: 0.75)
    }
    .shadow(color: .black.opacity(0.14), radius: 18, x: -4, y: 0)
    .onChange(of: draft.triggers) { refreshConflicts() }
    .onChange(of: draft.enabled) { refreshConflicts() }
    .onChange(of: draft.matchMode) { refreshConflicts() }
    .onDisappear {
      stopKeystrokeRecording()
    }
  }

  private var outputBehaviorBinding: Binding<VoiceCommandOutputBehavior> {
    Binding(
      get: {
        switch draft.actionType {
        case .runShortcut: draft.actionConfig.runShortcut.outputBehavior
        case .runAppleScript: draft.actionConfig.runAppleScript.outputBehavior
        case .runShellScript: draft.actionConfig.runShellScript.outputBehavior
        default: .statusOnly
        }
      },
      set: { newVal in
        switch draft.actionType {
        case .runShortcut: draft.actionConfig.runShortcut.outputBehavior = newVal
        case .runAppleScript: draft.actionConfig.runAppleScript.outputBehavior = newVal
        case .runShellScript: draft.actionConfig.runShellScript.outputBehavior = newVal
        default: break
        }
      }
    )
  }

  // MARK: - Dynamic Action Config Section (A1-A8)

  @ViewBuilder
  private var actionConfigSection: some View {
    inspectorSection("执行动作 · \(draft.actionType.title)") {
      switch draft.actionType {
      case .builtIn:
        builtInConfigView
      case .openURL:
        openURLConfigView
      case .openApp:
        openAppConfigView
      case .openPath:
        openPathConfigView
      case .runShortcut:
        runShortcutConfigView
      case .runAppleScript:
        runAppleScriptConfigView
      case .runShellScript:
        runShellScriptConfigView
      case .simulateKeystroke:
        simulateKeystrokeConfigView
      case .insertText:
        insertTextConfigView
      }
    }
  }

  private var builtInConfigView: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Text("内置能力")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          Spacer()
          Picker("", selection: $draft.actionConfig.builtIn.kind) {
            ForEach(BuiltInActionKind.allCases) { kind in
              Text(kind.title).tag(kind)
            }
          }
          .labelsHidden()
          .pickerStyle(.menu)
          .controlSize(.small)
        }

        if draft.actionConfig.builtIn.kind == .saveToGetNote {
          VStack(alignment: .leading, spacing: 5) {
            HStack {
              Text("API Key（Authorization）")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
              Spacer()
              Button("查看官方文档") {
                if let url = URL(string: "https://doc.biji.com/docs/WOxgwObNNiyMHWk1dl0cJqSxnEd") {
                  NSWorkspace.shared.open(url)
                }
              }
              .buttonStyle(.link)
              .font(.system(size: 11))
            }
            SecureField("gk_live_...", text: $draft.actionConfig.builtIn.apiKey)
              .textFieldStyle(.roundedBorder)
              .controlSize(.small)
          }

          VStack(alignment: .leading, spacing: 5) {
            Text("Client ID（X-Client-ID）")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
            TextField("cli_...", text: $draft.actionConfig.builtIn.clientID)
              .textFieldStyle(.roundedBorder)
              .controlSize(.small)
          }

          VStack(alignment: .leading, spacing: 5) {
            Text("默认标签（选填，逗号分隔）")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
            TextField(
              "例如：语音笔记, 灵感",
              text: Binding(
                get: { draft.actionConfig.builtIn.defaultTags.joined(separator: ", ") },
                set: { raw in
                  draft.actionConfig.builtIn.defaultTags = raw
                    .split { $0 == "," || $0 == "，" || $0 == "、" }
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                }
              )
            )
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
          }
        }

        VStack(alignment: .leading, spacing: 5) {
          Text(draft.actionConfig.builtIn.kind.targetFieldLabel)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          TextField(
            draft.actionConfig.builtIn.kind.targetPlaceholder,
            text: $draft.actionConfig.builtIn.targetName
          )
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
        }

        if draft.actionConfig.builtIn.kind != .saveToGetNote {
          Toggle("复杂时间使用 AI 辅助解析", isOn: $draft.actionConfig.builtIn.assistSchedule)
          Text("仅在本地无法确定时间时将这条事项交给指令模型。AI 解析结果须确认后才写入。")
            .font(.caption).foregroundStyle(.secondary)
        }

        if draft.actionConfig.builtIn.kind == .addCalendarEvent {
          HStack {
            Text("默认行程时长")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
            Spacer()
            Picker("", selection: $draft.actionConfig.builtIn.defaultDurationMinutes) {
              Text("30 分钟").tag(30)
              Text("1 小时").tag(60)
              Text("1.5 小时").tag(90)
              Text("2 小时").tag(120)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
          }

          HStack {
            Text("日程提醒")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
            Spacer()
            Picker(
              "",
              selection: Binding<Int>(
                get: { draft.actionConfig.builtIn.alertLeadMinutes ?? -1 },
                set: { draft.actionConfig.builtIn.alertLeadMinutes = $0 < 0 ? nil : $0 }
              )
            ) {
              Text("不提醒").tag(-1)
              Text("准时提醒").tag(0)
              Text("提前 15 分钟").tag(15)
              Text("提前 30 分钟").tag(30)
              Text("提前 1 小时").tag(60)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
          }
        }

        Text(
          draft.actionConfig.builtIn.kind == .saveToGetNote
            ? "内置直连得到大脑 OpenAPI（POST /open/api/v1/resource/note/save）：自动提取简洁标题并将语音正文保存为纯文本笔记，凭据仅保存在本机 0600 配置文件中。"
            : "内置原生 EventKit 实现：自动解析语音中的日期与时间（如“下午 4:30”“明天上午 10 点半”“10 分钟后”“下周三下午两点”），自动设置提醒闹钟/起止时间并清理标题，无需脚本。"
        )
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      .padding(14)
    }
  }

  private var openURLConfigView: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("网址模板 / URL Scheme")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          Spacer()
          if draft.actionConfig.openURL.isURLScheme {
            Text("URL Scheme")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.orange)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.orange.opacity(0.14), in: Capsule())
          }
        }
        TextField(
          "https://www.google.com/search?q={{content}}",
          text: $draft.actionConfig.openURL.urlTemplate
        )
        .textFieldStyle(.roundedBorder)
        .controlSize(.small)
        .onChange(of: draft.actionConfig.openURL.urlTemplate) { _, newValue in
          handleURLTemplateChange(newValue)
        }

        VariableChipBar(parameters: draft.parameters) { token in
          draft.actionConfig.openURL.urlTemplate += token
        }
      }
      .padding(14)

      Divider().padding(.leading, 14)
      inspectorRow("打开方式") {
        Button {
          showingBrowserPicker.toggle()
        } label: {
          HStack(spacing: 5) {
            Text(
              draft.actionConfig.openURL.browserName.isEmpty
                ? "默认浏览器" : draft.actionConfig.openURL.browserName
            )
            .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
              .font(.system(size: 9))
              .foregroundStyle(.secondary)
          }
          .font(.system(size: 12))
          .padding(.horizontal, 9)
          .padding(.vertical, 4)
          .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingBrowserPicker, arrowEdge: .leading) {
          AppSelectionPopover(
            installedApps: installedApps,
            allowDefaultOption: true,
            defaultOptionTitle: "默认浏览器",
            onSelect: { bundleID, name, _ in
              draft.actionConfig.openURL.browserBundleID = bundleID
              draft.actionConfig.openURL.browserName = name
              showingBrowserPicker = false
            }
          )
        }
      }

      Divider().padding(.leading, 14)
      inspectorRow("要求填写指令内容") {
        Toggle("", isOn: $draft.actionConfig.openURL.requireContent)
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.small)
      }

      if draft.actionConfig.openURL.requireContent {
        Divider().padding(.leading, 14)
        inspectorRow("内容为空时提示") {
          TextField("还缺少搜索内容", text: $draft.actionConfig.openURL.missingContentHint)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .frame(width: 190)
        }
      }
    }
  }

  private var openAppConfigView: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        if !draft.actionConfig.openApp.appPath.isEmpty {
          Image(nsImage: AppIconCache.icon(forFile: draft.actionConfig.openApp.appPath))
            .resizable()
            .frame(width: 28, height: 28)
        } else {
          Image(systemName: "app.dashed")
            .font(.system(size: 20))
            .foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(
            draft.actionConfig.openApp.appName.isEmpty
              ? "尚未选择应用" : draft.actionConfig.openApp.appName
          )
          .font(.system(size: 13, weight: .semibold))
          if !draft.actionConfig.openApp.appPath.isEmpty {
            Text(draft.actionConfig.openApp.appPath)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
        }
        Spacer(minLength: 8)
        Button("选择应用") {
          showingAppPicker.toggle()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .popover(isPresented: $showingAppPicker, arrowEdge: .leading) {
          AppSelectionPopover(
            installedApps: installedApps,
            allowDefaultOption: false,
            defaultOptionTitle: "",
            onSelect: { bundleID, name, path in
              draft.actionConfig.openApp.bundleID = bundleID
              draft.actionConfig.openApp.appName = name
              draft.actionConfig.openApp.appPath = path
              if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft.name = "打开 \(name)"
              }
              showingAppPicker = false
            }
          )
        }
      }
      .padding(14)
    }
  }

  private var openPathConfigView: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: draft.actionConfig.openPath.isDirectory ? "folder.fill" : "doc.fill")
          .font(.system(size: 18))
          .foregroundStyle(.blue)
          .frame(width: 28, height: 28)

        VStack(alignment: .leading, spacing: 2) {
          Text(
            draft.actionConfig.openPath.displayName.isEmpty
              ? "尚未选择文件或文件夹" : draft.actionConfig.openPath.displayName
          )
          .font(.system(size: 13, weight: .semibold))
          if !draft.actionConfig.openPath.path.isEmpty {
            Text(draft.actionConfig.openPath.path)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(2)
              .truncationMode(.middle)
          }
        }

        Spacer(minLength: 8)

        Button("选择目标…") {
          pickFileOrFolder()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
      .padding(14)
    }
  }

  private var runShortcutConfigView: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: "square.stack.3d.up.fill")
          .font(.system(size: 18))
          .foregroundStyle(.indigo)
          .frame(width: 26, height: 26)

        VStack(alignment: .leading, spacing: 2) {
          Text(
            draft.actionConfig.runShortcut.shortcutName.isEmpty
              ? "尚未选择苹果快捷指令" : draft.actionConfig.runShortcut.shortcutName
          )
          .font(.system(size: 13, weight: .semibold))
          if !draft.actionConfig.runShortcut.shortcutIdentifier.isEmpty {
            let folderPrefix =
              draft.actionConfig.runShortcut.folderName.isEmpty
              ? "" : "\(draft.actionConfig.runShortcut.folderName) · "
            Text("\(folderPrefix)ID: \(draft.actionConfig.runShortcut.shortcutIdentifier.prefix(8))…")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
        }

        Spacer(minLength: 8)

        Button("选择快捷指令") {
          showingShortcutPicker.toggle()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .popover(isPresented: $showingShortcutPicker, arrowEdge: .leading) {
          AppleShortcutPickerPopover(
            selectedID: draft.actionConfig.runShortcut.shortcutIdentifier
          ) { item in
            draft.actionConfig.runShortcut.shortcutIdentifier = item.id
            draft.actionConfig.runShortcut.shortcutName = item.name
            draft.actionConfig.runShortcut.folderName = item.folder
            if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
              draft.name = item.name
            }
            showingShortcutPicker = false
          }
        }
      }
      .padding(14)

      Divider().padding(.leading, 14)
      inspectorRow("传入方式") {
        Picker("", selection: $draft.actionConfig.runShortcut.inputMode) {
          ForEach(ShortcutInputMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
        .frame(maxWidth: 190, alignment: .trailing)
      }

      if draft.actionConfig.runShortcut.inputMode == .template {
        Divider().padding(.leading, 14)
        VStack(alignment: .leading, spacing: 8) {
          Text("输入文本模板")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          TextEditor(text: $draft.actionConfig.runShortcut.inputTemplate)
            .font(.system(size: 12.5))
            .frame(height: 76)
            .padding(4)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
              RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            )
          VariableChipBar(parameters: draft.parameters) { token in
            draft.actionConfig.runShortcut.inputTemplate += token
          }
          Toggle("变量为空时省略该行", isOn: $draft.actionConfig.runShortcut.omitEmptyLines)
            .font(.system(size: 12))
            .toggleStyle(.checkbox)
        }
        .padding(14)
      }

      if draft.actionConfig.runShortcut.inputMode == .content
        || draft.actionConfig.runShortcut.inputMode == .template
      {
        Divider().padding(.leading, 14)
        inspectorRow("指令内容不能为空") {
          Toggle("", isOn: $draft.actionConfig.runShortcut.requireContent)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
      }

      if draft.actionConfig.runShortcut.inputMode == .jsonParameters {
        Divider().padding(.leading, 14)
        Text("将自动把下方「结构化参数」打包为一层 JSON 文本传给快捷指令，在快捷指令中用“获取词典”读取字段。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 14)
          .padding(.vertical, 9)
      }

      Divider().padding(.leading, 14)
      inspectorRow("超时时间（秒）") {
        Stepper(
          "\(Int(draft.actionConfig.runShortcut.timeoutSeconds)) 秒",
          value: $draft.actionConfig.runShortcut.timeoutSeconds,
          in: 5...180,
          step: 5
        )
        .controlSize(.small)
      }
    }
  }

  private var runAppleScriptConfigView: some View {
    VStack(spacing: 0) {
      inspectorRow("脚本来源") {
        Picker("", selection: $draft.actionConfig.runAppleScript.sourceMode) {
          ForEach(ScriptSourceMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .frame(width: 210)
      }

      Divider().padding(.leading, 14)

      if draft.actionConfig.runAppleScript.sourceMode == .inline {
        VStack(alignment: .leading, spacing: 6) {
          Text("AppleScript 源码（动态数据通过 on run argv 传入，禁止拼接源码）")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          TextEditor(text: $draft.actionConfig.runAppleScript.scriptBody)
            .font(.system(size: 12, design: .monospaced))
            .frame(height: 112)
            .padding(4)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
              RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            )
        }
        .padding(14)
      } else {
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text(
              draft.actionConfig.runAppleScript.scriptFilePath.isEmpty
                ? "尚未选择脚本文件"
                : URL(fileURLWithPath: draft.actionConfig.runAppleScript.scriptFilePath)
                  .lastPathComponent
            )
            .font(.system(size: 13, weight: .semibold))
            if !draft.actionConfig.runAppleScript.scriptFilePath.isEmpty {
              Text(draft.actionConfig.runAppleScript.scriptFilePath)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
          }
          Spacer(minLength: 8)
          Button("选择文件…") { pickScriptFile(forAppleScript: true) }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(14)
      }

      Divider().padding(.leading, 14)
      ScriptArgumentsEditor(
        title: "顺序参数（传入 item 1, item 2…）",
        arguments: $draft.actionConfig.runAppleScript.arguments,
        parameters: draft.parameters
      )

      Divider().padding(.leading, 14)
      inspectorRow("超时时间（秒）") {
        Stepper(
          "\(Int(draft.actionConfig.runAppleScript.timeoutSeconds)) 秒",
          value: $draft.actionConfig.runAppleScript.timeoutSeconds,
          in: 3...180,
          step: 5
        )
        .controlSize(.small)
      }
    }
  }

  private var runShellScriptConfigView: some View {
    VStack(spacing: 0) {
      inspectorRow("解释器") {
        Picker("", selection: $draft.actionConfig.runShellScript.interpreter) {
          ForEach(ShellInterpreter.allCases) { sh in
            Text(sh.title).tag(sh)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
        .fixedSize()
      }

      Divider().padding(.leading, 14)
      inspectorRow("脚本来源") {
        Picker("", selection: $draft.actionConfig.runShellScript.sourceMode) {
          ForEach(ScriptSourceMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .frame(width: 210)
      }

      Divider().padding(.leading, 14)

      if draft.actionConfig.runShellScript.sourceMode == .inline {
        VStack(alignment: .leading, spacing: 6) {
          Text("Shell 脚本内容（参数通过 $1, $2… 或标准输入传入，源码与数据严格隔离）")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          TextEditor(text: $draft.actionConfig.runShellScript.scriptBody)
            .font(.system(size: 12, design: .monospaced))
            .frame(height: 112)
            .padding(4)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
              RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            )
        }
        .padding(14)
      } else {
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text(
              draft.actionConfig.runShellScript.scriptFilePath.isEmpty
                ? "尚未选择脚本文件"
                : URL(fileURLWithPath: draft.actionConfig.runShellScript.scriptFilePath)
                  .lastPathComponent
            )
            .font(.system(size: 13, weight: .semibold))
            if !draft.actionConfig.runShellScript.scriptFilePath.isEmpty {
              Text(draft.actionConfig.runShellScript.scriptFilePath)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
          }
          Spacer(minLength: 8)
          Button("选择文件…") { pickScriptFile(forAppleScript: false) }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(14)
      }

      Divider().padding(.leading, 14)
      ScriptArgumentsEditor(
        title: "顺序参数（传入 $1, $2…）",
        arguments: $draft.actionConfig.runShellScript.arguments,
        parameters: draft.parameters
      )

      Divider().padding(.leading, 14)
      VStack(alignment: .leading, spacing: 6) {
        Text("标准输入模板（可选，留空不传入 stdin）")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
        TextField("例如：{{content}}", text: $draft.actionConfig.runShellScript.stdinTemplate)
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
        VariableChipBar(parameters: draft.parameters) { token in
          draft.actionConfig.runShellScript.stdinTemplate += token
        }
      }
      .padding(14)

      Divider().padding(.leading, 14)
      inspectorRow("超时时间（秒）") {
        Stepper(
          "\(Int(draft.actionConfig.runShellScript.timeoutSeconds)) 秒",
          value: $draft.actionConfig.runShellScript.timeoutSeconds,
          in: 3...180,
          step: 5
        )
        .controlSize(.small)
      }
    }
  }

  private var simulateKeystrokeConfigView: some View {
    VStack(spacing: 0) {
      inspectorRow("模拟按键") {
        HStack(spacing: 6) {
          Button {
            if isRecordingKeystroke {
              stopKeystrokeRecording()
            } else {
              startKeystrokeRecording()
            }
          } label: {
            let label =
              isRecordingKeystroke
              ? "按下组合键… (Esc 取消)"
              : (draft.actionConfig.simulateKeystroke.keyDisplay.isEmpty
                ? "录制快捷键" : draft.actionConfig.simulateKeystroke.normalizedShortcutString)
            Text(label)
              .font(.system(size: 12, weight: .semibold))
              .padding(.horizontal, 10)
              .padding(.vertical, 5)
              .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                  .fill(
                    isRecordingKeystroke
                      ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08))
              )
              .foregroundStyle(isRecordingKeystroke ? Color.accentColor : Color.primary)
          }
          .buttonStyle(.plain)

          if !draft.actionConfig.simulateKeystroke.keyDisplay.isEmpty {
            Button {
              draft.actionConfig.simulateKeystroke.keyDisplay = ""
              draft.actionConfig.simulateKeystroke.keyCode = -1
              draft.actionConfig.simulateKeystroke.modifiers = []
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
          }
        }
      }

      Divider().padding(.leading, 14)
      inspectorRow("限定目标应用（可选）") {
        Button {
          showingTargetAppPicker.toggle()
        } label: {
          HStack(spacing: 5) {
            Text(
              draft.actionConfig.simulateKeystroke.targetAppName.isEmpty
                ? "不限（当前前台应用）" : draft.actionConfig.simulateKeystroke.targetAppName
            )
            .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
              .font(.system(size: 9))
              .foregroundStyle(.secondary)
          }
          .font(.system(size: 12))
          .padding(.horizontal, 9)
          .padding(.vertical, 4)
          .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingTargetAppPicker, arrowEdge: .leading) {
          AppSelectionPopover(
            installedApps: installedApps,
            allowDefaultOption: true,
            defaultOptionTitle: "不限（当前前台应用）",
            onSelect: { bundleID, name, _ in
              draft.actionConfig.simulateKeystroke.targetAppBundleID = bundleID
              draft.actionConfig.simulateKeystroke.targetAppName = name
              showingTargetAppPicker = false
            }
          )
        }
      }
    }
  }

  private var insertTextConfigView: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("输入文本模板（保留原格式，不经 AI 润色或自动发送）")
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)

      TextEditor(text: $draft.actionConfig.insertText.textTemplate)
        .font(.system(size: 13))
        .frame(height: 92)
        .padding(4)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
          RoundedRectangle(cornerRadius: 7)
            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
        )

      VariableChipBar(parameters: draft.parameters) { token in
        draft.actionConfig.insertText.textTemplate += token
      }

      let samplePreview = VoiceCommandTemplateRenderer.render(
        template: draft.actionConfig.insertText.textTemplate,
        context: VoiceCommandRuntimeContext(
          transcript: "示例转写",
          triggerWord: draft.cleanedTriggers.first ?? "触发词",
          content: "示例内容",
          selectedText: "选中文本",
          clipboard: "剪贴板文本",
          appName: "备忘录",
          windowTitle: "工作笔记",
          browserURL: "https://example.com"
        )
      )
      if !samplePreview.isEmpty {
        VStack(alignment: .leading, spacing: 3) {
          Text("渲染示例预览")
            .font(.caption2)
            .foregroundStyle(.tertiary)
          Text(samplePreview)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(4)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
      }
    }
    .padding(14)
  }

  // MARK: - Structured Parameters Section

  private var structuredParametersSection: some View {
    inspectorSection {
      HStack(spacing: 6) {
        Text("结构化参数（可选）")
        InfoPopoverButton(
          "可定义命名参数（支持文本、整数、小数、布尔及数值范围），按需由 AI 提取后传给脚本、快捷指令 JSON 或模板。",
          title: "结构化参数"
        )
        Spacer()
        Button {
          showStructuredParams = true
          draft.parameters.append(
            VoiceCommandParameter(
              name: "param\(draft.parameters.count + 1)",
              label: "参数 \(draft.parameters.count + 1)",
              type: .text,
              required: true,
              source: .aiExtract
            )
          )
        } label: {
          Label("添加参数", systemImage: "plus")
            .font(.system(size: 11.5, weight: .medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
      }
    } content: {
      if draft.parameters.isEmpty {
        Text("基础指令可直接使用「指令内容」与动态变量，需要拆分多个字段或校验数值范围时再添加参数。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(14)
      } else {
        VStack(spacing: 0) {
          ForEach($draft.parameters) { $param in
            VStack(alignment: .leading, spacing: 8) {
              HStack(spacing: 8) {
                TextField("字段名 (如 volume)", text: $param.name)
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
                TextField("显示名 (如 音量)", text: $param.label)
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
                Button {
                  draft.parameters.removeAll { $0.id == param.id }
                } label: {
                  Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
              }

              HStack(spacing: 8) {
                Picker("类型", selection: $param.type) {
                  ForEach(VoiceCommandParameterType.allCases) { t in
                    Text(t.title).tag(t)
                  }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)

                Picker("来源", selection: $param.source) {
                  ForEach(VoiceCommandParameterSource.allCases) { src in
                    Text(src.title).tag(src)
                  }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)

                Toggle("必填", isOn: $param.required)
                  .toggleStyle(.checkbox)
                  .font(.caption)
              }

              if param.source == .fixed {
                TextField("固定值", text: $param.fixedValue)
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
              } else if param.source == .variable {
                Picker("来源变量", selection: $param.variable) {
                  ForEach(VoiceCommandVariable.allCases) { v in
                    Text(v.displayTitle).tag(v)
                  }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
              } else if param.source == .aiExtract {
                TextField("给 AI 的提取说明（可选）", text: $param.description)
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
              }

              if param.type == .integer || param.type == .number {
                HStack(spacing: 8) {
                  Text("范围")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                  TextField(
                    "最小值",
                    value: $param.minValue,
                    format: .number
                  )
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
                  .frame(width: 80)
                  Text("至")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                  TextField(
                    "最大值",
                    value: $param.maxValue,
                    format: .number
                  )
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
                  .frame(width: 80)
                }
              }
            }
            .padding(12)

            if param.id != draft.parameters.last?.id {
              Divider().padding(.leading, 12)
            }
          }
        }
      }
    }
  }

  // MARK: - Helpers

  private func inspectorSection<Header: View, Content: View>(
    @ViewBuilder header: () -> Header,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      header()
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 2)

      VStack(spacing: 0) {
        content()
      }
      .background(
        Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 11, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
      )
      .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
  }

  private func inspectorSection<Content: View>(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    inspectorSection(header: { Text(title) }, content: content)
  }

  private func inspectorRow<Label: View, Control: View>(
    @ViewBuilder label: () -> Label,
    @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(spacing: 10) {
      label()
        .font(.system(size: 13))
        .foregroundStyle(.primary)
      Spacer(minLength: 8)
      control()
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private func inspectorRow<Control: View>(
    _ title: String,
    @ViewBuilder control: () -> Control
  ) -> some View {
    inspectorRow(label: { Text(title) }, control: control)
  }

  private var iconPicker: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("选择图标")
        .font(.headline)
      LazyVGrid(
        columns: Array(repeating: GridItem(.fixed(34), spacing: 8), count: 6),
        spacing: 8
      ) {
        ForEach(availableSymbols, id: \.self) { symbol in
          let isSelected = draft.symbol == symbol
          Button {
            draft.symbol = symbol
            pickingIcon = false
          } label: {
            Image(systemName: symbol)
              .font(.system(size: 14, weight: .semibold))
              .frame(width: 34, height: 34)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(isSelected ? Color.orange : Color.primary.opacity(0.06))
              )
              .foregroundStyle(isSelected ? .white : .primary)
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(14)
  }
}

// MARK: - Reusable Components

private struct VariableChipBar: View {
  let parameters: [VoiceCommandParameter]
  let onInsert: (String) -> Void

  private let primaryVars: [VoiceCommandVariable] = [
    .content, .selectedText, .clipboard, .browserURL, .appName, .windowTitle, .currentDate,
    .currentTime, .transcript,
  ]

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text("点击插入变量")
        .font(.caption2)
        .foregroundStyle(.tertiary)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 5) {
          ForEach(primaryVars) { variable in
            Button {
              onInsert(variable.placeholder)
            } label: {
              Text(variable.displayTitle)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.accentColor.opacity(0.11), in: Capsule())
                .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
          }

          ForEach(parameters.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }) { p in
            Button {
              onInsert(p.placeholder)
            } label: {
              Text("参数:\(p.displayName)")
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.orange.opacity(0.14), in: Capsule())
                .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
  }
}

private struct ScriptArgumentsEditor: View {
  let title: String
  @Binding var arguments: [VoiceCommandArgumentItem]
  let parameters: [VoiceCommandParameter]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(title)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          arguments.append(
            VoiceCommandArgumentItem(
              label: "参数 \(arguments.count + 1)",
              kind: .content
            )
          )
        } label: {
          Label("添加参数", systemImage: "plus")
            .font(.system(size: 11))
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
      }

      if arguments.isEmpty {
        Text("未添加额外参数（脚本无参数运行）。")
          .font(.caption)
          .foregroundStyle(.tertiary)
      } else {
        ForEach(Array($arguments.enumerated()), id: \.element.id) { idx, $item in
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
              Text("#\(idx + 1)")
                .font(.caption.monospacedDigit().bold())
                .foregroundStyle(.secondary)
              TextField("说明（可选）", text: $item.label)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
              Picker("", selection: $item.kind) {
                ForEach(VoiceCommandArgumentKind.allCases) { k in
                  Text(k.title).tag(k)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .frame(width: 96)

              Button {
                arguments.removeAll { $0.id == item.id }
              } label: {
                Image(systemName: "minus.circle.fill")
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
            }

            switch item.kind {
            case .content:
              EmptyView()
            case .variable:
              Picker("选择变量", selection: $item.variable) {
                ForEach(VoiceCommandVariable.allCases) { v in
                  Text(v.displayTitle).tag(v)
                }
              }
              .pickerStyle(.menu)
              .controlSize(.small)
            case .parameter:
              if parameters.isEmpty {
                TextField("输入结构化参数名", text: $item.value)
                  .textFieldStyle(.roundedBorder)
                  .controlSize(.small)
              } else {
                Picker("参数字段", selection: $item.value) {
                  Text("请选择").tag("")
                  ForEach(parameters) { p in
                    Text("\(p.displayName) (\(p.name))").tag(p.name)
                  }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
              }
            case .fixed:
              TextField("固定参数值", text: $item.value)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            case .template:
              TextField("参数模板（可含 {{content}} 等变量）", text: $item.value)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            }
          }
          .padding(8)
          .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        }
      }
    }
    .padding(14)
  }
}

private struct AppSelectionPopover: View {
  let installedApps: [InstalledAppInfo]
  let allowDefaultOption: Bool
  let defaultOptionTitle: String
  let onSelect: (String, String, String) -> Void

  @State private var query = ""

  private var filtered: [InstalledAppInfo] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return installedApps }
    return installedApps.filter {
      $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q)
    }
  }

  var body: some View {
    VStack(spacing: 8) {
      TextField("搜索已安装应用…", text: $query)
        .textFieldStyle(.roundedBorder)
        .controlSize(.small)

      ScrollView {
        LazyVStack(alignment: .leading, spacing: 2) {
          if allowDefaultOption {
            Button {
              onSelect("", "", "")
            } label: {
              HStack {
                Image(systemName: "sparkles")
                  .frame(width: 18)
                Text(defaultOptionTitle)
                Spacer()
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 6)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider()
          }

          ForEach(filtered) { app in
            Button {
              onSelect(app.id, app.name, app.path)
            } label: {
              HStack(spacing: 8) {
                Image(nsImage: AppIconCache.icon(forFile: app.path))
                  .resizable()
                  .frame(width: 18, height: 18)
                Text(app.name)
                  .font(.system(size: 12.5))
                  .lineLimit(1)
                Spacer(minLength: 0)
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 5)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }
      .frame(height: 240)

      Divider()
      Button("从访达选择其他 .app…") {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
          let bundle = Bundle(url: url)
          let id = bundle?.bundleIdentifier ?? ""
          let name = url.deletingPathExtension().lastPathComponent
          onSelect(id, name, url.path)
        }
      }
      .buttonStyle(.link)
      .font(.caption)
    }
    .padding(12)
    .frame(width: 280)
  }
}

private struct AppleShortcutPickerPopover: View {
  let selectedID: String
  let onSelect: (ShortcutItem) -> Void

  @State private var catalog: ShortcutsCatalogSnapshot?
  @State private var loading = true
  @State private var errorMessage: String?
  @State private var searchText = ""
  @State private var selectedFolder = ""

  private var filteredItems: [ShortcutItem] {
    guard let items = catalog?.items else { return [] }
    return items.filter { item in
      let folderOK = selectedFolder.isEmpty || item.folder == selectedFolder
      let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
      let queryOK = q.isEmpty || item.name.localizedCaseInsensitiveContains(q)
      return folderOK && queryOK
    }
  }

  private func load(force: Bool) {
    loading = true
    errorMessage = nil
    Task {
      do {
        let snap = try await ShortcutsBridge.fetchCatalog(forceRefresh: force)
        catalog = snap
        loading = false
      } catch {
        errorMessage = error.localizedDescription
        loading = false
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        TextField("搜索本机快捷指令…", text: $searchText)
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
        Button {
          load(force: true)
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help("刷新本机快捷指令列表")
      }

      if let folders = catalog?.folders, !folders.isEmpty {
        Picker("文件夹", selection: $selectedFolder) {
          Text("全部文件夹").tag("")
          ForEach(folders, id: \.self) { folder in
            Text(folder).tag(folder)
          }
        }
        .pickerStyle(.menu)
        .controlSize(.small)
      }

      if loading {
        HStack {
          Spacer()
          ProgressView("正在读取本机快捷指令…")
            .controlSize(.small)
          Spacer()
        }
        .frame(height: 200)
      } else if let errorMessage {
        VStack(spacing: 8) {
          Text(errorMessage)
            .font(.caption)
            .foregroundStyle(.orange)
            .multilineTextAlignment(.center)
          Button("重试") { load(force: true) }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
      } else if filteredItems.isEmpty {
        Text("没有找到符合条件的快捷指令")
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 160)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(filteredItems) { item in
              Button {
                onSelect(item)
              } label: {
                HStack(spacing: 8) {
                  Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 12))
                    .foregroundStyle(.indigo)
                  VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                      .font(.system(size: 12.5, weight: .medium))
                      .lineLimit(1)
                    if !item.folder.isEmpty {
                      Text(item.folder)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }
                  }
                  Spacer(minLength: 0)
                  if item.id == selectedID {
                    Image(systemName: "checkmark")
                      .font(.system(size: 11, weight: .semibold))
                      .foregroundStyle(Color.accentColor)
                  }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            }
          }
        }
        .frame(height: 230)
      }
    }
    .padding(12)
    .frame(width: 310)
    .onAppear { load(force: false) }
  }
}

private struct WrappingFlowLayout: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let maxWidth = proposal.width ?? .infinity
    var x: CGFloat = 0
    var y: CGFloat = 0
    var rowHeight: CGFloat = 0

    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if x > 0 && x + size.width > maxWidth {
        x = 0
        y += rowHeight + spacing
        rowHeight = 0
      }
      x += size.width + spacing
      rowHeight = max(rowHeight, size.height)
    }
    return CGSize(width: proposal.width ?? x, height: y + rowHeight)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    var x = bounds.minX
    var y = bounds.minY
    var rowHeight: CGFloat = 0

    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if x > bounds.minX && x + size.width > bounds.maxX {
        x = bounds.minX
        y += rowHeight + spacing
        rowHeight = 0
      }
      subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
      x += size.width + spacing
      rowHeight = max(rowHeight, size.height)
    }
  }
}

private struct FlowChipsView<Item: Hashable, Content: View>: View {
  let items: [Item]
  let content: (Item) -> Content

  var body: some View {
    WrappingFlowLayout(spacing: 6) {
      ForEach(items, id: \.self) { item in
        content(item)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
