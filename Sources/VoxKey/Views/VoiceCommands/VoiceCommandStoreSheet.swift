import AppKit
import SwiftUI
import VoxKeyKit

/// 语音指令商店弹窗：按分类浏览与搜索内置预设，一键添加到「语音指令」，支持自动检测本机应用与冲突引导编辑。
struct VoiceCommandStoreSheet: View {
  @State private var installedAppMap: [String: InstalledAppInfo] = [:]
  @State private var localPresets: [VoiceCommandPreset] = []
  @State private var allPresets = VoiceCommandStoreCatalog.allPresets
  @State private var loadingApps = true
  private enum Section: Hashable {
    case all, recommended, favorites, local, recent, frequent, category(VoiceCommandPresetCategory)
  }
  @State private var section = Section.all
  @State private var scene: StoreScene?
  @State private var status = StoreAdditionFilter.all
  @AppStorage("voiceCommand.storeFavorites") private var favoritesData = Data()

  let onOpenDraftForEdit: (VoiceCommand, String?) -> Void
  @State private var showingBuilder = false
  @State private var proposed: (command: VoiceCommand, example: String)?
  @State private var testing: VoiceCommand?
  @State private var searchIndex = StoreSearchIndex([])
  @State private var saved: [String: [VoiceCommand]] = [:]
  @State private var refreshID = UUID()
  @State private var usage = StoreUsage(ids: [], commands: [])

  private var isUsage: Bool { section == .recent || section == .frequent }

  private func rebuildSaved() {
    var map: [String: [VoiceCommand]] = [:]
    for preset in allPresets {
      let existing = store.commands.filter { VoiceCommandStoreCatalog.isAdded(preset, commands: [$0]) }
      if !existing.isEmpty { map[preset.id] = existing }
    }
    saved = map
    usage = StoreUsage(ids: store.recentIDs, commands: store.commands)
  }

  @Environment(\.dismiss) private var dismiss
  private let store = VoiceCommandStore.shared

  @State private var searchText = ""
  @State private var toastMessage: String?
  @State private var previewPreset: VoiceCommandPreset?
  @State private var pendingAdd: (preset: VoiceCommandPreset, edit: Bool)?

  // 弹窗自行接收扫描结果，避免捕获父页面首次渲染时的空数组。
  private func loadApps() async {
    loadingApps = true
    let cached = InstalledAppScanner.cachedSnapshot()
    if !cached.isEmpty && installedAppMap.isEmpty { await showApps(cached) }
    guard !Task.isCancelled else { return }
    let scanned = await InstalledAppScanner.scan(forceRefresh: true)
    guard !Task.isCancelled else { return }
    if scanned.count != installedAppMap.count || scanned.contains(where: { installedAppMap[$0.id] != $0 }) || installedAppMap.isEmpty {
      await showApps(scanned)
    }
    if !Task.isCancelled { loadingApps = false }
  }

  private func showApps(_ apps: [InstalledAppInfo]) async {
    let map = Dictionary(apps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let local = VoiceCommandStoreCatalog.installedAppPresets(apps.map { ($0.id, $0.name, $0.path) })
    let builtIn = VoiceCommandStoreCatalog.allPresets
    let known = Set(builtIn.map(\.id))
    let all = builtIn + local.filter { !known.contains($0.id) }
    let index = await Task.detached(priority: .utility) {
      StoreSearchIndex(all, appNames: map.mapValues(\.name))
    }.value
    guard !Task.isCancelled else { return }
    installedAppMap = map
    localPresets = local
    allPresets = all
    searchIndex = index
    rebuildSaved()
  }

  private func resolveInstalledApp(bundleID: String) -> (path: String, name: String)? {
    if let app = installedAppMap[bundleID] {
      return (app.path, app.name)
    }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      let name = url.deletingPathExtension().lastPathComponent
      return (url.path, name)
    }
    return nil
  }

  // 旧版 Set 也编码为 JSON 数组，保留原顺序并去重。
  private var favorites: [String] {
    var seen = Set<String>()
    let order = (try? JSONDecoder().decode([String].self, from: favoritesData)) ?? []
    return order.filter { seen.insert($0).inserted }
  }

