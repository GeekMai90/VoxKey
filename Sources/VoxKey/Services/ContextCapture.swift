import AppKit
import ApplicationServices
import Carbon
import Foundation
import OSLog

private let contextLogger = Logger(subsystem: "com.geekmai.VoxKey", category: "context-capture")

struct PromptContextSnapshot: Sendable, Equatable {
  var selectedText: String = ""
  var clipboardText: String = ""
  var screenText: String = ""
  var vocabulary: [String] = []

  func dictionary() -> [PromptVariable: String] {
    [
      .selectedText: selectedText,
      .clipboard: clipboardText,
      .screen: screenText,
      .vocabulary: vocabulary.prefix(500).joined(separator: "\n"),
    ]
  }
}

/// 在按下听写快捷键时并行采集当前焦点窗口的文本上下文（光标前后内容、选中文本、窗口标题），
/// 用于注入豆包 ASR `dialog_ctx`，显著提升人名、项目名与专业术语识别准确率。
enum ContextCapture {
  static let enabledKey = "dictation.windowContext"

  static var isEnabled: Bool {
    if UserDefaults.standard.object(forKey: enabledKey) == nil {
      return true
    }
    return UserDefaults.standard.bool(forKey: enabledKey)
  }

  private static let maxTokenBudget = 800
  private static let maxBeforeChars = 300
  private static let maxAfterChars = 100
  private static let maxWindowNodes = 120
  private static let maxWindowDepth = 6
  private static let textTimeout: TimeInterval = 0.15
  private static let axMessagingTimeout: Float = 0.08

  private static let electronLock = NSLock()
  private nonisolated(unsafe) static var electronCache: [String: Bool] = [:]
  private nonisolated(unsafe) static var activationObserver: NSObjectProtocol?

