import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct InstalledAppInfo: Identifiable, Hashable, Sendable {
  let id: String  // bundleIdentifier
  let name: String
  let path: String
}

private enum InstalledAppScanner {
  static func scan() async -> [InstalledAppInfo] {
    await Task.detached(priority: .userInitiated) {
      let fm = FileManager.default
      let roots = [
        URL(fileURLWithPath: "/Applications"),
        URL(fileURLWithPath: "/System/Applications"),
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
      ]
      var seen: [String: InstalledAppInfo] = [:]
      for root in roots {
        guard
          let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
          )
        else { continue }
        for url in items where url.pathExtension == "app" {
          guard let bundle = Bundle(url: url),
            let bundleID = bundle.bundleIdentifier,
            !bundleID.isEmpty,
            seen[bundleID] == nil
          else { continue }
          let displayName =
            bundleID == "com.openai.codex"
            ? "Codex"
            : ((bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
              ?? (bundle.infoDictionary?["CFBundleDisplayName"] as? String)
              ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String)
              ?? url.deletingPathExtension().lastPathComponent)
          seen[bundleID] = InstalledAppInfo(id: bundleID, name: displayName, path: url.path)
        }
      }
      return seen.values.sorted {
        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    }.value
  }
}

struct ModesView: View {
  @State private var store = ModeStoreModel.load()
  @State private var promptLibrary = PromptLibraryModel.load()
  @State private var services: AIServiceSettings = (try? AIServiceStore.load()) ?? .defaults
  @State private var editingModeID: UUID?
  @State private var hoveredID: UUID?
  @State private var installedApps: [InstalledAppInfo] = []
  @State private var pendingApps: [String] = []
  @State private var pendingTargetModeID: UUID?
  @State private var conflictMessage = ""
  @State private var showingMoveConfirm = false
  @State private var deletingModeID: UUID?
  @State private var promptEditorMode: PromptEditorSheet.Mode?
  @State private var promptEditorTargetModeID: UUID?