  private func toggleFavorite(_ id: String) {
    var updated = favorites
    if updated.contains(id) { updated.removeAll { $0 == id } } else { updated.append(id) }
    if let encoded = try? JSONEncoder().encode(updated) { favoritesData = encoded }
  }

  private func moveFavorite(_ id: String, by step: Int, visible: [String]) {
    var updated = favorites
    guard let index = visible.firstIndex(of: id), visible.indices.contains(index + step),
      let from = updated.firstIndex(of: id), let to = updated.firstIndex(of: visible[index + step]) else { return }
    updated.swapAt(from, to)
    if let data = try? JSONEncoder().encode(updated) { favoritesData = data }
  }

  private var unavailableFavorites: [String] {
    let known = Set(allPresets.map(\.id))
    return favorites.filter { !known.contains($0) }
  }

  private var filteredPresets: [VoiceCommandPreset] {
    let candidates: [VoiceCommandPreset]
    switch section {
    case .all: candidates = allPresets
    case .local: candidates = localPresets
    case .recommended: candidates = VoiceCommandStoreCatalog.recommended
    case .favorites:
      let catalog = Dictionary(uniqueKeysWithValues: allPresets.map { ($0.id, $0) })
      candidates = favorites.compactMap { catalog[$0] }
    case .recent, .frequent: return []
    case .category(let category): candidates = VoiceCommandStoreCatalog.presets(in: category)
    }
    let base = candidates.filter { preset in
      (scene?.includes(preset) ?? true) && (status == .all || status.includes(added: isAlreadyAdded(preset)))
    }
    return searchIndex.search(searchText, in: base)
  }

  private func isAlreadyAdded(_ preset: VoiceCommandPreset) -> Bool { saved[preset.id] != nil }

  private func edit(_ command: VoiceCommand, example: String? = nil) {
    dismiss()
    onOpenDraftForEdit(command, example)
  }

  private func changeEnabled(_ command: VoiceCommand) {
    var updated = command
    updated.enabled.toggle()
    if !VoiceCommandConfigValidator.triggerConflicts(updated, against: store.commands).isEmpty {
      edit(updated)
    } else if store.setEnabled(updated.enabled, for: command.id) {
      showToast(updated.enabled ? "已启用「\(command.name)」" : "已停用「\(command.name)」")
    }
  }

  private func addPreset(_ preset: VoiceCommandPreset, openEditorAlways: Bool = false) {
    let resolvedApp: (path: String, name: String)? =
      preset.requiredAppBundleID.flatMap { resolveInstalledApp(bundleID: $0) }
    var materialized = preset.materialize(
      homeDirectoryPath: NSHomeDirectory(),
      resolvedAppPath: resolvedApp?.path,
      resolvedAppName: resolvedApp?.name
    )

    // 需要用户补全配置（如绑定本机快捷指令、填写个人邮箱）或存在触发词冲突时，打开编辑抽屉引导保存。
    let issues = VoiceCommandConfigValidator.validate(materialized, against: store.commands)
    if openEditorAlways || preset.requiresPostAddConfiguration || !issues.isEmpty {
      if preset.requiresPostAddConfiguration {
        materialized.enabled = true
      }
      edit(materialized)
      return
    }

    if store.upsert(materialized) {
      showToast("已添加「\(materialized.name)」")
    }
  }

