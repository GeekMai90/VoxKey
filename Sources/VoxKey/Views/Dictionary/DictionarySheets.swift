import AppKit
import SwiftUI
import UniformTypeIdentifiers
// MARK: - 词汇新增/编辑弹窗

struct WordEditorSheet: View {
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

struct ReplacementRuleSheet: View {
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

struct CloudHotwordSettingsView: View {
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