  private static let configureAXTimeout: Void = {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axMessagingTimeout)
  }()

  static func isElectron(bundleURL: URL?) -> Bool {
    guard let url = bundleURL else { return false }
    electronLock.lock()
    if let cached = electronCache[url.path] {
      electronLock.unlock()
      return cached
    }
    electronLock.unlock()

    let framework = url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
    let result = FileManager.default.fileExists(atPath: framework.path)

    electronLock.lock()
    electronCache[url.path] = result
    electronLock.unlock()
    return result
  }

  private static func enableManualAccessibility(pid: pid_t) {
    AXUIElementSetAttributeValue(
      AXUIElementCreateApplication(pid),
      "AXManualAccessibility" as CFString,
      kCFBooleanTrue
    )
  }

  /// 应用启动时调用一次：切到 Electron 应用时提前开启 `AXManualAccessibility`，
  /// 避免开始听写瞬间首次读取辅助功能树返回空。
  @MainActor
  static func startPreparingElectronApps() {
    guard activationObserver == nil else { return }
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { note in
      guard isEnabled, AXIsProcessTrusted(),
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      else { return }
      let pid = app.processIdentifier
      let bundleURL = app.bundleURL
      DispatchQueue.global(qos: .utility).async {
        guard isElectron(bundleURL: bundleURL) else { return }
        _ = configureAXTimeout
        enableManualAccessibility(pid: pid)
      }
    }
  }

  @MainActor
  static func capture(
    frontmostApp: NSRunningApplication?,
    hotwords: [String],
    commandWords: VoiceCommandHotwords? = nil,
    includeWindowContext: Bool = isEnabled,
    modeID: UUID? = nil
  ) async -> SpeechContext {
    var capturedTexts: [String] = []
    if includeWindowContext, AXIsProcessTrusted(), let app = frontmostApp,
      app.processIdentifier != getpid()
    {
      let pid = app.processIdentifier
      let appName = app.localizedName ?? ""
      let bundleURL = app.bundleURL
      let texts = await firstResult(within: textTimeout) {
        let deadline = Date().addingTimeInterval(textTimeout)
        let electron = isElectron(bundleURL: bundleURL)
        return captureAccessibilityText(
          pid: pid, appName: appName, isElectron: electron, deadline: deadline)
      }
      capturedTexts = texts ?? []
    }

    let orderedHotwords: [String]
    if hotwords.isEmpty {
      orderedHotwords = []
    } else if !DictionaryStore.shared.entries.isEmpty {
      orderedHotwords = DictionaryStore.shared.prioritizedWords(
        forMode: modeID, matchingContext: capturedTexts)
    } else {
      orderedHotwords = hotwords
    }

    if let commandWords {
      return SpeechContext(hotwords: commandWords.merged(with: orderedHotwords), texts: capturedTexts)
    }
    let fitted = TokenEstimate.fitHotwords(orderedHotwords)
    if fitted.dropped > 0 {
      contextLogger.info(
        "Hotwords exceeded \(TokenEstimate.hotwordBudget)-token budget; kept \(fitted.kept.count), dropped \(fitted.dropped)"
      )
    }
    return SpeechContext(hotwords: fitted.kept, texts: capturedTexts)
  }

  /// 独立计时兜底：AX IPC 不响应 Swift Task 取消，超时后直接返回 nil，绝不拖慢录音与建连。
  private static func firstResult<T: Sendable>(
    within seconds: TimeInterval,
    _ operation: @escaping @Sendable () -> T
  ) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
      let gate = ResumeOnce(continuation)
      DispatchQueue.global(qos: .userInitiated).async {
        gate.resume(operation())
      }
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
        gate.resume(nil)
      }
    }
  }

  private static func captureAccessibilityText(
    pid: pid_t,
    appName: String,
    isElectron: Bool,
    deadline: Date
  ) -> [String] {
    _ = configureAXTimeout

    let appElement = AXUIElementCreateApplication(pid)
    if isElectron {
      enableManualAccessibility(pid: pid)
    }

    var items: [String] = []
    var windowTitle = ""

    let focusedWin = copyElement(appElement, attribute: kAXFocusedWindowAttribute as CFString)
    if let focusedWin {
      windowTitle = copyString(focusedWin, attribute: kAXTitleAttribute as CFString) ?? ""
    }

    var gotFocusedText = false
    if let focused = copyElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString) {
      if isSecureField(focused) {
        return []
      }
      // 优先通过参数化范围属性只读取光标附近几百字，避免在大文档中整篇拷贝 kAXValueAttribute。
      if let ranged = copyFocusedRangeContext(from: focused) {
        items.append(contentsOf: ranged)
        gotFocusedText = !items.isEmpty
      } else if let value = copyString(focused, attribute: kAXValueAttribute as CFString),
        !value.isEmpty
      {
        let ns = value as NSString
        if let range = copySelectedRange(focused),
          range.location >= 0,
          range.location <= ns.length
        {
          let beforeStart = max(0, range.location - maxBeforeChars)
          let before = ns.substring(
            with: NSRange(location: beforeStart, length: range.location - beforeStart)
          ).trimmingCharacters(in: .whitespacesAndNewlines)

          let selLen = min(range.length, ns.length - range.location)
          let selected =
            selLen > 0
            ? ns.substring(with: NSRange(location: range.location, length: selLen))
              .trimmingCharacters(in: .whitespacesAndNewlines)
            : ""

          let afterStart = min(ns.length, range.location + selLen)
          let afterLen = min(maxAfterChars, ns.length - afterStart)
          let after =
            afterLen > 0
            ? ns.substring(with: NSRange(location: afterStart, length: afterLen))
              .trimmingCharacters(in: .whitespacesAndNewlines)
            : ""

          if !before.isEmpty { items.append(before) }
          if !selected.isEmpty { items.append(selected) }
          if !after.isEmpty { items.append(after) }
          gotFocusedText = !items.isEmpty
        } else {
          let tail = String(value.suffix(maxBeforeChars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
          if !tail.isEmpty {
            items.append(tail)
            gotFocusedText = true
          }
        }
      }
    }

    if !gotFocusedText, let focusedWin {
      let visible = collectVisibleText(root: focusedWin, deadline: deadline)
      if !visible.isEmpty {
        items.append(visible)
      }
    }

    if !appName.isEmpty || !windowTitle.isEmpty {
      let header = [appName, windowTitle].filter { !$0.isEmpty }.joined(separator: " — ")
      items.insert(header, at: 0)
    }

    let deduplicated = deduplicateLines(items)
    return trimToTokenBudget(deduplicated, budget: maxTokenBudget)
  }

  /// 对上下文条目执行保序行级去重，去除重复的界面标签与冗余文本，节省 800-token 预算。
  static func deduplicateLines(_ items: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for item in items {
      var keptLines: [String] = []
      for rawLine in item.components(separatedBy: .newlines) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { continue }
        if seen.insert(line).inserted {
          keptLines.append(line)
        }
      }
      if !keptLines.isEmpty {
        result.append(keptLines.joined(separator: "\n"))
      }
    }
    return result
  }

  private static func isSecureField(_ element: AXUIElement) -> Bool {
    let secure = kAXSecureTextFieldSubrole as String
    return copyString(element, attribute: kAXSubroleAttribute as CFString) == secure
      || copyString(element, attribute: kAXRoleAttribute as CFString) == secure
  }

  private static func collectVisibleText(root: AXUIElement, deadline: Date) -> String {
    var chunks: [String] = []
    var visited = 0

    func walk(_ el: AXUIElement, depth: Int) {
      guard depth <= maxWindowDepth, visited < maxWindowNodes, Date() < deadline else { return }
      visited += 1

      if isSecureField(el) { return }
      let role = copyString(el, attribute: kAXRoleAttribute as CFString) ?? ""
      if role == "AXStaticText" || role == "AXTextField" || role == "AXTextArea" {
        if let val = copyString(el, attribute: kAXValueAttribute as CFString) {
          let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty && trimmed.count <= 200 {
            chunks.append(trimmed)
          }
        }
      }

      if let children = copyChildren(el) {
        for child in children {
          if visited >= maxWindowNodes { break }
          walk(child, depth: depth + 1)
        }
      }
    }

    walk(root, depth: 0)
    return chunks.joined(separator: "\n")
  }

  private static func trimToTokenBudget(_ items: [String], budget: Int) -> [String] {
    var result: [String] = []
    var used = 0
    for item in items {
      let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let cost = TokenEstimate.count(trimmed)
      if used + cost <= budget {
        result.append(trimmed)
        used += cost
      } else {
        let remaining = budget - used
        if remaining > 16 {
          result.append(String(trimmed.prefix(remaining)))
        }
        break
      }
    }
    return result
  }

  /// 选区语音编辑的文本采集结果。
  enum SelectionEditCaptureResult: Sendable, Equatable {
    case captured(text: String, didAutoSelectAll: Bool)
    case empty
    case secureField
    case unavailable
  }

  /// 标记由 VoxKey 合成的按键事件，避免被 HotKeys 自身 EventTap 误判为组合键冲突。
  static let syntheticEventUserData: Int64 = 0x564F_584B

  private static let maxSelectionEditChars = 12_000

  private static let nonTextAppBundleIDs: Set<String> = [
    "com.apple.finder",
    "com.apple.dock",
    "com.apple.loginwindow",
  ]

  /// 供「选区语音编辑」调用：
  /// 1. 若当前已有选中文本（部分选中或已全选），直接读取，不执行全选；
  /// 2. 若未选中任何文字且光标位于有内容的输入框内，自动全选输入框文本并读取（AX 优先，微信/Electron 等自动走 ⌘A + ⌘C 并立即还原剪贴板）。
  @MainActor
  static func captureSelectionOrSelectAll(frontmostApp: NSRunningApplication?) async
    -> SelectionEditCaptureResult
  {
    guard !IsSecureEventInputEnabled() else { return .secureField }
    guard AXIsProcessTrusted(), let app = frontmostApp,
      app.processIdentifier != getpid()
    else { return .unavailable }

    let pid = app.processIdentifier
    let bundleID = app.bundleIdentifier ?? ""
    let bundleURL = app.bundleURL

    enum AXInspection: Sendable {
      case selected(String)
      case autoSelectedAll(String)
      case emptyEditable
      case secure
      case nonEditable
      case needsClipboardFallback(canAutoSelectAll: Bool)
    }

    let inspection = await firstResult(within: 0.14) { () -> AXInspection in
      _ = configureAXTimeout
      let appElement = AXUIElementCreateApplication(pid)
      if isElectron(bundleURL: bundleURL) {
        enableManualAccessibility(pid: pid)
      }
      guard let focused = copyElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString)
      else {
        return .needsClipboardFallback(canAutoSelectAll: !nonTextAppBundleIDs.contains(bundleID))
      }
      if isSecureField(focused) {
        return .secure
      }

      // 1. 已有选中文本（含已全选）→ 直接返回，不重复执行全选
      if let selected = copyString(focused, attribute: kAXSelectedTextAttribute as CFString),
        !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        return .selected(String(selected.prefix(maxSelectionEditChars)))
      }
      if let value = copyString(focused, attribute: kAXValueAttribute as CFString),
        let range = copySelectedRange(focused),
        range.length > 0
      {
        let ns = value as NSString
        if range.location >= 0, range.location < ns.length {
          let len = min(range.length, ns.length - range.location)
          let slice = ns.substring(with: NSRange(location: range.location, length: len))
          if !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .selected(String(slice.prefix(maxSelectionEditChars)))
          }
        }
      }

      let editable = isEditableTextElement(focused)
      // 2. 原生可读写输入框：若读到 kAXValueAttribute，直接判断是否为空或通过 AX 选中全部文本（零剪贴板触碰）
      if let value = copyString(focused, attribute: kAXValueAttribute as CFString), editable {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
          return .emptyEditable
        }
        let ns = value as NSString
        if selectAllViaAX(focused, length: ns.length) {
          return .autoSelectedAll(String(value.prefix(maxSelectionEditChars)))
        }
        return .needsClipboardFallback(canAutoSelectAll: true)
      }

      if !editable && !isWebOrCustomContainer(focused) {
        return .nonEditable
      }
      return .needsClipboardFallback(canAutoSelectAll: !nonTextAppBundleIDs.contains(bundleID))
    } ?? .needsClipboardFallback(canAutoSelectAll: !nonTextAppBundleIDs.contains(bundleID))

    switch inspection {
    case .selected(let text):
      return .captured(text: text, didAutoSelectAll: false)
    case .autoSelectedAll(let text):
      return .captured(text: text, didAutoSelectAll: true)
    case .emptyEditable:
      return .empty
    case .secure:
      return .secureField
    case .nonEditable:
      return .empty
    case .needsClipboardFallback(let canAutoSelectAll):
      return await captureViaClipboard(pid: pid, allowSelectAll: canAutoSelectAll)
    }
  }

  private static func isEditableTextElement(_ element: AXUIElement) -> Bool {
    let role = copyString(element, attribute: kAXRoleAttribute as CFString) ?? ""
    if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) {
      return true
    }
    var settable = DarwinBoolean(false)
    if AXUIElementIsAttributeSettable(
      element, kAXSelectedTextAttribute as CFString, &settable) == .success,
      settable.boolValue
    {
      return true
    }
    if AXUIElementIsAttributeSettable(
      element, kAXValueAttribute as CFString, &settable) == .success,
      settable.boolValue
    {
      return true
    }
    return false
  }

  private static func isWebOrCustomContainer(_ element: AXUIElement) -> Bool {
    let role = copyString(element, attribute: kAXRoleAttribute as CFString) ?? ""
    return ["AXWebArea", "AXGroup", "AXScrollArea", "AXUnknown", "AXApplication"].contains(role)
  }

  private static func selectAllViaAX(_ element: AXUIElement, length: Int) -> Bool {
    guard length > 0 else { return false }
    var fullRange = CFRange(location: 0, length: length)
    guard let axValue = AXValueCreate(.cfRange, &fullRange) else { return false }
    guard
      AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axValue)
        == .success
    else { return false }
    if let verified = copySelectedRange(element), verified.length > 0 {
      return true
    }
    if let selected = copyString(element, attribute: kAXSelectedTextAttribute as CFString),
      !selected.isEmpty
    {
      return true
    }
    return false
  }

  @MainActor
  private static func captureViaClipboard(pid: pid_t, allowSelectAll: Bool) async
    -> SelectionEditCaptureResult
  {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      !IsSecureEventInputEnabled()
    else { return .unavailable }

    let board = NSPasteboard.general
    let saved = snapshotPasteboard(board)
    defer {
      restorePasteboard(saved, on: board)
    }

    // 1. 先尝试 ⌘C 检测是否已有选中文本（部分选中或已全选），绝不改动现有选区
    if let existing = await copySelectionWithCommandC(board: board, pid: pid),
      !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return .captured(
        text: String(existing.prefix(maxSelectionEditChars)),
        didAutoSelectAll: false
      )
    }

    guard allowSelectAll,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      !IsSecureEventInputEnabled()
    else { return .empty }

    // 2. 未选中任何文本 → 发送 ⌘A 自动全选输入框文本，再 ⌘C 读取
    guard await postCommandKey(virtualKey: 0x00) else { return .unavailable }  // 'A'
    try? await Task.sleep(for: .milliseconds(55))
    guard !Task.isCancelled,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      !IsSecureEventInputEnabled()
    else { return .unavailable }

    if let allText = await copySelectionWithCommandC(board: board, pid: pid),
      !allText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return .captured(
        text: String(allText.prefix(maxSelectionEditChars)),
        didAutoSelectAll: true
      )
    }
    return .empty
  }

  @MainActor
  private static func copySelectionWithCommandC(board: NSPasteboard, pid: pid_t) async -> String? {
    let beforeCount = board.changeCount
    guard await postCommandKey(virtualKey: 0x08) else { return nil }  // 'C'
    let deadline = ContinuousClock.now + .milliseconds(140)
    while ContinuousClock.now < deadline {
      if board.changeCount != beforeCount {
        return board.string(forType: .string)
      }
      if Task.isCancelled || NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
        return nil
      }
      try? await Task.sleep(for: .milliseconds(15))
    }
    return board.changeCount != beforeCount ? board.string(forType: .string) : nil
  }

  @MainActor
  private static func postCommandKey(virtualKey: CGKeyCode) async -> Bool {
    guard let source = CGEventSource(stateID: .privateState),
      let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true),
      let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
      let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false),
      let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)
    else { return false }

    cmdDown.flags = .maskCommand
    keyDown.flags = .maskCommand
    keyUp.flags = .maskCommand
    cmdUp.flags = []

    for ev in [cmdDown, keyDown, keyUp, cmdUp] {
      ev.setIntegerValueField(.eventSourceUserData, value: syntheticEventUserData)
    }

    cmdDown.post(tap: .cghidEventTap)
    try? await Task.sleep(for: .milliseconds(8))
    keyDown.post(tap: .cghidEventTap)
    try? await Task.sleep(for: .milliseconds(8))
    keyUp.post(tap: .cghidEventTap)
    try? await Task.sleep(for: .milliseconds(8))
    cmdUp.post(tap: .cghidEventTap)
    return true
  }

  private static func snapshotPasteboard(
    _ board: NSPasteboard, maxTotalBytes: Int = 5 * 1024 * 1024
  ) -> [[(NSPasteboard.PasteboardType, Data)]] {
    guard let items = board.pasteboardItems, !items.isEmpty else { return [] }
    var totalBytes = 0
    var snapshot: [[(NSPasteboard.PasteboardType, Data)]] = []
    for item in items {
      var entries: [(NSPasteboard.PasteboardType, Data)] = []
      for type in item.types {
        guard let data = item.data(forType: type) else { continue }
        if totalBytes + data.count > maxTotalBytes { continue }
        totalBytes += data.count
        entries.append((type, data))
      }
      if !entries.isEmpty { snapshot.append(entries) }
    }
    return snapshot
  }

  private static func restorePasteboard(
    _ saved: [[(NSPasteboard.PasteboardType, Data)]], on board: NSPasteboard
  ) {
    board.clearContents()
    if !saved.isEmpty {
      board.writeObjects(
        saved.map { entries in
          let item = NSPasteboardItem()
          for (type, data) in entries { item.setData(data, forType: type) }
          return item
        })
    }
  }

  /// 读取当前前台应用的光标选中文本（绝不读取密码框），用于提示词 `{{selected_text}}` 与快速问答选区上下文。
  @MainActor
  static func captureSelectedText(
    frontmostApp: NSRunningApplication?,
    maxChars: Int = 4000
  ) async -> String {
    guard AXIsProcessTrusted(), let app = frontmostApp,
      app.processIdentifier != getpid()
    else { return "" }
    let pid = app.processIdentifier
    let bundleURL = app.bundleURL
    let limit = max(200, maxChars)
    let text = await firstResult(within: 0.12) {
      _ = configureAXTimeout
      let appElement = AXUIElementCreateApplication(pid)
      if isElectron(bundleURL: bundleURL) {
        enableManualAccessibility(pid: pid)
      }
      guard let focused = copyElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString),
        !isSecureField(focused)
      else { return "" }
      if let selected = copyString(focused, attribute: kAXSelectedTextAttribute as CFString),
        !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        return String(selected.prefix(limit))
      }
      if let value = copyString(focused, attribute: kAXValueAttribute as CFString),
        let range = copySelectedRange(focused),
        range.length > 0
      {
        let ns = value as NSString
        if range.location >= 0, range.location < ns.length {
          let len = min(range.length, ns.length - range.location)
          return String(ns.substring(with: NSRange(location: range.location, length: len)).prefix(limit))
        }
      }
      return ""
    }
    return text ?? ""
  }

  /// 读取当前剪贴板纯文本（忽略瞬时粘贴板标记），用于提示词 `{{clipboard_context}}` 变量。
  @MainActor
  static func captureClipboardText() -> String {
    let pb = NSPasteboard.general
    let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    if pb.types?.contains(transient) == true { return "" }
    guard let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !text.isEmpty
    else { return "" }
    return String(text.prefix(4000))
  }

  private static let browserBundleIDs: Set<String> = [
    "com.apple.Safari",
    "com.apple.SafariTechnologyPreview",
    "com.google.Chrome",
    "com.google.Chrome.canary",
    "company.thebrowser.Browser",
    "com.brave.Browser",
    "com.microsoft.edgemac",
    "org.chromium.Chromium",
    "com.vivaldi.Vivaldi",
    "org.mozilla.firefox",
    "app.zen-browser.zen",
    "ai.perplexity.comet",
    "com.kagi.kagimacOS",
  ]

  /// 快速通过辅助功能树读取当前浏览器前台标签页 URL，用于按网站 URL 自动匹配模式。
  @MainActor
  static func captureActiveBrowserURL(frontmostApp: NSRunningApplication?) async -> String? {
    guard AXIsProcessTrusted(), let app = frontmostApp,
      let bundle = app.bundleIdentifier,
      browserBundleIDs.contains(bundle),
      app.processIdentifier != getpid()
    else { return nil }
    let pid = app.processIdentifier
    return await firstResult(within: 0.10) {
      let deadline = Date().addingTimeInterval(0.10)
      return extractBrowserURL(pid: pid, deadline: deadline)
    } ?? nil
  }

  private static func extractBrowserURL(pid: pid_t, deadline: Date) -> String? {
    _ = configureAXTimeout
    let appElement = AXUIElementCreateApplication(pid)
    guard let win = copyElement(appElement, attribute: kAXFocusedWindowAttribute as CFString) else {
      return nil
    }
    if let doc = copyString(win, attribute: kAXDocumentAttribute as CFString),
      looksLikeWebURL(doc)
    {
      return doc
    }
    if let focused = copyElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString),
      let url = copyURLString(focused)
    {
      return url
    }
    return findBrowserURLInTree(root: win, deadline: deadline)
  }

  private static func findBrowserURLInTree(root: AXUIElement, deadline: Date) -> String? {
    var visited = 0
    func walk(_ el: AXUIElement, depth: Int) -> String? {
      guard depth <= 8, visited < 140, Date() < deadline else { return nil }
      visited += 1
      let role = copyString(el, attribute: kAXRoleAttribute as CFString) ?? ""
      if role == "AXWebArea", let url = copyURLString(el) {
        return url
      }
      if role == "AXTextField" {
        let desc = (copyString(el, attribute: kAXDescriptionAttribute as CFString) ?? "").lowercased()
        let subrole = (copyString(el, attribute: kAXSubroleAttribute as CFString) ?? "").lowercased()
        if desc.contains("address") || desc.contains("url") || desc.contains("地址")
          || subrole.contains("url")
        {
          if let val = copyString(el, attribute: kAXValueAttribute as CFString),
            looksLikeWebURL(val)
          {
            return val
          }
        }
      }
      if let children = copyChildren(el) {
        for child in children {
          if let found = walk(child, depth: depth + 1) {
            return found
          }
        }
      }
      return nil
    }
    return walk(root, depth: 0)
  }

  private static func copyFocusedRangeContext(from focused: AXUIElement) -> [String]? {
    guard let range = copySelectedRange(focused), range.location >= 0 else { return nil }
    var countRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        focused, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
      let totalChars = (countRef as? NSNumber)?.intValue,
      totalChars > 0,
      range.location <= totalChars
    else { return nil }

    let beforeStart = max(0, range.location - maxBeforeChars)
    let selLen = min(range.length, totalChars - range.location)
    let afterStart = min(totalChars, range.location + selLen)
    let afterLen = min(maxAfterChars, totalChars - afterStart)
    let windowLength = (afterStart + afterLen) - beforeStart
    guard windowLength > 0 else { return [] }

    var cfRange = CFRange(location: beforeStart, length: windowLength)
    guard let axRange = AXValueCreate(.cfRange, &cfRange) else { return nil }
    var valueRef: CFTypeRef?
    guard
      AXUIElementCopyParameterizedAttributeValue(
        focused, kAXStringForRangeParameterizedAttribute as CFString, axRange, &valueRef)
        == .success,
      let slice = valueRef as? String
    else { return nil }

    let ns = slice as NSString
    let relCursor = min(range.location - beforeStart, ns.length)
    let before = ns.substring(with: NSRange(location: 0, length: relCursor))
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let relSelLen = min(selLen, max(0, ns.length - relCursor))
    let selected =
      relSelLen > 0
      ? ns.substring(with: NSRange(location: relCursor, length: relSelLen))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      : ""
    let relAfterStart = min(ns.length, relCursor + relSelLen)
    let after =
      relAfterStart < ns.length
      ? ns.substring(from: relAfterStart).trimmingCharacters(in: .whitespacesAndNewlines)
      : ""

    var parts: [String] = []
    if !before.isEmpty { parts.append(before) }
    if !selected.isEmpty { parts.append(selected) }
    if !after.isEmpty { parts.append(after) }
    return parts
  }

  private static func copyURLString(_ element: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &value) == .success,
      let ref = value
    else { return nil }
    if let url = ref as? URL {
      return looksLikeWebURL(url.absoluteString) ? url.absoluteString : nil
    }
    if let str = ref as? String {
      return looksLikeWebURL(str) ? str : nil
    }
    return nil
  }

  private static func looksLikeWebURL(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if t.hasPrefix("http://") || t.hasPrefix("https://") { return true }
    if t.contains(" ") || !t.contains(".") { return false }
    return t.count >= 4 && t.count <= 2048
  }

  private static func copyElement(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
      let ref = value,
      CFGetTypeID(ref) == AXUIElementGetTypeID()
    else { return nil }
    return (ref as! AXUIElement)
  }

  private static func copyString(_ element: AXUIElement, attribute: CFString) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
      let str = value as? String
    else { return nil }
    return str
  }

  private static func copySelectedRange(_ element: AXUIElement) -> CFRange? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
      let ref = value,
      CFGetTypeID(ref) == AXValueGetTypeID()
    else { return nil }
    var range = CFRange()
    guard AXValueGetValue(ref as! AXValue, .cfRange, &range) else { return nil }
    return range
  }

  private static func copyChildren(_ element: AXUIElement) -> [AXUIElement]? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
      let arr = value as? [AXUIElement]
    else { return nil }
    return arr
  }
}

private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T?, Never>?

  init(_ continuation: CheckedContinuation<T?, Never>) {
    self.continuation = continuation
  }

  func resume(_ value: T?) {
    lock.lock()
    let c = continuation
    continuation = nil
    lock.unlock()
    c?.resume(returning: value)
  }
}