  private func showToast(_ message: String) {
    withAnimation(.easeOut(duration: 0.16)) {
      toastMessage = message
    }
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(2))
      if toastMessage == message {
        withAnimation(.easeOut(duration: 0.2)) {
          toastMessage = nil
        }
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      // Header
      HStack(spacing: 12) {
        ZStack {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.orange.gradient)
            .frame(width: 34, height: 34)
          Image(systemName: "square.grid.2x2.fill")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
        }

        VStack(alignment: .leading, spacing: 2) {
          Text("语音指令商店")
            .font(.system(size: 16, weight: .bold))
          Text("共 \(allPresets.count) 条可选指令，含本机应用。点击星标即可收藏。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Spacer(minLength: 12)

        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          TextField("搜索指令、网站或触发词…", text: $searchText)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
          if !searchText.isEmpty {
            Button {
              searchText = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(width: 220)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
        )

        Button("AI 创建", systemImage: "sparkles") { showingBuilder = true }
          .disabled(loadingApps)
        Button { refreshID = UUID() } label: {
          Image(systemName: "arrow.clockwise")
        }.help("刷新本机应用").disabled(loadingApps)
        Button("完成") { dismiss() }
          .buttonStyle(.bordered)
          .controlSize(.regular)
          .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)

      Divider()

      // Main Split: Categories + Preset Grid
      HStack(spacing: 0) {
        sidebar
        Divider()
        VStack(spacing: 0) {
          if isUsage {
            usageList
          } else {
            let visible = filteredPresets
            filters(count: visible.count)
            Divider()
            if section == .favorites && !unavailableFavorites.isEmpty && !loadingApps { missingFavorites }
            results(visible)
          }
        }
      }
    }
    .frame(width: 880, height: 600)
    .task(id: refreshID) { rebuildSaved(); await loadApps() }
    .onChange(of: store.commands) { rebuildSaved() }
    .onChange(of: store.recentIDs) { rebuildSaved() }
    .sheet(item: $testing) { command in
      VoiceCommandTestSheet(commands: store.commands, focusCommand: command)
    }
    .sheet(isPresented: $showingBuilder, onDismiss: {
      if let value = proposed {
        proposed = nil
        edit(value.command, example: value.example)
      }
    }) {
      StoreDraftSheet(apps: localPresets) { command, example in
        proposed = (command, example)
        showingBuilder = false
      }
    }
    .sheet(item: $previewPreset, onDismiss: {
      // 等详情页关闭再切换到编辑抽屉，避免同时关闭两层弹窗。
      guard let request = pendingAdd else { return }
      pendingAdd = nil
      addPreset(request.preset, openEditorAlways: request.edit)
    }) { preset in
      let path = preset.requiredAppBundleID.flatMap { resolveInstalledApp(bundleID: $0)?.path }
      StorePresetDetails(preset: preset, appPath: path, added: isAlreadyAdded(preset)) { edit in
        pendingAdd = (preset, edit)
        previewPreset = nil
      }
    }
  }

  private var sidebar: some View {
    let ids = favorites
    return ScrollView {
      VStack(alignment: .leading, spacing: 2) {
        categoryRow(title: "全部指令", symbol: "square.grid.2x2", count: allPresets.count,
          isSelected: section == .all) { section = .all }
        categoryRow(title: "常用推荐", symbol: "sparkles", count: VoiceCommandStoreCatalog.recommended.count,
          isSelected: section == .recommended) { section = .recommended }
        categoryRow(title: "我的收藏", symbol: "star", count: ids.count,
          isSelected: section == .favorites) { section = .favorites }
        categoryRow(title: "最近使用", symbol: "clock", count: usage.recent.count,
          isSelected: section == .recent) { section = .recent }
        categoryRow(title: "经常使用", symbol: "chart.bar", count: usage.frequent.count,
          isSelected: section == .frequent) { section = .frequent }
        categoryRow(title: "本机应用", symbol: "desktopcomputer", count: localPresets.count,
          isSelected: section == .local) { section = .local }
        Divider().padding(.vertical, 5).padding(.horizontal, 8)
        ForEach(VoiceCommandPresetCategory.allCases) { category in
          categoryRow(title: category.title, symbol: category.symbol,
            count: VoiceCommandStoreCatalog.presets(in: category).count,
            isSelected: section == .category(category)) { section = .category(category) }
        }
      }.padding(10)
    }
    .frame(width: 192)
    .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
  }

  private var usageList: some View {
    let ordered = section == .recent ? usage.recent : usage.frequent
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    let matches = ordered.compactMap { store.command(id: $0) }.filter { cmd in
      query.isEmpty || ([cmd.name] + cmd.triggers).contains { $0.localizedCaseInsensitiveContains(query) }
    }
    return VStack(alignment: .leading, spacing: 0) {
      Text("按最近 64 次成功启动或完成的指令统计，含自定义指令，不计试运行。")
        .font(.callout).foregroundStyle(.secondary).padding(14)
      Divider()
      if matches.isEmpty {
        ContentUnavailableView(query.isEmpty ? "还没有使用记录" : "没有匹配的指令", systemImage: "clock")
      } else {
        List(matches) { cmd in
          HStack {
            VStack(alignment: .leading, spacing: 5) {
              Text(cmd.name).font(.headline)
              Text((cmd.enabled ? "已启用" : "已停用") + " · " + cmd.actionType.title)
                .foregroundStyle(.secondary).font(.caption)
            }
            Spacer()
            Text("\(usage.counts[cmd.id] ?? 0) 次").foregroundStyle(.secondary)
            Button("编辑") { edit(cmd) }
            Button("测试") { testing = cmd }.disabled(!cmd.enabled)
            Button(cmd.enabled ? "停用" : "启用") { changeEnabled(cmd) }
          }.buttonStyle(.bordered).padding(.vertical, 5)
        }
      }
      if let warning = store.storageWarning { Text(warning).foregroundStyle(.orange).padding(8) }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var missingFavorites: some View {
    Menu("有 \(unavailableFavorites.count) 条收藏暂不可用，刷新或移除") {
      Button("重新扫描应用") { refreshID = UUID() }
      ForEach(unavailableFavorites, id: \.self) { id in
        Button("取消收藏 · " + id.replacingOccurrences(of: "local-app.", with: "")) { toggleFavorite(id) }
      }
    }.fixedSize().padding(6)
  }

  private var hasFilters: Bool { !searchText.isEmpty || scene != nil || status != .all }

  private func resetFilters() {
    searchText = ""
    scene = nil
    status = .all
  }

  private func filters(count: Int) -> some View {
    HStack(spacing: 12) {
      Picker("添加状态", selection: $status) {
        ForEach(StoreAdditionFilter.allCases, id: \.self) { value in
          Text(value.rawValue).tag(value)
        }
      }
      .labelsHidden().pickerStyle(.segmented).frame(width: 218)
      Picker("使用场景", selection: $scene) {
        Text("全部场景").tag(nil as StoreScene?)
        ForEach(StoreScene.allCases, id: \.self) { value in
          Text(value.rawValue).tag(Optional(value))
        }
      }
      .labelsHidden().pickerStyle(.menu).frame(width: 148)
      if hasFilters {
        Button("重置", action: resetFilters).buttonStyle(.link)
      }
      Spacer()
      Text("\(count) 条").font(.callout).monospacedDigit().foregroundStyle(.secondary)
    }
    .padding(.horizontal, 18).padding(.vertical, 10)
  }

  private func results(_ visible: [VoiceCommandPreset]) -> some View {
    let ids = favorites
    let movable = section == .favorites && !hasFilters ? visible.map(\.id) : []
    let emptyFavorites = section == .favorites && ids.isEmpty
    return ZStack(alignment: .bottom) {
      if loadingApps && visible.isEmpty {
        ProgressView("正在读取本机应用…").frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if visible.isEmpty {
        ContentUnavailableView {
          Label(emptyFavorites ? "还没有收藏指令" : "没有匹配的指令",
            systemImage: emptyFavorites ? "star" : "magnifyingglass")
        } description: {
          Text(emptyFavorites ? "点击卡片上的星标即可收藏，无需先添加指令。" : "试试其他分类、场景或关键词。")
        } actions: {
          if emptyFavorites {
            Button("浏览常用推荐") { resetFilters(); section = .recommended }
          } else if hasFilters {
            Button("重置筛选", action: resetFilters)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVGrid(
            columns: [
              GridItem(.flexible(minimum: 260), spacing: 12),
              GridItem(.flexible(minimum: 260), spacing: 12),
            ],
            spacing: 12
          ) {
            ForEach(visible) { preset in
              let appInfo = preset.requiredAppBundleID.flatMap {
                resolveInstalledApp(bundleID: $0)
              }
              let isAppMissing = preset.requiredAppBundleID != nil && appInfo == nil
              let added = isAlreadyAdded(preset)

              StorePresetCard(
                preset: preset,
                resolvedAppPath: appInfo?.path,
                isAppMissing: isAppMissing,
                isAdded: added,
                commands: saved[preset.id] ?? [],
                onManage: { edit($0) }, onTest: { testing = $0 }, onToggle: changeEnabled,
                favoriteIndex: movable.firstIndex(of: preset.id),
                favoriteCount: movable.count, onMove: { moveFavorite(preset.id, by: $0, visible: movable) },
                isFavorite: ids.contains(preset.id),
                onFavorite: { toggleFavorite(preset.id) },
                onPreview: { previewPreset = preset },
                onQuickAdd: { addPreset(preset, openEditorAlways: false) },
                onCustomizeAdd: { addPreset(preset, openEditorAlways: true) }
              )
            }
          }
          .padding(18)
        }
        .id(section)
        .id(scene)
        .id(status)
        .id(searchText)
      }

      if let warning = store.storageWarning {
        Text(warning).foregroundStyle(.orange).padding(12)
          .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)).padding()
      } else if let toastMessage {
        HStack(spacing: 6) {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
          Text(toastMessage)
            .font(.system(size: 12.5, weight: .semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .padding(.bottom, 16)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
  }

  private func categoryRow(
    title: String,
    symbol: String,
    count: Int,
    isSelected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: symbol)
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(isSelected ? .white : .secondary)
          .frame(width: 18)
        Text(title)
          .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
          .foregroundStyle(isSelected ? .white : .primary)
          .lineLimit(1)
        Spacer(minLength: 4)
        Text("\(count)")
          .font(.system(size: 11, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary.opacity(0.75))
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(isSelected ? Color.orange : Color.clear)
      )
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
  }
}

private struct StorePresetCard: View {
  let preset: VoiceCommandPreset
  let resolvedAppPath: String?
  let isAppMissing: Bool
  let isAdded: Bool
  let commands: [VoiceCommand]
  let onManage: (VoiceCommand) -> Void
  let onTest: (VoiceCommand) -> Void
  let onToggle: (VoiceCommand) -> Void
  let favoriteIndex: Int?
  let favoriteCount: Int
  let onMove: (Int) -> Void
  let isFavorite: Bool
  let onFavorite: () -> Void
  let onPreview: () -> Void
  let onQuickAdd: () -> Void
  let onCustomizeAdd: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .center, spacing: 10) {
        if let appPath = resolvedAppPath {
          Image(nsImage: AppIconCache.icon(forFile: appPath))
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: 32, height: 32)
        } else {
          ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(Color.orange.opacity(0.13))
              .frame(width: 32, height: 32)
            Image(systemName: preset.symbol)
              .font(.system(size: 14, weight: .semibold))
              .foregroundStyle(.orange)
          }
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(preset.name)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(isAppMissing ? .secondary : .primary)
            .lineLimit(1)

          HStack(spacing: 5) {
            Text(preset.actionType.shortTitle)
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.orange)
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(Color.orange.opacity(0.12), in: Capsule())

            if preset.confirmationPolicy == .always {
              Text("每次确认")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
          }
        }

        Spacer(minLength: 6)

        if isAppMissing {
          Text("未安装")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.05), in: Capsule())
        } else if isAdded {
          Text(commands.contains(where: \.enabled) ? "已启用" : "已停用")
            .font(.caption.weight(.medium))
            .foregroundStyle(commands.contains(where: \.enabled) ? Color.green : Color.secondary)
        } else {
          Button(preset.requiresPostAddConfiguration ? "配置添加" : "添加") {
            onQuickAdd()
          }
          .buttonStyle(.borderedProminent)
          .tint(.orange)
          .controlSize(.small)
        }
      }

      Text(preset.summary)
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)

      Spacer(minLength: 0)

      HStack(spacing: 6) {
        Button(action: onFavorite) {
          Image(systemName: isFavorite ? "star.fill" : "star")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isFavorite ? Color.orange : Color.secondary)
            .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isFavorite ? "取消收藏" : "收藏指令")
        .accessibilityLabel((isFavorite ? "取消收藏" : "收藏") + preset.name)
        if let favoriteIndex {
          Button { onMove(-1) } label: { Image(systemName: "chevron.left") }
            .disabled(favoriteIndex == 0).help("前移收藏").buttonStyle(.plain)
          Button { onMove(1) } label: { Image(systemName: "chevron.right") }
            .disabled(favoriteIndex + 1 == favoriteCount).help("后移收藏").buttonStyle(.plain)
        }
        Text("触发词：" + preset.triggers.prefix(3).joined(separator: "、"))
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
          .lineLimit(1)
        Spacer(minLength: 4)
        Button("预览", action: onPreview)
          .buttonStyle(.link)
          .font(.system(size: 11.5, weight: .medium))
          .help("查看动作、全部触发词和匹配示例")
        if isAdded {
          Menu("管理") {
            ForEach(commands) { cmd in
              SwiftUI.Section(cmd.name) {
                Button("编辑指令") { onManage(cmd) }
                Button("测试此指令") { onTest(cmd) }.disabled(!cmd.enabled)
                Button(cmd.enabled ? "停用" : "启用") { onToggle(cmd) }
              }
            }
            Divider()
            Button("另存为新指令", action: onCustomizeAdd)
          }.fixedSize().controlSize(.small)
        } else if !isAppMissing {
          Button("编辑后添加") {
            onCustomizeAdd()
          }
          .buttonStyle(.link)
          .font(.system(size: 11))
        }
      }
    }
    .padding(13)
    .frame(maxWidth: .infinity, minHeight: 118, maxHeight: .infinity, alignment: .topLeading)
    .background(
      Color(nsColor: .controlBackgroundColor),
      in: RoundedRectangle(cornerRadius: 11, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 11, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
    .opacity(isAppMissing ? 0.65 : 1)
  }
}

