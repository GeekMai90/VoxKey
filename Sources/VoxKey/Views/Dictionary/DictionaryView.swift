import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DictionaryView: View {
  enum SectionTab: String, CaseIterable, Identifiable {
    case vocabulary = "词汇"
    case replacements = "替换"
    case cloud = "云端热词"

    var id: String { rawValue }
  }

  enum VocabularyFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case auto = "自动添加"
    case manual = "手动添加"

    var id: String { rawValue }
  }

  @State private var store = DictionaryStore.shared
  @Namespace private var sectionSelection
  @State private var activeSection: SectionTab = .vocabulary
  private enum VocabularySort: String, CaseIterable, Identifiable {
    case smart = "智能优先"
    case frequency = "使用频次"
    case recent = "添加时间"

    var id: Self { self }
  }

  @State private var vocabFilter: VocabularyFilter = .all
  @State private var vocabSort: VocabularySort = .smart
  @State private var searchText = ""
  @State private var modeNamesByID: [UUID: String] = [:]
  @State private var showingAddWordSheet = false
  @State private var editingEntry: DictionaryEntry?
  @State private var showingAddReplacementSheet = false
  @State private var editingReplacement: ReplacementRule?
  @State private var showingAutoLearnPopover = false
  @State private var hoveredID: UUID?

  private var filteredEntries: [DictionaryEntry] {
    let base: [DictionaryEntry]
    switch vocabSort {
    case .smart:
      base = DictionaryStore.prioritizedEntries(from: store.entries)
    case .frequency:
      base = store.entries.sorted {
        if $0.pinned != $1.pinned { return $0.pinned }
        if $0.useCount != $1.useCount { return $0.useCount > $1.useCount }
        return ($0.lastUsedAt ?? $0.createdAt) > ($1.lastUsedAt ?? $1.createdAt)
      }
    case .recent:
      base = store.entries.sorted {
        if $0.pinned != $1.pinned { return $0.pinned }
        return $0.createdAt > $1.createdAt
      }
    }
    return base.filter { entry in
      switch vocabFilter {
      case .all: break
      case .auto: if entry.source != .auto { return false }
      case .manual: if entry.source != .manual { return false }
      }
      if !searchText.isEmpty {
        return entry.word.localizedCaseInsensitiveContains(searchText)
          || entry.aliases.contains { $0.localizedCaseInsensitiveContains(searchText) }
      }
      return true
    }
  }

  private func modeBadgeText(for entry: DictionaryEntry) -> String? {
    guard !entry.modeIDs.isEmpty else { return nil }
    let names = entry.modeIDs.compactMap { modeNamesByID[$0] }
    guard let first = names.first else { return nil }
    return names.count > 1 ? "\(first) +\(names.count - 1)" : first
  }

  private var filteredReplacements: [ReplacementRule] {
    store.replacementRules.filter { rule in
      guard !searchText.isEmpty else { return true }
      return rule.from.localizedCaseInsensitiveContains(searchText)
        || rule.to.localizedCaseInsensitiveContains(searchText)
    }
  }

  private var hotwordFitResult: (kept: [String], tokens: Int, dropped: Int) {
    TokenEstimate.fitHotwords(store.prioritizedWords())
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        switch activeSection {
        case .vocabulary:
          vocabularyContent
        case .replacements:
          replacementsContent
        case .cloud:
          CloudHotwordSettingsView()
        }
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 16)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        sectionBar
        if activeSection == .vocabulary {
          Picker("", selection: $vocabFilter) {
            ForEach(VocabularyFilter.allCases) { filter in
              Text(filter.rawValue).tag(filter)
            }
          }
          .labelsHidden()
          .pickerStyle(.menu)
          .fixedSize()

          Picker("", selection: $vocabSort) {
            ForEach(VocabularySort.allCases) { sort in
              Text(sort.rawValue).tag(sort)
            }
          }
          .labelsHidden()
          .pickerStyle(.menu)
          .fixedSize()
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 16)
    }
    .background(.background)
    .largeToolbarTitle("词典")
    .searchable(
      text: $searchText,
      placement: .toolbar,
      prompt: activeSection == .replacements ? "搜索替换规则" : "搜索词典"
    )
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        if activeSection == .vocabulary {
          Button {
            showingAutoLearnPopover.toggle()
          } label: {
            Label(
              store.autoLearnEnabled ? "自动学习" : "自动学习已关",
              systemImage: "sparkle"
            )
            .foregroundStyle(store.autoLearnEnabled ? Color.teal : .secondary)
          }
          .help(store.autoLearnEnabled ? "词典自动学习已开启" : "词典自动学习已关闭")
          .popover(isPresented: $showingAutoLearnPopover, arrowEdge: .bottom) {
            autoLearnSettingsPopover
          }

          Button {
            showingAddWordSheet = true
          } label: {
            Label("新词", systemImage: "plus")
          }
          .help("添加新词")
        } else if activeSection == .replacements {
          Button {
            showingAddReplacementSheet = true
          } label: {
            Label("新规则", systemImage: "plus")
          }
          .help("添加替换规则")
        }
      }
    }
    .sheet(isPresented: $showingAddWordSheet) {
      WordEditorSheet(store: store, existing: nil)
    }
    .sheet(item: $editingEntry) { entry in
      WordEditorSheet(store: store, existing: entry)
    }
    .sheet(isPresented: $showingAddReplacementSheet) {
      ReplacementRuleSheet(store: store, existing: nil)
    }
    .sheet(item: $editingReplacement) { rule in
      ReplacementRuleSheet(store: store, existing: rule)
    }
    .onAppear { reloadModeNames() }
    .onReceive(NotificationCenter.default.publisher(for: ModeStoreModel.didChangeNotification)) {
      _ in
      reloadModeNames()
    }
  }

  private func reloadModeNames() {
    let modes = ModeStoreModel.load().modes
    modeNamesByID = Dictionary(
      uniqueKeysWithValues: modes.map {
        ($0.id, $0.name.isEmpty ? "未命名模式" : $0.name)
      })
  }

  // 内容区的 segmented Picker 自带底板，改用一层系统玻璃承载主分区切换。
  private var sectionBar: some View {
    let tabs = SectionTab.allCases
    return HStack(spacing: 0) {
      ForEach(tabs.enumerated(), id: \.element.id) { index, tab in
        Button {
          activeSection = tab
        } label: {
          Text(tab.rawValue)
            .font(.system(size: 13))
            .foregroundStyle(.primary.opacity(activeSection == tab ? 1 : 0.7))
            .frame(minWidth: 74, minHeight: 28)
            .padding(.horizontal, 10)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background {
          if activeSection == tab {
            Capsule()
              .fill(Color.primary.opacity(0.1))
              .matchedGeometryEffect(id: "selection", in: sectionSelection)
          }
        }

        if index + 1 < tabs.count {
          Rectangle()
            .fill(Color.primary.opacity(0.06))
            .frame(width: 1, height: 20)
            .frame(width: 3.5)
            .opacity(tab == activeSection || tabs[index + 1] == activeSection ? 0 : 1)
        }
      }
    }
    .animation(.snappy(duration: 0.2), value: activeSection)
    .padding(4)
    .glassEffect(.regular, in: Capsule())
    .accessibilityRepresentation {
      Picker("词典分区", selection: $activeSection) {
        ForEach(SectionTab.allCases) { Text($0.rawValue).tag($0) }
      }
      .pickerStyle(.segmented)
    }
  }

  // MARK: - 词汇（本地热词）

  @ViewBuilder
  private var vocabularyContent: some View {
    let fit = hotwordFitResult
    if fit.dropped > 0 {
      HStack(spacing: 10) {
        Image(systemName: "info.circle.fill")
          .foregroundStyle(.secondary)
        Text(
          "当前词典超出豆包内联热词上限（约 \(TokenEstimate.hotwordBudget) tokens），将按「适用模式 → 置顶 → 屏幕上下文 → 近期高频」优先提权前 \(fit.kept.count) 个词汇，其余 \(fit.dropped) 个在 AI 润色阶段生效。"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        Button("去配置云端热词") {
          activeSection = .cloud
        }
        .buttonStyle(.link)
        .font(.caption.weight(.medium))
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(Color(nsColor: .controlBackgroundColor))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
      )
    }

    if filteredEntries.isEmpty {
      vocabularyEmptyState
    } else {
      LazyVGrid(
        columns: [
          GridItem(.flexible(), spacing: 12),
          GridItem(.flexible(), spacing: 12),
          GridItem(.flexible(), spacing: 12),
        ],
        spacing: 10
      ) {
        ForEach(filteredEntries) { entry in
          wordCard(entry)
        }
      }
    }
  }

  private func wordCard(_ entry: DictionaryEntry) -> some View {
    let isHovered = hoveredID == entry.id
    return HStack(spacing: 8) {
      Image(systemName: entry.source == .auto ? "sparkle" : "pencil.line")
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(entry.source == .auto ? Color.teal : Color.secondary)
        .frame(width: 14)

      VStack(alignment: .leading, spacing: 2) {
        Text(entry.word)
          .font(.system(size: 13.5))
          .lineLimit(1)
        if modeBadgeText(for: entry) != nil || !entry.aliases.isEmpty {
          HStack(spacing: 5) {
            if let badge = modeBadgeText(for: entry) {
              Text(badge)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.10), in: Capsule())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
            if !entry.aliases.isEmpty {
              Text("← " + entry.aliases.joined(separator: " / "))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
        }
      }

      Spacer(minLength: 4)

      if !isHovered {
        if entry.useCount > 0 {
          Text("×\(entry.useCount)")
            .font(.system(size: 10.5))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
            .help("已命中 \(entry.useCount) 次")
        }
        if entry.pinned {
          Image(systemName: "pin.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.orange)
            .help("已置顶为优先热词")
        }
      }

      if isHovered {
        Button {
          withAnimation(.snappy(duration: 0.18)) {
            store.togglePinned(entry.id)
          }
        } label: {
          Image(systemName: entry.pinned ? "pin.fill" : "pin")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(entry.pinned ? Color.orange : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(entry.pinned ? "取消置顶" : "置顶为优先热词")

        Button {
          editingEntry = entry
        } label: {
          Image(systemName: "pencil")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("编辑")

        Button {
          withAnimation(.snappy(duration: 0.18)) {
            store.remove(entry.id)
          }
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("移除")
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(
          isHovered ? Color.primary.opacity(0.16) : Color.primary.opacity(0.07),
          lineWidth: 0.5
        )
    )
    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .onTapGesture {
      editingEntry = entry
    }
    .onHover { hovering in
      hoveredID = hovering ? entry.id : (hoveredID == entry.id ? nil : hoveredID)
    }
    .contextMenu {
      Button(entry.pinned ? "取消置顶" : "置顶为优先热词") {
        withAnimation(.snappy(duration: 0.18)) {
          store.togglePinned(entry.id)
        }
      }
      Button("编辑") {
        editingEntry = entry
      }
      if entry.source == .auto {
        Button("移除并禁止再学习", role: .destructive) {
          withAnimation(.snappy(duration: 0.18)) {
            DictionaryAutoLearn.shared.clearPending(for: entry.word)
            store.removeAndBlockAutoLearn(entry.id)
          }
        }
      }
      Button("复制") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.word, forType: .string)
      }
      Divider()
      Button("移除", role: .destructive) {
        store.remove(entry.id)
      }
    }
  }

  private var vocabularyEmptyState: some View {
    VStack(spacing: 10) {
      Image(systemName: searchText.isEmpty ? "text.book.closed" : "magnifyingglass")
        .font(.system(size: 28))
        .foregroundStyle(.tertiary)
      Text(
        searchText.isEmpty
          ? (vocabFilter == .auto ? "还没有自动学习的词汇" : "词典还是空的")
          : "没有匹配的词汇"
      )
      .font(.headline)
      .foregroundStyle(.secondary)
      Text(
        searchText.isEmpty
          ? (vocabFilter == .auto
            ? "语音输入后在输入框里手动修正同一词汇 \(store.autoLearnThreshold) 次，VoxKey 会自动收录到这里。"
            : "点击右上角「+」添加高频人名、项目名或专业术语，听写时会优先识别。")
          : "试试其他关键词。"
      )
      .font(.callout)
      .foregroundStyle(.tertiary)
      .multilineTextAlignment(.center)
      .frame(maxWidth: 360)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 80)
  }

  // MARK: - 替换（本地单行 A → B）

  @ViewBuilder
  private var replacementsContent: some View {
    Text("听写上屏前本地 0 延迟单行替换，不占热词额度。适合修正固定误识别（如「沃克斯 → VoxKey」）或语音快捷短语（如「我的邮箱 → name@example.com」）。")
      .font(.caption)
      .foregroundStyle(.secondary)
      .padding(.horizontal, 4)

    if filteredReplacements.isEmpty {
      replacementsEmptyState
    } else {
      VStack(spacing: 0) {
        ForEach(Array(filteredReplacements.enumerated()), id: \.element.id) { index, rule in
          replacementRow(rule)
          if index + 1 < filteredReplacements.count {
            Divider().padding(.leading, 16)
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
    }
  }

  private func replacementRow(_ rule: ReplacementRule) -> some View {
    let isHovered = hoveredID == rule.id
    return HStack(spacing: 12) {
      HStack(spacing: 8) {
        Text(rule.from)
          .font(.system(size: 13.5))
          .foregroundStyle(rule.enabled ? .primary : .secondary)
          .lineLimit(1)
        Image(systemName: "arrow.right")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.tertiary)
        Text(rule.to)
          .font(.system(size: 13.5, weight: .medium))
          .foregroundStyle(rule.enabled ? .primary : .secondary)
          .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .onTapGesture {
        editingReplacement = rule
      }

      if isHovered {
        Button {
          editingReplacement = rule
        } label: {
          Image(systemName: "pencil")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help("编辑规则")

        Button {
          withAnimation(.snappy(duration: 0.18)) {
            store.removeReplacement(rule.id)
          }
        } label: {
          Image(systemName: "trash")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help("删除规则")
      }

      Toggle(
        "",
        isOn: Binding(
          get: { rule.enabled },
          set: { store.setReplacementEnabled($0, id: rule.id) }
        )
      )
      .labelsHidden()
      .toggleStyle(.switch)
      .controlSize(.small)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 11)
    .onHover { hovering in
      hoveredID = hovering ? rule.id : (hoveredID == rule.id ? nil : hoveredID)
    }
    .contextMenu {
      Button("编辑") {
        editingReplacement = rule
      }
      Button(rule.enabled ? "停用" : "启用") {
        store.setReplacementEnabled(!rule.enabled, id: rule.id)
      }
      Divider()
      Button("删除", role: .destructive) {
        store.removeReplacement(rule.id)
      }
    }
  }

  private var replacementsEmptyState: some View {
    VStack(spacing: 12) {
      Image(systemName: searchText.isEmpty ? "arrow.left.arrow.right" : "magnifyingglass")
        .font(.system(size: 28))
        .foregroundStyle(.tertiary)
      Text(searchText.isEmpty ? "还没有替换规则" : "没有匹配的替换规则")
        .font(.headline)
        .foregroundStyle(.secondary)
      Text(
        searchText.isEmpty
          ? "添加一条「原词 → 替换为」规则，即可在听写上屏前自动纠错或展开快捷短语。"
          : "试试其他关键词。"
      )
      .font(.callout)
      .foregroundStyle(.tertiary)
      .multilineTextAlignment(.center)
      .frame(maxWidth: 360)

      if searchText.isEmpty {
        Button {
          showingAddReplacementSheet = true
        } label: {
          Label("添加替换规则", systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
        .padding(.top, 4)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 72)
  }

  // MARK: - 自动学习设置

  private var autoLearnSettingsPopover: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("词典自动学习")
          .font(.headline)
        Spacer()
        Toggle("", isOn: $store.autoLearnEnabled)
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.small)
      }

      Divider()

      HStack {
        Text("自动收录阈值")
          .font(.callout)
        Spacer()
        Picker("", selection: $store.autoLearnThreshold) {
          Text("2 次更正").tag(2)
          Text("3 次更正").tag(3)
          Text("4 次更正").tag(4)
          Text("5 次更正").tag(5)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .disabled(!store.autoLearnEnabled)
      }

      Text("语音上屏后，若你在输入框中多次手动修正同一个词，达到设定次数后会自动加入词典并标记为「自动添加」。")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if !store.recentAutoLearned.isEmpty {
        Divider()
        VStack(alignment: .leading, spacing: 8) {
          Text("最近自动学习")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          ScrollView {
            VStack(spacing: 6) {
              ForEach(store.recentAutoLearned.prefix(8)) { event in
                HStack(spacing: 8) {
                  VStack(alignment: .leading, spacing: 1) {
                    Text(event.word)
                      .font(.system(size: 12.5, weight: .medium))
                      .lineLimit(1)
                    if !event.addedAliases.isEmpty {
                      Text(
                        (event.wasNewEntry ? "新增 · ← " : "补充映射 ← ")
                          + event.addedAliases.joined(separator: " / ")
                      )
                      .font(.system(size: 10.5))
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                    } else if event.wasNewEntry {
                      Text("自动新增词条")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    }
                  }
                  Spacer(minLength: 4)
                  Button("撤销") {
                    withAnimation(.snappy(duration: 0.18)) {
                      store.undoAutoLearned(event, alsoBlock: false)
                    }
                  }
                  .buttonStyle(.borderless)
                  .font(.system(size: 11))
                  .help("撤回本次自动学习")

                  Button {
                    withAnimation(.snappy(duration: 0.18)) {
                      DictionaryAutoLearn.shared.clearPending(for: event.word)
                      store.undoAutoLearned(event, alsoBlock: true)
                    }
                  } label: {
                    Image(systemName: "hand.raised")
                      .font(.system(size: 11))
                      .foregroundStyle(.orange)
                  }
                  .buttonStyle(.borderless)
                  .help("撤回并禁止再自动学习该词")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                  Color.primary.opacity(0.04),
                  in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
              }
            }
          }
          .frame(maxHeight: 150)
        }
      }

      if !store.autoLearnBlocklist.isEmpty {
        Divider()
        VStack(alignment: .leading, spacing: 8) {
          Text("禁止再学习（\(store.autoLearnBlocklist.count)）")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(store.autoLearnBlocklist, id: \.self) { word in
                HStack(spacing: 4) {
                  Text(word)
                    .font(.system(size: 11))
                    .lineLimit(1)
                  Button {
                    withAnimation(.snappy(duration: 0.18)) {
                      store.unblockAutoLearn(word)
                    }
                  } label: {
                    Image(systemName: "xmark")
                      .font(.system(size: 9, weight: .semibold))
                      .foregroundStyle(.secondary)
                  }
                  .buttonStyle(.plain)
                  .help("解除禁止学习")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.primary.opacity(0.06), in: Capsule())
              }
            }
          }
        }
      }
    }
    .padding(16)
    .frame(width: 330)
  }
}

