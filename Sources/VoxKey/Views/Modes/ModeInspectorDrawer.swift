import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Right Slide-Over Inspector Drawer

struct ModeInspectorDrawer: View {
  @Binding var mode: DictationMode
  let allModes: [DictationMode]
  let promptLibrary: PromptLibraryModel
  let services: AIServiceSettings
  let installedApps: [InstalledAppInfo]
  let onAssignApps: ([String]) -> Void
  let onAddURL: (String) -> Void
  let onAddTriggerWord: (String) -> Void
  let onEditPrompt: (PromptItem) -> Void
  let onCreatePrompt: () -> Void
  let onDelete: () -> Void
  let onClose: () -> Void

  let hot = HotKeys.shared
  @State private var pickingIcon = false
  @State private var showingTriggerPicker = false

  private let availableSymbols: [String] = [
    "waveform", "sparkles", "wand.and.stars", "brain", "lightbulb", "bolt",
    "chevron.left.forwardslash.chevron.right", "terminal", "cpu", "curlybraces",
    "bubble.left", "envelope", "doc.text", "pencil.line", "note.text", "quote.bubble",
    "briefcase", "calendar", "checklist", "chart.bar", "folder", "tray.full",
    "globe", "book", "mic", "magnifyingglass", "star", "app",
  ]

  private var polishThresholdOptions: [Int] {
    let presets = [0, 5, 10, 15, 20, 30]
    if presets.contains(mode.shortDictationThreshold) { return presets }
    return (presets + [mode.shortDictationThreshold]).sorted()
  }

  private var shortcutSlot: ShortcutSlot {
    .mode(mode.id)
  }

  private var defaultSpeechLabel: String {
    if let active = services.activeSpeechService {
      let name = active.name.isEmpty ? active.provider.title : active.name
      return "跟随默认（\(name)）"
    }
    return "跟随默认"
  }

  private var defaultTextLabel: String {
    if let active = services.activeTextService {
      let model = active.model.trimmingCharacters(in: .whitespacesAndNewlines)
      let suffix = model.isEmpty ? active.name : model
      return "跟随默认（\(suffix)）"
    }
    return "跟随默认"
  }