private struct StorePresetDetails: View {
  let preset: VoiceCommandPreset
  let appPath: String?
  let added: Bool
  let onAdd: (Bool) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var input = ""
  @State private var result: StorePresetPreview.Result?
  @State private var aiCheck: Task<Void, Never>?
  @State private var aiMessage: String?
  @State private var aiFailed = false

  private func clearAI() {
    aiCheck?.cancel()
    aiCheck = nil
    aiMessage = nil
    aiFailed = false
  }

  private func checkParameters(_ content: String) {
    clearAI()
    let text = input
    aiCheck = Task {
      do {
        let model = try AIServiceStore.load().resolvedVoiceCommandModel()
        let fields = try await LiveVoiceCommandAIRouter().extractParameters(transcript: text, command: preview.draft, model: model)
        guard !Task.isCancelled else { return }
        guard fields.missingFields.isEmpty else { throw VoxError("缺少参数 " + fields.missingFields.joined(separator: "、")) }
        aiMessage = try preview.validatedValues(content, extracted: fields.parameters).joined(separator: " · ")
      } catch {
        guard !Task.isCancelled else { return }
        aiMessage = error.localizedDescription
        aiFailed = true
      }
      aiCheck = nil
    }
  }

  @ViewBuilder private func parameterDetails(_ content: String) -> some View {
    let command = preview.draft
    let ctx = VoiceCommandRuntimeContext(transcript: input, content: content)
    if let info = preview.schedule(for: content) {
      detail("事项", info.title)
      if info.hasAnyScheduleTime || command.actionConfig.builtIn.kind == .addCalendarEvent {
        detail("开始时间", info.startDate.formatted(date: .numeric, time: .shortened))
      }
      if command.actionConfig.builtIn.kind == .addCalendarEvent {
        detail("结束时间", info.endDate.formatted(date: .numeric, time: .shortened))
        detail("时长", "\(info.durationMinutes) 分钟")
        if !info.hasExplicitTime { Text("使用默认时间，实际执行时需要确认。").font(.caption) }
      }
      if let repeatRule = info.recurrence { detail("重复", repeatRule.rawValue) }
    } else if command.actionType == .openURL,
      let url = try? VoiceCommandTemplateRenderer.buildURL(template: command.actionConfig.openURL.urlTemplate, context: ctx) {
      detail("网址", url.absoluteString)
    } else if command.actionType == .insertText {
      detail("输入内容", VoiceCommandTemplateRenderer.render(template: command.actionConfig.insertText.textTemplate, context: ctx))
    }
    if command.needsAIParameterExtraction {
      if let aiMessage {
        Text(aiMessage).foregroundStyle(aiFailed ? Color.red : Color.primary).textSelection(.enabled)
      } else {
        Text(preview.localValues(content).isEmpty ? "AI 参数尚未验证" : "本地数值范围检查通过，AI 参数尚未验证")
          .foregroundStyle(.orange)
      }
      Button(aiCheck == nil ? "用 AI 验证参数（可能计费）" : "停止验证") {
        if aiCheck == nil { checkParameters(content) } else { clearAI() }
      }
    }
  }
  private let store = VoiceCommandStore.shared

