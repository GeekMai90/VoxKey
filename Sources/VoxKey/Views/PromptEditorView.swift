import AppKit
import SwiftUI

@MainActor
final class PromptTextEditorController: ObservableObject {
  fileprivate weak var textView: HighlightingPromptTextView?

  func focus() {
    guard let textView else { return }
    textView.window?.makeFirstResponder(textView)
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    textView.scroll(.zero)
  }

  func toggle(_ variable: PromptVariable) {
    guard let textView else { return }
    if PromptVariable.variables(in: textView.string).contains(variable) {
      textView.removeVariable(variable)
    } else {
      textView.insertVariable(variable)
    }
  }
}

private struct HighlightingPromptTextEditor: NSViewRepresentable {
  @Binding var text: String
  let controller: PromptTextEditorController

  func makeCoordinator() -> Coordinator {
    Coordinator(text: $text)
  }

  func makeNSView(context: Context) -> NSScrollView {
    let textView = HighlightingPromptTextView.make()
    textView.delegate = context.coordinator
    textView.setText(text)
    controller.textView = textView

    let scrollView = NSScrollView()
    scrollView.automaticallyAdjustsContentInsets = false
    scrollView.contentInsets = NSEdgeInsetsZero
    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.borderType = .noBorder
    scrollView.documentView = textView
    DispatchQueue.main.async { textView.scroll(.zero) }
    return scrollView
  }

  func updateNSView(_ scrollView: NSScrollView, context: Context) {
    context.coordinator.text = $text
    guard let textView = scrollView.documentView as? HighlightingPromptTextView else { return }
    controller.textView = textView
    if textView.string != text {
      textView.setText(text)
    }
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var text: Binding<String>

    init(text: Binding<String>) {
      self.text = text
    }

    func textDidChange(_ notification: Notification) {
      guard let textView = notification.object as? HighlightingPromptTextView else { return }
      textView.refreshHighlighting()
      text.wrappedValue = textView.string
    }
  }
}

private final class HighlightingPromptTextView: NSTextView {
  private static let baseFont = NSFont.systemFont(ofSize: 13.5)
  private static let variableFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .medium)

  static func make() -> HighlightingPromptTextView {
    let storage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    storage.addLayoutManager(layoutManager)
    let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    container.widthTracksTextView = true
    layoutManager.addTextContainer(container)

    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 4.5

    let tv = HighlightingPromptTextView(frame: .zero, textContainer: container)
    tv.minSize = .zero
    tv.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textContainerInset = NSSize(width: 14, height: 14)
    tv.drawsBackground = false
    tv.isRichText = false
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.allowsUndo = true
    tv.font = baseFont
    tv.textColor = .labelColor
    tv.defaultParagraphStyle = paragraph
    tv.typingAttributes = [
      .font: baseFont,
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: paragraph,
    ]
    return tv
  }

  func setText(_ newValue: String) {
    string = newValue
    refreshHighlighting()
  }

  func insertVariable(_ variable: PromptVariable) {
    let range = selectedRange()
    let placeholder = variable.placeholder
    if shouldChangeText(in: range, replacementString: placeholder) {
      textStorage?.replaceCharacters(in: range, with: placeholder)
      didChangeText()
      let newPos = range.location + (placeholder as NSString).length
      setSelectedRange(NSRange(location: newPos, length: 0))
    }
    window?.makeFirstResponder(self)
  }

  func removeVariable(_ variable: PromptVariable) {
    let matches = PromptVariable.matches(in: string).filter { $0.variable == variable }
    guard !matches.isEmpty else { return }
    for match in matches.reversed() {
      if shouldChangeText(in: match.range, replacementString: "") {
        textStorage?.replaceCharacters(in: match.range, with: "")
      }
    }
    didChangeText()
    window?.makeFirstResponder(self)
  }

  func refreshHighlighting() {
    guard let layoutManager else { return }
    let fullRange = NSRange(location: 0, length: (string as NSString).length)
    layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
    layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
    layoutManager.removeTemporaryAttribute(.font, forCharacterRange: fullRange)

    let highlightBG = NSColor.controlAccentColor.withAlphaComponent(0.14)
    let highlightFG = NSColor.controlAccentColor

    for match in PromptVariable.matches(in: string) {
      layoutManager.addTemporaryAttributes(
        [
          .backgroundColor: highlightBG,
          .foregroundColor: highlightFG,
          .font: Self.variableFont,
        ],
        forCharacterRange: match.range
      )
    }
  }
}

// MARK: - Modal Prompt Editor

struct PromptEditorSheet: View {
  enum Mode: Identifiable {
    case add
    case edit(PromptItem)

    var id: String {
      switch self {
      case .add: "add"
      case .edit(let item): item.id.uuidString
      }
    }
  }

  let mode: Mode
  let onSave: (PromptItem) -> Void
  let onDelete: ((PromptItem) -> Void)?
  let onDismiss: () -> Void

  @State private var title: String
  @State private var content: String
  @State private var showingDeleteConfirm = false
  @StateObject private var controller = PromptTextEditorController()
  @FocusState private var isTitleFocused: Bool