  private func openInspector(_ id: UUID) {
    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
      editingModeID = id
    }
  }

  private func closeInspector() {
    HotKeys.shared.cancel()
    withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
      editingModeID = nil
    }
  }

  private func createNewMode() {
    let defaultMode = store.defaultMode
    let newMode = DictationMode(
      name: "新模式",
      symbol: "sparkles",
      isDefault: false,
      enabled: true,
      speechLanguage: defaultMode.speechLanguage,
      livePreviewEnabled: defaultMode.livePreviewEnabled,
      llmPolishEnabled: true,
      promptID: promptLibrary.defaultPrompt.id,
      prompt: defaultMode.prompt,
      shortDictationThreshold: defaultMode.shortDictationThreshold,
      cjkSpacingEnabled: defaultMode.cjkSpacingEnabled,
      trimTrailingPeriod: defaultMode.trimTrailingPeriod
    )
    store.modes.append(newMode)
    openInspector(newMode.id)
  }

  private func speechName(for mode: DictationMode) -> String {
    if let id = mode.speechServiceID,
      let service = services.speechServices.first(where: { $0.id == id })
    {
      return service.name.isEmpty ? service.provider.title : service.name
    }
    if let active = services.activeSpeechService {
      return active.name.isEmpty ? active.provider.title : active.name
    }
    return "未配置语音服务"
  }

  private func polishSummary(for mode: DictationMode) -> (enabled: Bool, label: String) {
    guard mode.llmPolishEnabled else {
      return (false, "免润色直出")
    }
    if let id = mode.textServiceID,
      let service = services.textServices.first(where: { $0.id == id })
    {
      let model = service.model.trimmingCharacters(in: .whitespacesAndNewlines)
      return (true, model.isEmpty ? service.name : model)
    }
    if let active = services.activeTextService {
      let model = active.model.trimmingCharacters(in: .whitespacesAndNewlines)
      return (true, model.isEmpty ? active.name : model)
    }
    return (true, "AI 润色")
  }

  private func promptPreview(for mode: DictationMode) -> String? {
    guard mode.llmPolishEnabled else { return nil }
    if let item = mode.resolvedPrompt(in: promptLibrary) {
      return item.trimmedTitle.isEmpty ? "自定义提示词" : item.trimmedTitle
    }
    return "未选择提示词"
  }

  private func modeBinding(for id: UUID) -> Binding<DictationMode>? {
    guard store.modes.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        store.modes.first(where: { $0.id == id }) ?? store.defaultMode
      },
      set: { updated in
        if let index = store.modes.firstIndex(where: { $0.id == id }) {
          store.modes[index] = updated
        }
      }
    )
  }

  private func requestAssignApps(_ apps: [String], to modeID: UUID) {
    guard let targetMode = store.mode(id: modeID), !targetMode.isDefault else { return }
    let newIDs = apps.filter { !targetMode.apps.contains($0) }
    guard !newIDs.isEmpty else { return }
    let overlaps = store.modes.flatMap { other -> [String] in
      guard other.id != modeID else { return [] }
      return other.apps.filter { newIDs.contains($0) }.map {
        appDisplayName($0) + "（" + (other.name.isEmpty ? "未命名模式" : other.name) + "）"
      }
    }
    if overlaps.isEmpty {
      store.assignApps(newIDs, to: modeID)
    } else {
      pendingApps = newIDs
      pendingTargetModeID = modeID
      conflictMessage =
        overlaps.joined(separator: "、")
        + " 将从原模式移至“\(targetMode.name.isEmpty ? "未命名模式" : targetMode.name)”。"
      showingMoveConfirm = true
    }
  }

  private func appDisplayName(_ bundleID: String) -> String {
    if bundleID == "com.openai.codex" { return "Codex" }
    if let match = installedApps.first(where: { $0.id == bundleID }) {
      return match.name
    }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?
      .deletingPathExtension().lastPathComponent ?? bundleID
  }

  var body: some View {
    ZStack(alignment: .trailing) {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          HStack(alignment: .center, spacing: 6) {
            Text("模式")
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(.secondary)
            Text("\(store.modes.count)")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.tertiary)
              .monospacedDigit()
            InfoPopoverButton(
              "每个模式都可独立配置转写、AI 润色、提示词、排版与自动发送。开始听写时按专属快捷键 → 语音触发词 → 网站 URL → 前台应用顺序匹配，未命中时使用默认模式。",
              title: "模式说明"
            )
            Spacer(minLength: 0)
            Button {
              createNewMode()
            } label: {
              Label("新建模式", systemImage: "plus")
                .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
          }
          .padding(.horizontal, 4)

          VStack(spacing: 0) {
            ForEach(Array(store.modes.enumerated()), id: \.element.id) { index, mode in
              let polish = polishSummary(for: mode)
              ModeListRow(
                mode: mode,
                speechLabel: speechName(for: mode),
                polishEnabled: polish.enabled,
                polishLabel: polish.label,
                promptLabel: promptPreview(for: mode),
                isSelected: editingModeID == mode.id,
                isHovered: hoveredID == mode.id,
                enabledBinding: Binding(
                  get: { store.modes.first(where: { $0.id == mode.id })?.enabled ?? true },
                  set: { newValue in
                    if let idx = store.modes.firstIndex(where: { $0.id == mode.id }),
                      !store.modes[idx].isDefault
                    {
                      store.modes[idx].enabled = newValue
                    }
                  }
                ),
                onOpen: {
                  openInspector(mode.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = mode.id
                } else if hoveredID == mode.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("编辑模式…") {
                  openInspector(mode.id)
                }
                if !mode.isDefault {
                  Button(mode.enabled ? "停用模式" : "启用模式") {
                    if let idx = store.modes.firstIndex(where: { $0.id == mode.id }) {
                      store.modes[idx].enabled.toggle()
                    }
                  }
                  Divider()
                  Button("删除模式", role: .destructive) {
                    deletingModeID = mode.id
                  }
                }
              }

              if index + 1 < store.modes.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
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

          HStack(spacing: 6) {
            Image(systemName: "keyboard")
              .font(.system(size: 12))
            Text("录音时，按 Option + 1–9 可快速切换模式。")
              .font(.caption)
          }
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)
          .padding(.top, 2)
        }
        .padding(.horizontal, PageLayout.horizontalPadding)
        .padding(.top, 20)
        .padding(.bottom, 36)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.background)

      if let activeID = editingModeID, let binding = modeBinding(for: activeID) {
        Color.black.opacity(0.06)
          .ignoresSafeArea()
          .onTapGesture {
            closeInspector()
          }
          .transition(.opacity)

        ModeInspectorDrawer(
          mode: binding,
          allModes: store.modes,
          promptLibrary: promptLibrary,
          services: services,
          installedApps: installedApps,
          onAssignApps: { apps in
            requestAssignApps(apps, to: activeID)
          },
          onAddURL: { url in
            store.addURL(url, to: activeID)
          },
          onAddTriggerWord: { word in
            store.addTriggerWord(word, to: activeID)
          },
          onEditPrompt: { item in
            promptEditorTargetModeID = activeID
            promptEditorMode = .edit(item)
          },
          onCreatePrompt: {
            promptEditorTargetModeID = activeID
            promptEditorMode = .add
          },
          onDelete: {
            deletingModeID = activeID
          },
          onClose: {
            closeInspector()
          }
        )
        .id(activeID)
        .transition(.move(edge: .trailing).combined(with: .opacity))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .largeToolbarTitle("模式")
    .task {
      if installedApps.isEmpty {
        installedApps = await InstalledAppScanner.scan()
      }
    }
    .onChange(of: store) {
      store.save()
    }
    .onChange(of: promptLibrary) {
      promptLibrary.save()
    }
    .onReceive(NotificationCenter.default.publisher(for: AIServiceStore.didChangeNotification)) {
      _ in
      if let loaded = try? AIServiceStore.load() {
        services = loaded
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: ModeStoreModel.didChangeNotification)) {
      _ in
      let loaded = ModeStoreModel.load()
      if loaded != store {
        store = loaded
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: PromptLibraryModel.didChangeNotification))
    { _ in
      let loaded = PromptLibraryModel.load()
      if loaded != promptLibrary {
        promptLibrary = loaded
      }
    }
    .sheet(item: $promptEditorMode) { editorMode in
      PromptEditorSheet(
        mode: editorMode,
        onSave: { saved in
          switch editorMode {
          case .add:
            promptLibrary.prompts.append(saved)
            promptLibrary.save()
            if let targetModeID = promptEditorTargetModeID,
              let idx = store.modes.firstIndex(where: { $0.id == targetModeID })
            {
              store.modes[idx].promptID = saved.id
            }
          case .edit:
            promptLibrary.update(saved)
            promptLibrary.save()
          }
        },
        onDelete: { deleted in
          promptLibrary.remove(id: deleted.id)
          promptLibrary.save()
          let fallbackID = promptLibrary.defaultPrompt.id
          for i in store.modes.indices where store.modes[i].promptID == deleted.id {
            store.modes[i].promptID = fallbackID
          }
        },
        onDismiss: {
          promptEditorMode = nil
        }
      )
    }
    .onDisappear {
      HotKeys.shared.cancel()
    }
    .alert("更改应用绑定？", isPresented: $showingMoveConfirm) {
      Button("取消", role: .cancel) {}
      Button("改绑") {
        if let targetID = pendingTargetModeID {
          store.assignApps(pendingApps, to: targetID)
        }
      }
    } message: {
      Text(conflictMessage)
    }
    .alert(
      "删除这个模式？",
      isPresented: Binding(
        get: { deletingModeID != nil },
        set: { if !$0 { deletingModeID = nil } }
      )
    ) {
      Button("取消", role: .cancel) {
        deletingModeID = nil
      }
      Button("删除", role: .destructive) {
        if let id = deletingModeID {
          if editingModeID == id {
            closeInspector()
          }
          store.removeMode(id: id)
        }
        deletingModeID = nil
      }
    } message: {
      Text("将同时移除该模式的所有触发条件与专属快捷键。")
    }
  }
}

// MARK: - Mode List Row

private struct ModeListRow: View {
  let mode: DictationMode
  let speechLabel: String
  let polishEnabled: Bool
  let polishLabel: String
  let promptLabel: String?
  let isSelected: Bool
  let isHovered: Bool
  let enabledBinding: Binding<Bool>
  let onOpen: () -> Void

  var body: some View {
    HStack(spacing: 14) {
      ZStack {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .fill(
            isSelected
              ? Color.accentColor
              : Color(nsColor: .textBackgroundColor)
          )
        Image(systemName: mode.symbol)
          .font(.system(size: 16, weight: .semibold))
          .foregroundStyle(isSelected ? .white : Color.primary.opacity(0.85))
      }
      .frame(width: 36, height: 36)
      .overlay(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .strokeBorder(
            isSelected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.08),
            lineWidth: 0.75
          )
      )

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(mode.name.isEmpty ? "未命名模式" : mode.name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if !mode.shortcut.isEmpty {
            Text(mode.shortcut)
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
          }

          if mode.autoSend != .none {
            Text("自动发送")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.teal)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.teal.opacity(0.12), in: Capsule())
          }
        }

        HStack(spacing: 10) {
          Label(speechLabel, systemImage: "waveform")
            .lineLimit(1)

          Label(polishLabel, systemImage: polishEnabled ? "sparkles" : "bolt.slash")
            .lineLimit(1)

          if let promptLabel {
            Label(promptLabel, systemImage: "text.quote")
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
      }

      Spacer(minLength: 12)

      if mode.isDefault {
        HStack(spacing: 4) {
          Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 12))
          Text("默认")
            .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(.secondary)
        .padding(.trailing, 4)
      } else {
        HStack(spacing: 12) {
          TriggerBadgeStack(apps: mode.apps, urlCount: mode.urls.count, wordCount: mode.triggerWords.count)

          Toggle("启用" + mode.name, isOn: enabledBinding)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(
      isSelected
        ? Color.accentColor.opacity(0.07)
        : (isHovered ? Color.primary.opacity(0.03) : Color.clear)
    )
    .contentShape(Rectangle())
    .onTapGesture {
      onOpen()
    }
  }
}

private struct TriggerBadgeStack: View {
  let apps: [String]
  let urlCount: Int
  let wordCount: Int

  var body: some View {
    if !apps.isEmpty || urlCount > 0 || wordCount > 0 {
      HStack(spacing: -6) {
        ForEach(Array(apps.prefix(3)), id: \.self) { bundleID in
          ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .fill(Color(nsColor: .windowBackgroundColor))
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
              Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .scaledToFit()
                .padding(2)
            } else {
              Image(systemName: "app")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
          }
          .frame(width: 24, height: 24)
          .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
          )
        }

        if apps.count > 3 {
          Text("+\(apps.count - 3)")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .background(
              Color(nsColor: .windowBackgroundColor),
              in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            )
        }

        if urlCount > 0 {
          Image(systemName: "globe")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.blue)
            .frame(width: 24, height: 24)
            .background(
              Color(nsColor: .windowBackgroundColor),
              in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            )
        }

        if wordCount > 0 {
          Image(systemName: "text.bubble")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.purple)
            .frame(width: 24, height: 24)
            .background(
              Color(nsColor: .windowBackgroundColor),
              in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            )
        }
      }
      .padding(3)
      .background(
        Color(nsColor: .textBackgroundColor).opacity(0.75),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
      )
    }
  }
}

// MARK: - Right Slide-Over Inspector Drawer

private struct ModeInspectorDrawer: View {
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
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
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
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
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