  private let preview: StorePresetPreview

  init(preset: VoiceCommandPreset, appPath: String?, added: Bool, onAdd: @escaping (Bool) -> Void) {
    self.preset = preset
    self.appPath = appPath
    self.added = added
    self.onAdd = onAdd
    let model = StorePresetPreview(preset, appPath: appPath)
    preview = model
    _input = State(initialValue: model.example)
    _result = State(initialValue: model.match(model.example))
  }

  private func tryExample() {
    clearAI()
    let model = preview
    input = model.example
    result = model.match(input)
  }

  var body: some View {
    let model = preview
    let draft = model.draft
    let conflicts = VoiceCommandConfigValidator.triggerConflicts(draft, against: store.commands)
    let missing = preset.requiredAppBundleID != nil && appPath == nil
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label(preset.name, systemImage: preset.symbol)
          .font(.title3.bold()).foregroundStyle(.primary)
        Spacer()
        Text("商店预设").foregroundStyle(.secondary)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text(preset.summary).foregroundStyle(.secondary)
          detail("动作", preset.actionType.title)
          detail("触发词", preset.triggers.joined(separator: "、"))
          detail("确认方式", preset.confirmationPolicy.title)
          if !draft.requiredContextVariables.isEmpty {
            detail("执行时读取", draft.requiredContextVariables.map(\.displayTitle).sorted().joined(separator: "、"))
          }
          if draft.needsAIParameterExtraction {
            detail("AI 提取参数", draft.parameters.filter { $0.source == .aiExtract }.map(\.label).joined(separator: "、"))
          }
          if preset.actionType == .runShellScript || preset.actionType == .runAppleScript {
            DisclosureGroup("查看脚本") {
              Text(verbatim: model.target)
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          } else if !missing {
            detail("执行目标", model.target)
          }
          if preset.requiresPostAddConfiguration {
            Label("使用此模板前需要补全配置。", systemImage: "slider.horizontal.3").foregroundStyle(.secondary)
          }
          if added {
            Label("已添加同类指令。下方仅测试商店原始预设。", systemImage: "checkmark.circle")
              .foregroundStyle(.secondary)
          }
          if !conflicts.isEmpty {
            DisclosureGroup {
              ForEach(Array(conflicts.enumerated()), id: \.offset) { _, issue in
                Text(issue.message).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
              }
            } label: {
              Label(added ? "另存副本时需修改 \(conflicts.count) 个重复触发词" : "有 \(conflicts.count) 处触发词重复，添加前需要修改",
                systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
          }
          Divider()
          HStack {
            Text("试试说法").font(.headline)
            Spacer()
            Button("恢复示例", action: tryExample).buttonStyle(.link)
          }
          Text("默认只做本地检查，不读取剪贴板、不执行动作。可选的 AI 验证会发送测试语句。")
            .font(.caption).foregroundStyle(.secondary)
          HStack {
            TextField("输入一句话", text: Binding(get: { input }, set: { if input != $0 { clearAI(); input = $0; result = nil } }))
              .textFieldStyle(.roundedBorder)
              .onSubmit { result = model.match(input) }
            Button("检查匹配") { result = model.match(input) }
              .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }
          if let result {
            VStack(alignment: .leading, spacing: 6) {
              switch result {
              case .hit(let trigger, let content, let rule):
                Label("命中「\(trigger)」 · \(rule)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if !content.isEmpty { detail(draft.savesGetNote ? "笔记正文" : "指令内容", content) }
                parameterDetails(content)
              case .rejected(let reason):
                Label(reason, systemImage: "info.circle").foregroundStyle(.orange)
              }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
          }
        }
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      Divider()
      HStack {
        Button("返回商店") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if missing {
          Text("本机未安装此应用").foregroundStyle(.secondary)
        } else {
          Button(added ? "编辑为新指令" : "编辑后添加") { onAdd(true) }
          if !added && conflicts.isEmpty && !preset.requiresPostAddConfiguration {
            Button("添加指令") { onAdd(false) }.buttonStyle(.borderedProminent).tint(.orange)
          }
        }
      }
    }
    .padding(20)
    .frame(width: 570, height: 530)
    .onDisappear { clearAI() }

  }

  private func detail(_ label: String, _ value: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text(label).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
      Text(verbatim: value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }.font(.callout)
  }
}