  private func appName(_ id: String) -> String {
    if id == "com.openai.codex" { return "Codex" }
    if let found = installedApps.first(where: { $0.id == id }) {
      return found.name
    }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?
      .deletingPathExtension().lastPathComponent ?? id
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
              .fill(Color.accentColor.opacity(0.14))
              .frame(width: 32, height: 32)
            Image(systemName: mode.symbol)
              .font(.system(size: 14, weight: .semibold))
              .foregroundStyle(Color.accentColor)
          }
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
          )
        }
        .buttonStyle(.plain)
        .help("点击更换图标")
        .popover(isPresented: $pickingIcon, arrowEdge: .bottom) {
          iconPicker
        }

        TextField("模式名称", text: $mode.name)
          .textFieldStyle(.plain)
          .font(.system(size: 16, weight: .bold))

        Spacer(minLength: 8)

        Button {
          onClose()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 26)
            .background(Color.primary.opacity(0.07), in: Circle())
        }
        .buttonStyle(.plain)
        .help("关闭")
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 14)

      Divider()

      // Scrollable sections
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          // 1. 触发条件
          inspectorSection {
            HStack(spacing: 5) {
              Text("触发条件")
              InfoPopoverButton(
                "自定义模式可按应用、浏览器网站 URL 或语音开头触发词自动生效；也可绑定专属快捷键直接触发该模式。",
                title: "触发条件"
              )
              Spacer(minLength: 0)
              if !mode.isDefault {
                Button {
                  showingTriggerPicker.toggle()
                } label: {
                  Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 24, height: 24)
                    .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("添加应用、网站或语音触发词")
                .popover(isPresented: $showingTriggerPicker, arrowEdge: .leading) {
                  TriggerPickerPopover(
                    mode: mode,
                    allModes: allModes,
                    installedApps: installedApps,
                    onAssignApps: onAssignApps,
                    onAddURL: onAddURL,
                    onAddTriggerWord: onAddTriggerWord,
                    onDismiss: { showingTriggerPicker = false }
                  )
                }
              }
            }
          } content: {
            if mode.isDefault {
              HStack(spacing: 8) {
                Image(systemName: "circle.dashed")
                  .foregroundStyle(.secondary)
                Text("无自动触发条件（未命中其他模式时使用）")
                  .font(.system(size: 12.5))
                  .foregroundStyle(.secondary)
                Spacer(minLength: 0)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 11)
            } else if !mode.hasAutoTriggers {
              Button {
                showingTriggerPicker = true
              } label: {
                HStack(spacing: 8) {
                  Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
                  Text("无自动触发条件，点击右上角 + 添加")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                  Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            } else {
              VStack(spacing: 0) {
                ForEach(mode.apps, id: \.self) { bundleID in
                  triggerItemRow(
                    icon: {
                      if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                        Image(nsImage: AppIconCache.icon(forFile: url.path))
                          .resizable()
                          .frame(width: 18, height: 18)
                      } else {
                        Image(systemName: "app")
                          .font(.system(size: 13))
                          .foregroundStyle(.secondary)
                      }
                    },
                    title: appName(bundleID),
                    subtitle: "应用",
                    onRemove: {
                      mode.apps.removeAll { $0 == bundleID }
                    }
                  )
                  Divider().padding(.leading, 40)
                }

                ForEach(mode.urls, id: \.self) { url in
                  triggerItemRow(
                    icon: {
                      Image(systemName: "globe")
                        .font(.system(size: 13))
                        .foregroundStyle(.blue)
                        .frame(width: 18, height: 18)
                    },
                    title: url,
                    subtitle: "网站",
                    onRemove: {
                      mode.urls.removeAll { $0 == url }
                    }
                  )
                  Divider().padding(.leading, 40)
                }

                ForEach(mode.triggerWords, id: \.self) { word in
                  triggerItemRow(
                    icon: {
                      Image(systemName: "text.bubble")
                        .font(.system(size: 13))
                        .foregroundStyle(.purple)
                        .frame(width: 18, height: 18)
                    },
                    title: "“\(word)”",
                    subtitle: "触发词",
                    onRemove: {
                      mode.triggerWords.removeAll { $0 == word }
                    }
                  )
                  Divider().padding(.leading, 40)
                }
              }
            }

            if mode.isDefault || !mode.hasAutoTriggers {
              Divider().padding(.leading, 14)
            }

            // 专属快捷键行
            inspectorRow {
              HStack(spacing: 5) {
                Text("快捷键")
                InfoPopoverButton(
                  "为此模式设置专属听写快捷键，按下后直接以该模式录音并处理。",
                  title: "模式快捷键"
                )
              }
            } control: {
              let isEditing = hot.editing == shortcutSlot
              let currentKey = hot.key(for: shortcutSlot)

              HStack(spacing: 6) {
                if currentKey != nil {
                  Picker(
                    "",
                    selection: Binding(
                      get: { mode.shortcutTriggerMode },
                      set: { newVal in
                        mode.shortcutTriggerMode = newVal
                        hot.setMode(newVal, for: shortcutSlot)
                      }
                    )
                  ) {
                    ForEach(TriggerMode.allCases) { item in
                      Text(item.title).tag(item)
                    }
                  }
                  .labelsHidden()
                  .pickerStyle(.menu)
                  .controlSize(.small)
                  .fixedSize()
                }

                Button {
                  if isEditing {
                    hot.cancel()
                  } else {
                    hot.record(shortcutSlot)
                  }
                } label: {
                  Text(isEditing ? "按下组合键…" : currentKey ?? "录制")
                    .font(.system(size: 12, weight: currentKey != nil && !isEditing ? .semibold : .regular))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                      RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                          isEditing
                            ? Color.accentColor.opacity(0.18)
                            : (currentKey != nil
                              ? Color.primary.opacity(0.85)
                              : Color.primary.opacity(0.08))
                        )
                    )
                    .foregroundStyle(
                      isEditing
                        ? Color.accentColor
                        : (currentKey != nil ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                    )
                }
                .buttonStyle(.plain)

                if currentKey != nil {
                  Button {
                    hot.set(shortcutSlot, "")
                    mode.shortcut = ""
                  } label: {
                    Image(systemName: "xmark.circle.fill")
                      .foregroundStyle(.secondary)
                  }
                  .buttonStyle(.plain)
                  .help("清除快捷键")
                }
              }
            }

            if !hot.warning.isEmpty {
              Divider().padding(.leading, 14)
              Text(hot.warning)
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
          }

          // 2. 转写
          inspectorSection("转写") {
            inspectorRow("语音服务") {
              Picker("", selection: $mode.speechServiceID) {
                Text(defaultSpeechLabel).tag(UUID?.none)
                ForEach(services.speechServices) { service in
                  Text(service.name.isEmpty ? service.provider.title : service.name)
                    .tag(Optional(service.id))
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .frame(maxWidth: 185, alignment: .trailing)
            }
            Divider().padding(.leading, 14)
            inspectorRow {
              HStack(spacing: 5) {
                Text("语言")
                InfoPopoverButton(
                  "中英文模式默认启用边录边传与二遍顺滑，速度最快且准确率高；多语种模式适合日、韩、欧等外语自动识别。",
                  title: "识别语言"
                )
              }
            } control: {
              Picker("", selection: $mode.speechLanguage) {
                ForEach(SpeechLanguageMode.allCases) { option in
                  Text(option.title).tag(option)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .fixedSize()
            }
            Divider().padding(.leading, 14)
            inspectorRow {
              HStack(spacing: 5) {
                Text("实时预览")
                InfoPopoverButton(
                  "开启后录音时在胶囊上方实时显示识别文字；关闭后保持简洁波形胶囊不跳字，底层仍保持高速识别与二遍顺滑。",
                  title: "实时预览"
                )
              }
            } control: {
              Toggle(
                "",
                isOn: Binding(
                  get: { mode.effectiveLivePreview },
                  set: { mode.livePreviewEnabled = $0 }
                )
              )
              .labelsHidden()
              .toggleStyle(.switch)
              .controlSize(.small)
              .disabled(mode.speechLanguage == .multilingual)
            }
            .opacity(mode.speechLanguage == .multilingual ? 0.5 : 1)
            if mode.speechLanguage == .multilingual {
              Text("多语种自动识别暂不支持实时预览")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
          }

          // 3. AI 润色
          inspectorSection {
            HStack(spacing: 5) {
              Text("AI 润色")
              InfoPopoverButton(
                "关闭后，此模式将跳过大模型润色，直接输出语音识别结果，实现松手即上屏。",
                title: "AI 润色"
              )
            }
          } content: {
            inspectorRow("启用 AI 润色") {
              Toggle("", isOn: $mode.llmPolishEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if mode.llmPolishEnabled {
              Divider().padding(.leading, 14)
              inspectorRow("文本模型") {
                Picker("", selection: $mode.textServiceID) {
                  Text(defaultTextLabel).tag(UUID?.none)
                  ForEach(services.textServices) { service in
                    let label =
                      service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      ? service.name
                      : "\(service.name) · \(service.model)"
                    Text(label).tag(Optional(service.id))
                  }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 185, alignment: .trailing)
              }
              Divider().padding(.leading, 14)
              inspectorRow {
                HStack(spacing: 5) {
                  Text("短句跳过润色")
                  InfoPopoverButton(
                    "字数不含标点和空格。短句直接输入转写原文，选“关闭”则全部润色。",
                    title: "短句跳过润色"
                  )
                }
              } control: {
                Picker("", selection: $mode.shortDictationThreshold) {
                  ForEach(polishThresholdOptions, id: \.self) { count in
                    Text(count == 0 ? "关闭" : "少于 \(count) 字").tag(count)
                  }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
              }
              Divider().padding(.leading, 14)
              inspectorRow {
                HStack(spacing: 5) {
                  Text("智能跳过润色")
                  InfoPopoverButton(
                    "开启后，对无口头禅、无改口、无口吃重复和无排版指令的较短干净语句（32 字以内）直接跳过大模型润色，更快上屏并节省额度。邮件、汇报等结构化改写模式建议关闭。",
                    title: "智能跳过润色"
                  )
                }
              } control: {
                Toggle("", isOn: $mode.smartPolishSkipEnabled)
                  .labelsHidden()
                  .toggleStyle(.switch)
                  .controlSize(.small)
              }
              Divider().padding(.leading, 14)
              inspectorRow {
                HStack(spacing: 5) {
                  Text("防篡改保护")
                  InfoPopoverButton(
                    "自动核对润色前后的数字、金额、百分比、版本号、网址、邮箱、否定词与词典专名；若模型改错关键信息，将自动回退转写原文。翻译或大幅摘要类自定义提示词可按需关闭。",
                    title: "防篡改保护"
                  )
                }
              } control: {
                Toggle("", isOn: $mode.polishGuardEnabled)
                  .labelsHidden()
                  .toggleStyle(.switch)
                  .controlSize(.small)
              }
              Divider().padding(.leading, 14)
              inspectorRow("提示词") {
                let currentPrompt =
                  mode.resolvedPrompt(in: promptLibrary) ?? promptLibrary.defaultPrompt

                HStack(spacing: 6) {
                  Menu {
                    ForEach(promptLibrary.prompts) { item in
                      Button {
                        mode.promptID = item.id
                      } label: {
                        if item.id == currentPrompt.id {
                          Label(item.trimmedTitle, systemImage: "checkmark")
                        } else {
                          Text(item.trimmedTitle)
                        }
                      }
                    }
                    Divider()
                    Button {
                      onCreatePrompt()
                    } label: {
                      Label("新建提示词…", systemImage: "plus")
                    }
                  } label: {
                    HStack(spacing: 5) {
                      Text(currentPrompt.trimmedTitle.isEmpty ? "默认转写" : currentPrompt.trimmedTitle)
                        .lineLimit(1)
                      Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                      Color.primary.opacity(0.06),
                      in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                  }
                  .menuStyle(.borderlessButton)
                  .menuIndicator(.hidden)
                  .fixedSize()

                  Button("编辑") {
                    onEditPrompt(currentPrompt)
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                }
              }
            }
          }

          // 4. 排版与高级
          inspectorSection("高级") {
            inspectorRow {
              HStack(spacing: 5) {
                Text("中英文自动加空格")
                InfoPopoverButton(
                  "在紧邻的中文与英文/数字之间自动插入空格，本地零延迟处理。",
                  title: "中英文自动加空格"
                )
              }
            } control: {
              Toggle("", isOn: $mode.cjkSpacingEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            Divider().padding(.leading, 14)
            inspectorRow {
              HStack(spacing: 5) {
                Text("聊天/搜索框去尾句号")
                InfoPopoverButton(
                  "在微信、飞书、Slack、Raycast、Spotlight 或搜索框中，自动去掉单句末尾多余的“。”。",
                  title: "聊天/搜索框去尾句号"
                )
              }
            } control: {
              Toggle("", isOn: $mode.trimTrailingPeriod)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            Divider().padding(.leading, 14)
            inspectorRow {
              HStack(spacing: 5) {
                Text("自动发送")
                InfoPopoverButton(
                  "文字成功上屏后自动模拟按下回车或 ⌘+回车，适合聊天或 AI 对话场景。",
                  title: "自动发送"
                )
              }
            } control: {
              Picker("", selection: $mode.autoSend) {
                ForEach(AutoSendAction.allCases) { option in
                  Text(option.title).tag(option)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .fixedSize()
            }
          }
        }
        .padding(18)
      }

      Divider()

      // Footer
      HStack {
        if !mode.isDefault {
          Button("删除", role: .destructive) {
            onDelete()
          }
          .buttonStyle(.bordered)
          .controlSize(.regular)
        }
        Spacer(minLength: 0)
        Button("完成") {
          onClose()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 12)
    }
    .frame(width: 396)
    .frame(maxHeight: .infinity)
    .background(Color(nsColor: .windowBackgroundColor))
    .overlay(alignment: .leading) {
      Rectangle()
        .fill(Color.primary.opacity(0.09))
        .frame(width: 0.75)
    }
    .shadow(color: .black.opacity(0.14), radius: 18, x: -4, y: 0)
  }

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

  private func triggerItemRow<Icon: View>(
    @ViewBuilder icon: () -> Icon,
    title: String,
    subtitle: String,
    onRemove: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 10) {
      icon()
      Text(title)
        .font(.system(size: 13))
        .lineLimit(1)
      Spacer(minLength: 6)
      Text(subtitle)
        .font(.caption2)
        .foregroundStyle(.tertiary)
      Button {
        onRemove()
      } label: {
        Image(systemName: "minus.circle.fill")
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("移除")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }

  private var iconPicker: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("选择图标")
        .font(.headline)
      LazyVGrid(
        columns: Array(repeating: GridItem(.fixed(34), spacing: 8), count: 7),
        spacing: 8
      ) {
        ForEach(availableSymbols, id: \.self) { symbol in
          let isSelected = mode.symbol == symbol
          Button {
            mode.symbol = symbol
            pickingIcon = false
          } label: {
            Image(systemName: symbol)
              .font(.system(size: 14, weight: .semibold))
              .frame(width: 34, height: 34)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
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

// MARK: - Searchable Trigger Picker Popover

private struct TriggerPickerPopover: View {
  let mode: DictationMode
  let allModes: [DictationMode]
  let installedApps: [InstalledAppInfo]
  let onAssignApps: ([String]) -> Void
  let onAddURL: (String) -> Void
  let onAddTriggerWord: (String) -> Void
  let onDismiss: () -> Void

  @State private var query = ""

  private let suggestedSites: [(title: String, domain: String)] = [
    ("GitHub", "github.com"),
    ("Notion", "notion.so"),
    ("Gmail", "mail.google.com"),
    ("飞书文档", "feishu.cn"),
    ("ChatGPT", "chatgpt.com"),
    ("X / Twitter", "x.com"),
  ]

  private var trimmedQuery: String {
    query.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var queryLooksLikeURL: Bool {
    let q = trimmedQuery
    return q.contains(".") && !q.contains(" ") && q.count >= 4
  }

  private var filteredApps: [InstalledAppInfo] {
    guard !trimmedQuery.isEmpty else { return installedApps }
    return installedApps.filter {
      $0.name.localizedCaseInsensitiveContains(trimmedQuery)
        || $0.id.localizedCaseInsensitiveContains(trimmedQuery)
    }
  }

  private var filteredSites: [(title: String, domain: String)] {
    guard !trimmedQuery.isEmpty else { return suggestedSites }
    return suggestedSites.filter {
      $0.title.localizedCaseInsensitiveContains(trimmedQuery)
        || $0.domain.localizedCaseInsensitiveContains(trimmedQuery)
    }
  }

  private func ownerModeName(for bundleID: String) -> String? {
    allModes.first(where: { $0.id != mode.id && $0.apps.contains(bundleID) })?.name
  }

  private func pickCustomAppsFromDisk() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.application]
    panel.allowsMultipleSelection = true
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.prompt = "添加"
    guard panel.runModal() == .OK else { return }
    let ids = Set(panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }).sorted()
    if !ids.isEmpty {
      onAssignApps(ids)
      onDismiss()
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(.secondary)
        TextField("搜索 App、网站或输入触发词…", text: $query)
          .textFieldStyle(.plain)
          .font(.system(size: 13))
        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if !trimmedQuery.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
              Text("快速添加")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

              if queryLooksLikeURL {
                let normalized = ModeStoreModel.normalizeURLPattern(trimmedQuery)
                quickAddButton(
                  icon: "globe",
                  iconColor: .blue,
                  title: "添加网站：\(normalized)",
                  alreadyAdded: mode.urls.contains(normalized)
                ) {
                  onAddURL(normalized)
                  query = ""
                }
              }

              quickAddButton(
                icon: "text.bubble",
                iconColor: .purple,
                title: "添加语音触发词：“\(trimmedQuery)”",
                alreadyAdded: mode.triggerWords.contains {
                  $0.caseInsensitiveCompare(trimmedQuery) == .orderedSame
                }
              ) {
                onAddTriggerWord(trimmedQuery)
                query = ""
              }
            }
          }

          if !filteredSites.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
              Text("常用网站")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

              VStack(spacing: 4) {
                ForEach(filteredSites, id: \.domain) { site in
                  let added = mode.urls.contains(site.domain)
                  HStack(spacing: 10) {
                    Image(systemName: "globe")
                      .font(.system(size: 13))
                      .foregroundStyle(.blue)
                      .frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 1) {
                      Text(site.title)
                        .font(.system(size: 13, weight: .medium))
                      Text(site.domain)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if added {
                      Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    } else {
                      Button {
                        onAddURL(site.domain)
                      } label: {
                        Image(systemName: "plus.circle.fill")
                          .foregroundStyle(.secondary)
                      }
                      .buttonStyle(.plain)
                    }
                  }
                  .padding(.horizontal, 10)
                  .padding(.vertical, 6)
                  .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                  )
                }
              }
            }
          }

          VStack(alignment: .leading, spacing: 6) {
            Text("应用")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 4)

            if filteredApps.isEmpty {
              Text("未找到匹配的应用")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
            } else {
              LazyVStack(spacing: 4) {
                ForEach(filteredApps) { app in
                  let isAdded = mode.apps.contains(app.id)
                  let otherOwner = ownerModeName(for: app.id)
                  HStack(spacing: 10) {
                    Image(nsImage: AppIconCache.icon(forFile: app.path))
                      .resizable()
                      .frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 1) {
                      Text(app.name)
                        .font(.system(size: 13))
                        .lineLimit(1)
                      if let otherOwner {
                        Text("已绑定到：\(otherOwner)")
                          .font(.caption2)
                          .foregroundStyle(.orange)
                      }
                    }
                    Spacer()
                    if isAdded {
                      Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    } else {
                      Button {
                        onAssignApps([app.id])
                      } label: {
                        Image(systemName: "plus.circle.fill")
                          .foregroundStyle(.secondary)
                      }
                      .buttonStyle(.plain)
                    }
                  }
                  .padding(.horizontal, 10)
                  .padding(.vertical, 6)
                  .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                  )
                }
              }
            }
          }
        }
        .padding(12)
      }

      Divider()

      HStack {
        Button("浏览其他应用…") {
          pickCustomAppsFromDisk()
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(Color.accentColor)
        Spacer()
        Button("完成") {
          onDismiss()
        }
        .controlSize(.small)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
    }
    .frame(width: 320, height: 430)
  }

  private func quickAddButton(
    icon: String,
    iconColor: Color,
    title: String,
    alreadyAdded: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: icon)
          .foregroundStyle(iconColor)
        Text(title)
          .font(.system(size: 12.5, weight: .medium))
          .lineLimit(1)
        Spacer()
        Image(systemName: alreadyAdded ? "checkmark.circle.fill" : "plus.circle.fill")
          .foregroundStyle(alreadyAdded ? .green : Color.accentColor)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(
        Color.accentColor.opacity(0.08),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
      )
    }
    .buttonStyle(.plain)
    .disabled(alreadyAdded)
  }
}