  private var editingItem: PromptItem? {
    if case .edit(let item) = mode { return item }
    return nil
  }

  private var isAdding: Bool { editingItem == nil }

  private var canDelete: Bool {
    guard let item = editingItem else { return false }
    return !item.isBuiltInDefault && onDelete != nil
  }

  private var usedVariables: Set<PromptVariable> {
    PromptVariable.variables(in: content)
  }

  private var showsTemplates: Bool {
    guard isAdding else { return false }
    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty
      || trimmed == PromptTemplate.starterText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isSaveDisabled: Bool {
    title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  init(
    mode: Mode,
    onSave: @escaping (PromptItem) -> Void,
    onDelete: ((PromptItem) -> Void)? = nil,
    onDismiss: @escaping () -> Void
  ) {
    self.mode = mode
    self.onSave = onSave
    self.onDelete = onDelete
    self.onDismiss = onDismiss
    switch mode {
    case .add:
      _title = State(initialValue: "")
      _content = State(initialValue: PromptTemplate.starterText)
    case .edit(let item):
      _title = State(initialValue: item.title)
      _content = State(initialValue: item.content)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      // Header
      HStack(spacing: 12) {
        TextField("提示词名称", text: $title)
          .textFieldStyle(.plain)
          .font(.system(size: 16, weight: .semibold))
          .focused($isTitleFocused)

        Spacer(minLength: 8)

        if editingItem?.isBuiltInDefault == true,
          content.trimmingCharacters(in: .whitespacesAndNewlines)
            != PromptTemplate.defaultTranscriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        {
          Button("恢复默认") {
            content = PromptTemplate.defaultTranscriptionText
          }
          .buttonStyle(.plain)
          .font(.caption.weight(.medium))
          .foregroundStyle(Color.accentColor)
        }

        Button {
          onDismiss()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 26)
            .background(Color.primary.opacity(0.07), in: Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("关闭")
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)

      Divider()

      if showsTemplates {
        HStack(spacing: 8) {
          Text("从模板开始")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(PromptTemplate.all) { template in
                Button(template.title) {
                  if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    title = template.title
                  }
                  content = template.content
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
              }
            }
          }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        Divider()
      }

      // Main Editor
      HighlightingPromptTextEditor(text: $content, controller: controller)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45))

      Divider()

      // Variable Insertion Bar
      HStack(spacing: 10) {
        HStack(spacing: 4) {
          Text("添加")
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.secondary)
          InfoPopoverButton(
            "点击将变量插入光标处（如 {{screen_context}}），再次点击移除。发给大模型时，VoxKey 仅附带提示词中实际引用的系统上下文。",
            title: "提示词变量"
          )
        }

        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 7) {
            ForEach(PromptVariable.allCases) { variable in
              let isAdded = usedVariables.contains(variable)
              Button {
                controller.toggle(variable)
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: isAdded ? "checkmark" : "plus")
                    .font(.system(size: 10, weight: .bold))
                  Text(variable.title)
                    .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                  isAdded
                    ? Color.accentColor.opacity(0.13)
                    : Color(nsColor: .controlBackgroundColor),
                  in: Capsule()
                )
                .overlay(
                  Capsule()
                    .strokeBorder(
                      isAdded
                        ? Color.accentColor.opacity(0.35)
                        : Color.primary.opacity(0.1),
                      lineWidth: 0.75
                    )
                )
                .foregroundStyle(isAdded ? Color.accentColor : .primary)
              }
              .buttonStyle(.plain)
              .help(isAdded ? "点击从提示词中移除 \(variable.placeholder)" : variable.helpText)
            }
          }
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 11)

      Divider()

      // Footer
      HStack {
        if canDelete {
          Button("删除", role: .destructive) {
            showingDeleteConfirm = true
          }
          .buttonStyle(.bordered)
          .controlSize(.regular)
        }

        Spacer(minLength: 0)

        Button("存储") {
          save()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .disabled(isSaveDisabled)
        .keyboardShortcut(.return, modifiers: .command)
        .help("保存提示词 (⌘↩)")
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 12)
    }
    .frame(width: 660, height: 560)
    .background(Color(nsColor: .windowBackgroundColor))
    .onAppear {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        if isAdding {
          isTitleFocused = true
        } else {
          controller.focus()
        }
      }
    }
    .alert("删除这条提示词？", isPresented: $showingDeleteConfirm) {
      Button("取消", role: .cancel) {}
      Button("删除", role: .destructive) {
        if let item = editingItem {
          onDelete?(item)
          onDismiss()
        }
      }
    } message: {
      Text("使用该提示词的模式将自动回退到“默认转写”。")
    }
  }

  private func save() {
    let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let item: PromptItem
    switch mode {
    case .add:
      item = PromptItem(title: cleanedTitle, content: content)
    case .edit(let existing):
      item = PromptItem(
        id: existing.id,
        title: cleanedTitle,
        content: content,
        isBuiltInDefault: existing.isBuiltInDefault
      )
    }
    onSave(item)
    onDismiss()
  }
}
