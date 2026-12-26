import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct InstalledAppInfo: Identifiable, Hashable, Sendable {
  let id: String  // bundleIdentifier
  let name: String
  let path: String
}

@MainActor
enum AppIconCache {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 256
    return c
  }()

  static func icon(forFile path: String) -> NSImage {
    let key = path as NSString
    if let cached = cache.object(forKey: key) {
      return cached
    }
    let image = NSWorkspace.shared.icon(forFile: path)
    cache.setObject(image, forKey: key)
    return image
  }
}

enum InstalledAppScanner {
  private static let cacheLock = NSLock()
  private static let cacheTTL: TimeInterval = 60
  private nonisolated(unsafe) static var cachedApps: [InstalledAppInfo]?
  private nonisolated(unsafe) static var cachedAt: Date?

  static func cachedSnapshot() -> [InstalledAppInfo] {
    cacheLock.withLock { cachedApps ?? [] }
  }

  static func scan(forceRefresh: Bool = false) async -> [InstalledAppInfo] {
    if !forceRefresh {
      let cached: [InstalledAppInfo]? = cacheLock.withLock {
        guard let apps = cachedApps, let at = cachedAt,
          Date().timeIntervalSince(at) < cacheTTL
        else { return nil }
        return apps
      }
      if let cached { return cached }
    }
    let scanned = await Task.detached(priority: .userInitiated) {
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
    cacheLock.withLock {
      cachedApps = scanned
      cachedAt = Date()
    }
    return scanned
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
              Image(nsImage: AppIconCache.icon(forFile: url.path))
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

