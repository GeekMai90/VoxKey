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
  @State private var vocabFilter: VocabularyFilter = .all
  @State private var searchText = ""
  @State private var showingAddWordSheet = false
  @State private var editingEntry: DictionaryEntry?
  @State private var showingAddReplacementSheet = false
  @State private var editingReplacement: ReplacementRule?
  @State private var showingAutoLearnPopover = false
  @State private var hoveredID: UUID?

  private var filteredEntries: [DictionaryEntry] {
    store.entries.filter { entry in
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

  private var filteredReplacements: [ReplacementRule] {
    store.replacementRules.filter { rule in
      guard !searchText.isEmpty else { return true }
      return rule.from.localizedCaseInsensitiveContains(searchText)
        || rule.to.localizedCaseInsensitiveContains(searchText)
    }
  }

  private var hotwordFitResult: (kept: [String], tokens: Int, dropped: Int) {
    TokenEstimate.fitHotwords(store.entries.map(\.word))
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
          "当前词典超出豆包内联热词上限（约 \(TokenEstimate.hotwordBudget) tokens），最新 \(fit.kept.count) 个词汇将在识别阶段优先提权，其余 \(fit.dropped) 个在 AI 润色阶段生效。"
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
        if !entry.aliases.isEmpty {
          Text("← " + entry.aliases.joined(separator: " / "))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }

      Spacer(minLength: 4)

      if isHovered {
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
      Button("编辑") {
        editingEntry = entry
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
    }
    .padding(16)
    .frame(width: 280)
  }
}

// MARK: - 词汇新增/编辑弹窗

private struct WordEditorSheet: View {
  let store: DictionaryStore
  let existing: DictionaryEntry?
  @Environment(\.dismiss) private var dismiss
  @State private var input = ""
  @State private var aliasesInput = ""
  @State private var importMessage: String?
  @FocusState private var isFocused: Bool

  private var isEditing: Bool { existing != nil }

  private var trimmed: String {
    input.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var parsedAliases: [String] {
    aliasesInput
      .components(separatedBy: CharacterSet(charactersIn: ",，/、\n"))
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  private var duplicateOnEdit: Bool {
    guard let existing else { return false }
    return store.entries.contains {
      $0.id != existing.id && $0.word.caseInsensitiveCompare(trimmed) == .orderedSame
    }
  }

  private var canSubmit: Bool {
    guard !trimmed.isEmpty && trimmed.count <= DictionaryStore.maxWordLength else { return false }
    if isEditing {
      return !duplicateOnEdit
    }
    if store.contains(trimmed) {
      return !parsedAliases.isEmpty
    }
    return true
  }

  private func submit() {
    guard canSubmit else { return }
    if let existing {
      if store.updateEntry(id: existing.id, word: trimmed, aliases: parsedAliases) {
        dismiss()
      }
    } else if store.add(trimmed, aliases: parsedAliases, source: .manual) {
      dismiss()
    }
  }

  private func importCSV() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.commaSeparatedText, .plainText]
    panel.allowsMultipleSelection = false
    panel.prompt = "导入"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let count = store.importCSV(from: url)
    importMessage = count > 0 ? "已导入 \(count) 个新词" : "未发现可导入的新词"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      Text(isEditing ? "编辑词条" : "添加到词典")
        .font(.title2.bold())

      VStack(alignment: .leading, spacing: 10) {
        TextField("目标正词（例如：VoxKey）", text: $input)
          .textFieldStyle(.roundedBorder)
          .controlSize(.large)
          .focused($isFocused)
          .onSubmit(submit)

        TextField("常见误识别词（可选，逗号分隔，如：vox key, 沃克斯）", text: $aliasesInput)
          .textFieldStyle(.roundedBorder)
          .controlSize(.regular)
          .onSubmit(submit)

        if let importMessage {
          Text(importMessage)
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if duplicateOnEdit {
          Text("词典中已存在同名词汇。")
            .font(.caption)
            .foregroundStyle(.orange)
        } else if !isEditing && store.contains(trimmed) {
          Text(parsedAliases.isEmpty ? "该词汇已在词典中，可填写误识别词补充替换规则" : "将为已有词条补充替换规则")
            .font(.caption)
            .foregroundStyle(parsedAliases.isEmpty ? .orange : .secondary)
        } else {
          Text("高频人名、项目名或术语会优先传给豆包识别；填写误识别词后也会在本地 0 延迟自动替换。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      HStack {
        if !isEditing {
          Button(action: importCSV) {
            Label("导入 CSV", systemImage: "square.and.arrow.up")
          }
        }

        Spacer()

        Button("取消") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button(isEditing ? "保存" : "添加词汇", action: submit)
          .buttonStyle(.borderedProminent)
          .disabled(!canSubmit)
      }
    }
    .padding(24)
    .frame(width: 420)
    .onAppear {
      if let existing {
        input = existing.word
        aliasesInput = existing.aliases.joined(separator: ", ")
      }
      isFocused = true
    }
  }
}

// MARK: - 替换规则新增/编辑弹窗

private struct ReplacementRuleSheet: View {
  let store: DictionaryStore
  let existing: ReplacementRule?
  @Environment(\.dismiss) private var dismiss
  @State private var fromText = ""
  @State private var toText = ""
  @FocusState private var focusedField: Field?

  private enum Field {
    case from, to
  }

  private var isEditing: Bool { existing != nil }

  private var trimmedFrom: String {
    fromText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var trimmedTo: String {
    toText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isDuplicateOnEdit: Bool {
    guard let existing else { return false }
    return store.containsReplacement(from: trimmedFrom, excluding: existing.id)
  }

  private var willOverwriteExisting: Bool {
    !isEditing && store.containsReplacement(from: trimmedFrom)
  }

  private var canSubmit: Bool {
    !trimmedFrom.isEmpty && !trimmedTo.isEmpty && trimmedFrom != trimmedTo
      && trimmedFrom.count <= DictionaryStore.maxReplacementLength
      && trimmedTo.count <= DictionaryStore.maxReplacementLength
      && !isDuplicateOnEdit
  }

  private func submit() {
    guard canSubmit else { return }
    if let existing {
      if store.updateReplacement(id: existing.id, from: trimmedFrom, to: trimmedTo) {
        dismiss()
      }
    } else if store.addReplacement(from: trimmedFrom, to: trimmedTo) {
      dismiss()
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      Text(isEditing ? "编辑替换规则" : "添加替换规则")
        .font(.title2.bold())

      VStack(alignment: .leading, spacing: 12) {
        VStack(alignment: .leading, spacing: 5) {
          Text("识别到的词 / 口令")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          TextField("例如：沃克斯 或 我的邮箱", text: $fromText)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .focused($focusedField, equals: .from)
            .onSubmit { focusedField = .to }
        }

        VStack(alignment: .leading, spacing: 5) {
          Text("替换为")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          TextField("例如：VoxKey 或 name@example.com", text: $toText)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .focused($focusedField, equals: .to)
            .onSubmit(submit)
        }

        if isDuplicateOnEdit {
          Text("已存在相同原词的替换规则。")
            .font(.caption)
            .foregroundStyle(.orange)
        } else if willOverwriteExisting {
          Text("已存在该原词的规则，保存后将更新其替换目标。")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if !trimmedFrom.isEmpty && trimmedFrom == trimmedTo {
          Text("原词与替换目标相同，无需替换。")
            .font(.caption)
            .foregroundStyle(.orange)
        } else {
          Text("支持单行确定性替换；英文词默认按词边界匹配，避免误伤其他单词。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      HStack {
        Spacer()
        Button("取消") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button(isEditing ? "保存" : "添加规则", action: submit)
          .buttonStyle(.borderedProminent)
          .disabled(!canSubmit)
      }
    }
    .padding(24)
    .frame(width: 420)
    .onAppear {
      if let existing {
        fromText = existing.from
        toText = existing.to
      }
      focusedField = .from
    }
  }
}

// MARK: - 云端热词表（火山引擎自学习平台）

private struct CloudHotwordSettingsView: View {
  private static let volcengineConsoleURL = URL(
    string: "https://console.volcengine.com/speech/new/hot-word?projectName=default")!

  @State private var settings = AIServiceSettings.defaults
  @State private var selectedServiceID: UUID?
  @State private var boostingTableID = ""
  @State private var correctTableID = ""
  @State private var saveError: String?
  @State private var savedHint = false

  private var doubaoServices: [SpeechService] {
    settings.speechServices.filter { $0.provider == .doubao }
  }

  private var currentService: SpeechService? {
    if let selectedServiceID,
      let found = doubaoServices.first(where: { $0.id == selectedServiceID })
    {
      return found
    }
    if let active = settings.activeSpeechService, active.provider == .doubao {
      return active
    }
    return doubaoServices.first
  }

  private func reload() {
    guard let loaded = try? AIServiceStore.load() else { return }
    settings = loaded
    let target =
      (selectedServiceID.flatMap { id in loaded.speechServices.first { $0.id == id } })
      ?? loaded.activeSpeechService
      ?? loaded.speechServices.first
    selectedServiceID = target?.id
    boostingTableID = target?.boostingTableID ?? ""
    correctTableID = target?.correctTableID ?? ""
  }

  private func saveChanges() {
    guard let targetID = currentService?.id,
      let index = settings.speechServices.firstIndex(where: { $0.id == targetID })
    else { return }
    let trimmedBoosting = boostingTableID.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedCorrect = correctTableID.trimmingCharacters(in: .whitespacesAndNewlines)
    if settings.speechServices[index].boostingTableID == trimmedBoosting
      && settings.speechServices[index].correctTableID == trimmedCorrect
    {
      return
    }
    settings.speechServices[index].boostingTableID = trimmedBoosting
    settings.speechServices[index].correctTableID = trimmedCorrect
    do {
      try AIServiceStore.save(settings)
      saveError = nil
      savedHint = true
    } catch {
      saveError = "保存失败：\(error.localizedDescription)"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      SettingsCard("火山引擎云端词表") {
        if doubaoServices.count > 1, let current = currentService {
          SettingsRow("豆包语音服务") {
            Picker(
              "",
              selection: Binding(
                get: { current.id },
                set: { newID in
                  selectedServiceID = newID
                  if let svc = doubaoServices.first(where: { $0.id == newID }) {
                    boostingTableID = svc.boostingTableID
                    correctTableID = svc.correctTableID
                    savedHint = false
                  }
                }
              )
            ) {
              ForEach(doubaoServices) { svc in
                Text(svc.name).tag(svc.id)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
          }
          Divider().padding(.leading, 16)
        }

        SettingsRow {
          VStack(alignment: .leading, spacing: 2) {
            Text("热词表 ID（推荐）")
            Text("boosting_table_id")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } control: {
          TextField("在火山自学习平台创建后粘贴 ID", text: $boostingTableID)
            .textFieldStyle(.roundedBorder)
            .frame(width: 280)
            .onSubmit(saveChanges)
            .onChange(of: boostingTableID) {
              saveChanges()
            }
        }

        Divider().padding(.leading, 16)

        SettingsRow {
          VStack(alignment: .leading, spacing: 2) {
            Text("纠错表 ID（可选）")
            Text("correct_table_id · 一般用本地「替换」即可")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } control: {
          TextField("留空表示不使用", text: $correctTableID)
            .textFieldStyle(.roundedBorder)
            .frame(width: 280)
            .onSubmit(saveChanges)
            .onChange(of: correctTableID) {
              saveChanges()
            }
        }

        Divider().padding(.leading, 16)

        HStack(spacing: 12) {
          if let saveError {
            Text(saveError)
              .font(.caption)
              .foregroundStyle(.orange)
          } else if savedHint {
            Label("已自动保存到当前豆包配置", systemImage: "checkmark.circle.fill")
              .font(.caption)
              .foregroundStyle(.secondary)
          } else {
            Text("修改后自动保存；听写时与本地「词汇」叠加生效。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          Spacer(minLength: 8)

          Button {
            NSWorkspace.shared.open(Self.volcengineConsoleURL)
          } label: {
            Label("前往火山引擎控制台配置", systemImage: "arrow.up.right.square")
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
      }

      SettingsCard("本地词汇 vs 云端热词怎么选？") {
        VStack(alignment: .leading, spacing: 12) {
          guideItem(
            icon: "text.book.closed",
            title: "本地「词汇」（高频 30–50 词）",
            detail: "随每次请求直传、优先级最高、改完秒生效，且同时提供给 AI 润色。适合日常高频人名、正在做的项目名、产品名与自动学习收录的新词。"
          )
          Divider()
          guideItem(
            icon: "cloud",
            title: "火山「云端热词」（几百~上千行业词）",
            detail: "突破内联 ~100 tokens 上限，在声学识别阶段大范围提权，与本地词汇叠加生效。适合医疗、法律、技术栈、公司花名册或客户库等大型静态词库。"
          )
          Divider()
          guideItem(
            icon: "arrow.left.arrow.right",
            title: "本地「替换」（A → B 确定性规则）",
            detail: "上屏前本地 0 延迟强替换，不占热词额度。适合顽固同音误识别（如「沃克斯 → VoxKey」）和常用语音快捷短语（如「我的邮箱 → xxx@example.com」）。"
          )
        }
        .padding(16)
      }
    }
    .onAppear(perform: reload)
    .onReceive(NotificationCenter.default.publisher(for: AIServiceStore.didChangeNotification)) {
      _ in
      reload()
    }
  }

  private func guideItem(icon: String, title: String, detail: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: icon)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(width: 20, height: 20)
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.system(size: 13, weight: .semibold))
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
