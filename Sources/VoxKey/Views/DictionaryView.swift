import SwiftUI
import UniformTypeIdentifiers

struct DictionaryView: View {
  enum FilterTab: String, CaseIterable, Identifiable {
    case all = "所有"
    case auto = "自动添加"
    case manual = "手动添加"

    var id: String { rawValue }
  }

  @State private var store = DictionaryStore.shared
  @Namespace private var filterSelection
  @State private var activeTab: FilterTab = .all
  @State private var searchText = ""
  @State private var showingAddSheet = false
  @State private var showingAutoLearnPopover = false
  @State private var hoveredID: UUID?

  private var filteredEntries: [DictionaryEntry] {
    store.entries.filter { entry in
      switch activeTab {
      case .all: break
      case .auto: if entry.source != .auto { return false }
      case .manual: if entry.source != .manual { return false }
      }
      if !searchText.isEmpty {
        return entry.word.localizedCaseInsensitiveContains(searchText)
      }
      return true
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        if filteredEntries.isEmpty {
          emptyState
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
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 16)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
      filterBar
        .padding(.leading, PageLayout.horizontalPadding)
        .padding(.top, 16)
    }
    .background(.background)
    .largeToolbarTitle("词典")
    .searchable(text: $searchText, placement: .toolbar, prompt: "搜索词典")
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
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
          showingAddSheet = true
        } label: {
          Label("新词", systemImage: "plus")
        }
        .help("添加新词")
      }
    }
    .sheet(isPresented: $showingAddSheet) {
      AddWordSheet(store: store)
    }
  }

  // 内容区的 segmented Picker 自带底板，改用一层系统玻璃承载所有筛选项。
  private var filterBar: some View {
    let tabs = FilterTab.allCases
    return HStack(spacing: 0) {
      ForEach(tabs.enumerated(), id: \.element.id) { index, tab in
        Button {
          activeTab = tab
        } label: {
          Text(tab.rawValue)
            .font(.system(size: 13))
            .foregroundStyle(.primary.opacity(0.7))
            .frame(width: 73, height: 28)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background {
          if activeTab == tab {
            Capsule()
              .fill(Color.primary.opacity(0.1))
              .matchedGeometryEffect(id: "selection", in: filterSelection)
          }
        }

        if index + 1 < tabs.count {
          Rectangle()
            .fill(Color.primary.opacity(0.06))
            .frame(width: 1, height: 20)
            .frame(width: 3.5)
            .opacity(tab == activeTab || tabs[index + 1] == activeTab ? 0 : 1)
        }
      }
    }
    .animation(.snappy(duration: 0.2), value: activeTab)
    .padding(4)
    .glassEffect(.regular, in: Capsule())
    .accessibilityRepresentation {
      Picker("筛选", selection: $activeTab) {
        ForEach(FilterTab.allCases) { Text($0.rawValue).tag($0) }
      }
      .pickerStyle(.segmented)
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
    .onHover { hovering in
      hoveredID = hovering ? entry.id : (hoveredID == entry.id ? nil : hoveredID)
    }
    .contextMenu {
      Button("复制") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.word, forType: .string)
      }
      Button("移除", role: .destructive) {
        store.remove(entry.id)
      }
    }
  }

  private var emptyState: some View {
    VStack(spacing: 10) {
      Image(systemName: searchText.isEmpty ? "text.book.closed" : "magnifyingglass")
        .font(.system(size: 28))
        .foregroundStyle(.tertiary)
      Text(
        searchText.isEmpty
          ? (activeTab == .auto ? "还没有自动学习的词汇" : "词典还是空的")
          : "没有匹配的词汇"
      )
      .font(.headline)
      .foregroundStyle(.secondary)
      Text(
        searchText.isEmpty
          ? (activeTab == .auto
            ? "语音输入后在输入框里手动修正同一词汇 \(store.autoLearnThreshold) 次，VoxKey 会自动收录到这里。"
            : "点击右上角「+」添加人名、产品名或专业术语，听写时会优先识别。")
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

private struct AddWordSheet: View {
  let store: DictionaryStore
  @Environment(\.dismiss) private var dismiss
  @State private var input = ""
  @State private var aliasesInput = ""
  @State private var importMessage: String?
  @FocusState private var isFocused: Bool

  private var trimmed: String {
    input.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var parsedAliases: [String] {
    aliasesInput
      .components(separatedBy: CharacterSet(charactersIn: ",，/、\n"))
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  private var canAdd: Bool {
    guard !trimmed.isEmpty && trimmed.count <= DictionaryStore.maxWordLength else { return false }
    if store.contains(trimmed) {
      return !parsedAliases.isEmpty
    }
    return true
  }

  private func submit() {
    guard canAdd else { return }
    if store.add(trimmed, aliases: parsedAliases, source: .manual) {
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
      Text("添加到词典")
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
        } else if store.contains(trimmed) {
          Text(parsedAliases.isEmpty ? "该词汇已在词典中，可填写误识别词补充替换规则" : "将为已有词条补充替换规则")
            .font(.caption)
            .foregroundStyle(parsedAliases.isEmpty ? .orange : .secondary)
        } else {
          Text("填写误识别词后，听写上屏前会在本地 0 延迟自动替换为目标正词。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      HStack {
        Button(action: importCSV) {
          Label("导入 CSV", systemImage: "square.and.arrow.up")
        }

        Spacer()

        Button("取消") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button("添加词汇", action: submit)
          .buttonStyle(.borderedProminent)
          .disabled(!canAdd)
      }
    }
    .padding(24)
    .frame(width: 420)
    .onAppear { isFocused = true }
  }
}
