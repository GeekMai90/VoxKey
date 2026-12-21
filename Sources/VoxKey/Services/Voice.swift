import AVFoundation
import Carbon
import OSLog
import SwiftUI

private let insertionLogger = Logger(subsystem: "com.geekmai.VoxKey", category: "text-insertion")
private let performanceLogger = Logger(
  subsystem: "com.geekmai.VoxKey", category: "voice-performance")

enum TextInsertionOutcome: Equatable {
  case inserted
  case unavailable
  case unconfirmed
}

enum InsertionFallbackCopy {
  static let enabledKey = "dictation.autoCopyOnInsertionFailure"

  static var isEnabled: Bool {
    if UserDefaults.standard.object(forKey: enabledKey) == nil {
      return true
    }
    return UserDefaults.standard.bool(forKey: enabledKey)
  }

  /// 上屏失败或未确认时，直接写入系统剪贴板（不标记 transient、不自动还原），方便切回窗口直接 ⌘V。
  @MainActor
  @discardableResult
  static func copyToPasteboard(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    let pb = NSPasteboard.general
    pb.clearContents()
    return pb.setString(text, forType: .string)
  }
}

enum VoicePhase: Equatable {
  case idle
  case preparingMicrophone
  case recording
  case processing
}

private enum InsertionVerification {
  case inserted
  case unchanged
  case unknown
}

@MainActor final class Destination {
  private static let transientPasteboardType = NSPasteboard.PasteboardType(
    "org.nspasteboard.TransientType")
  private(set) var insertionMethod = "辅助功能"
  let pid: pid_t
  let bundle: String
  let isElectron: Bool
  let element: AXUIElement?
  init() {
    let front = NSWorkspace.shared.frontmostApplication
    pid = front?.processIdentifier ?? 0
    bundle = front?.bundleIdentifier ?? ""
    isElectron = ContextCapture.isElectron(bundleURL: front?.bundleURL)
    element = pid == getpid() || !AXIsProcessTrusted() ? nil : Self.focus(pid)
  }
  static func focus(_ pid: pid_t) -> AXUIElement? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as CFString, &value)
        == .success,
      let value, CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }
  var secure: Bool {
    guard let element else { return false }
    var role: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &role)
    return role as? String == kAXSecureTextFieldSubrole
  }
  var isSearchField: Bool {
    guard let element else { return false }
    var subrole: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
    return subrole as? String == kAXSearchFieldSubrole
  }
  func insert(_ text: String) async -> TextInsertionOutcome {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
      insertionLogger.error("Frontmost app changed for \(self.bundle, privacy: .public)")
      return .unavailable
    }
    guard let targetElement = Self.focus(pid) ?? element, !Self.isSecure(targetElement) else {
      insertionLogger.error("No valid focused input target for \(self.bundle, privacy: .public)")
      return .unavailable
    }
    let previousValue = Self.stringAttribute(kAXValueAttribute as CFString, of: targetElement)
    // Codex 及 Electron 应用的编辑器常报告 AX 写入成功但不更新正文，直接走粘贴可省去 100ms 试探。
    if bundle == "com.openai.codex" || isElectron {
      return await pasteFallback(text, in: targetElement, previousValue: previousValue)
    }
    let axStatus = AXUIElementSetAttributeValue(
      targetElement, kAXSelectedTextAttribute as CFString, text as CFString)
    if axStatus == .success {
      if previousValue == nil {
        // 目标输入框不通过 kAXValue 暴露正文，AX 已返回成功，不再误报未确认。
        insertionLogger.info("AX insertion succeeded (unreadable value) for \(self.bundle, privacy: .public)")
        return .inserted
      }
      if Self.verifyInsertion(text, previousValue: previousValue, in: targetElement) == .inserted {
        return .inserted
      }
      try? await Task.sleep(for: .milliseconds(100))
      guard !Task.isCancelled else { return .unconfirmed }
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
        insertionLogger.error(
          "Focus changed after AX insertion for \(self.bundle, privacy: .public)")
        return .unconfirmed
      }
      let checkElement = Self.focus(pid) ?? targetElement
      switch Self.verifyInsertion(text, previousValue: previousValue, in: checkElement) {
      case .inserted:
        insertionLogger.info("AX insertion confirmed for \(self.bundle, privacy: .public)")
        return .inserted
      case .unchanged:
        insertionLogger.info(
          "AX made no text change; trying paste fallback for \(self.bundle, privacy: .public)")
        return await pasteFallback(text, in: checkElement, previousValue: previousValue)
      case .unknown:
        insertionLogger.info(
          "AX returned success with non-observable value for \(self.bundle, privacy: .public)")
        return .inserted
      }
    }
    return await pasteFallback(text, in: targetElement, previousValue: previousValue)
  }
  private func pasteFallback(
    _ text: String, in element: AXUIElement, previousValue: String?
  ) async -> TextInsertionOutcome {
    if IsSecureEventInputEnabled() {
      insertionLogger.info(
        "Secure Event Input is active; skipping synthetic paste for \(self.bundle, privacy: .public)"
      )
      return .unavailable
    }
    guard AXIsProcessTrusted(), let source = CGEventSource(stateID: .privateState),
      let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
    else {
      insertionLogger.error("Paste fallback unavailable for \(self.bundle, privacy: .public)")
      return .unavailable
    }
    insertionMethod = "剪贴板粘贴"
    let board = NSPasteboard.general
    let saved =
      board.pasteboardItems?.map { item in
        item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
      } ?? []
    guard !Task.isCancelled, !IsSecureEventInputEnabled(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      let focused = Self.focus(pid) ?? Optional(element), !Self.isSecure(focused)
    else { return .unavailable }
    board.clearContents()
    guard board.setString(text, forType: .string) else {
      insertionLogger.error(
        "Could not place result on pasteboard for \(self.bundle, privacy: .public)")
      return .unavailable
    }
    board.setData(Data(), forType: Self.transientPasteboardType)
    let change = board.changeCount
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.post(tap: .cgSessionEventTap)
    up.post(tap: .cgSessionEventTap)
    // 后台延时恢复剪贴板，不阻塞本次上屏与会话结束（目标应用异步读取剪贴板有充足时间）。
    Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(1200))
      let pb = NSPasteboard.general
      guard pb.changeCount == change else { return }
      pb.clearContents()
      if !saved.isEmpty {
        pb.writeObjects(
          saved.map { entries in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
          })
      }
    }
    insertionLogger.info("Paste dispatched asynchronously for \(self.bundle, privacy: .public)")
    return .inserted
  }
  func sendAutoKey(_ action: AutoSendAction) async {
    guard action != .none else { return }
    guard AXIsProcessTrusted(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      !IsSecureEventInputEnabled()
    else { return }
    // 等待前一步文本写入/粘贴稳定后再发送回车键。
    try? await Task.sleep(for: .milliseconds(90))
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      !IsSecureEventInputEnabled(),
      let source = CGEventSource(stateID: .privateState),
      let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)
    else { return }
    if action == .commandEnter {
      down.flags = .maskCommand
      up.flags = .maskCommand
    }
    down.post(tap: .cgSessionEventTap)
    up.post(tap: .cgSessionEventTap)
    insertionLogger.info("Auto-send dispatched (\(action.rawValue, privacy: .public)) for \(self.bundle, privacy: .public)")
  }

  private static func isSecure(_ element: AXUIElement) -> Bool {
    var role: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &role)
    return role as? String == kAXSecureTextFieldSubrole
  }
  private static func stringAttribute(_ attribute: CFString, of element: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
    return value as? String
  }
  private static func normalizedForComparison(_ text: String) -> String {
    text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
  }
  private static func normalizedContains(_ haystack: String, needle: String) -> Bool {
    if haystack.contains(needle) { return true }
    let normNeedle = normalizedForComparison(needle)
    guard !normNeedle.isEmpty else { return true }
    return normalizedForComparison(haystack).contains(normNeedle)
  }
  private static func verifyInsertion(
    _ text: String, previousValue: String?, in element: AXUIElement
  ) -> InsertionVerification {
    if let selected = stringAttribute(kAXSelectedTextAttribute as CFString, of: element),
      normalizedContains(selected, needle: text)
    {
      return .inserted
    }
    guard let previousValue,
      let currentValue = stringAttribute(kAXValueAttribute as CFString, of: element)
    else { return .unknown }
    guard currentValue != previousValue else { return .unchanged }
    return normalizedContains(currentValue, needle: text) || currentValue.count > previousValue.count
      ? .inserted : .unknown
  }
}

private struct RecordingWaveform {
  static let silence = Array(repeating: 0.0, count: 15)
  private let windowSamples: Int
  private var levels = silence
  private var history = Array(repeating: 0.0, count: 5)
  private var gains = Array(repeating: 1.0, count: silence.count)
  private var remaining = Array(repeating: 0, count: silence.count)
  private var energy = 0.0
  private var count = 0

  init(sampleRate: Double = SpeechAudio.defaultSampleRate) {
    self.windowSamples = max(1, Int((sampleRate * 0.02).rounded()))
  }

  // 按引擎采样率每 20 ms 更新一次，避免动画节奏受录音分包或采样率差异影响。
  mutating func consume(_ data: Data) -> [Double]? {
    var updated = false
    data.withUnsafeBytes { bytes in
      for sample in bytes.bindMemory(to: Int16.self) {
        let value = Double(sample) / 32768
        energy += value * value
        count += 1
        if count == windowSamples {
          let rms = sqrt(energy / Double(count))
          advance(min(1, pow(max(0, rms - 0.002) * 13, 0.62)))
          energy = 0
          count = 0
          updated = true
        }
      }
    }
    return updated ? levels : nil
  }

  private mutating func advance(_ volume: Double) {
    history.insert(volume, at: 0)
    history.removeLast()
    let center = levels.count / 2
    for i in levels.indices {
      // 邻柱错开取最近 80 ms 的音量，左右两侧独立起落。
      let delay = (i * 3 + 4) % history.count
      let signal = 0.35 * volume + 0.65 * history[delay]
      let distance = Double(abs(i - center)) / Double(center)
      let envelope = 1 - 0.58 * pow(distance, 1.55)
      // 每根柱独立保持目标 60–160 ms，平滑追随，静音时不产生额外高度。
      if remaining[i] == 0 {
        gains[i] = Double.random(in: 0.38...1.48)
        remaining[i] = Int.random(in: 3...8)
      }
      remaining[i] -= 1
      let target = envelope * min(1, signal * gains[i])
      let response = target > levels[i] ? 0.56 : 0.31
      levels[i] += (target - levels[i]) * response
      if levels[i] < 0.01 { levels[i] = 0 }
    }
  }
}

@MainActor @Observable final class Voice {
  static let shared = Voice()
  var active: VoiceAction?
  var phase = VoicePhase.idle
  var rimStarted = Date()
  var processingStarted = Date()
  var processingFinished = false
  var levels = RecordingWaveform.silence
  var recording = false
  var status = ""
  var liveConfirmedTranscript = ""
  var liveInterimTranscript = ""
  var liveTranscript: String { liveConfirmedTranscript + liveInterimTranscript }
  var result = ""
  var original = ""
  var retry: VoiceAction?
  var isError = false
  var isAskResult = false
  var hudExpanded = false
  var activeMode: DictationMode?
  var modeSwitchToast = ""
  var escapeConfirmToast = false
  private var forcedModeID: UUID?
  private var modeManuallyLocked = false
  private var modeSwitchToastTask: Task<Void, Never>?
  private var escapeConfirmTask: Task<Void, Never>?
  private static let escapeConfirmWindowMilliseconds = 700
  private static let tailCaptureMilliseconds = 220
  private var held = false
  private var mic: Capture?
  private var job: Task<Void, Never>?
  private var muteTask: Task<Void, Never>?
  private var tailStopTask: Task<Void, Never>?
  private var destination: Destination?
  private var panel: NSPanel?
  private var panelFadeToken = UUID()
  private var limit: Task<Void, Never>?
  private var localEscapeMonitor: Any?
  private var globalEscapeMonitor: Any?
  private var askLocalEscapeMonitor: Any?
  private var askGlobalEscapeMonitor: Any?
  @ObservationIgnored private var audio = Data()
  @ObservationIgnored private var latestPartialTranscript = ""
  private var generation = UUID()
  private var demoMode = false
  private var historyID = UUID()
  private init() {}

  func demo() {
    guard active == nil else { return }
    cancel()
    destination = nil
    demoMode = true
    historyID = UUID()
    do {
      let targetRate =
        (try? AIServiceStore.load().activeSpeechService?.capabilities.sampleRate)
        ?? SpeechAudio.defaultSampleRate
      audio = try SpeechAudio.loadProbePCM(sampleRate: targetRate)
      start(.dictation, replay: true)
    } catch {
      isError = true
      status = error.localizedDescription
      show()
    }
  }
  func trigger(_ action: VoiceAction, held: Bool = false, forcedModeID: UUID? = nil) {
    let triggeredAt = CACurrentMediaTime()
    if let active {
      if active == action && !self.held { stop() } else { NSSound.beep() }
      return
    }
    cancel()
    demoMode = false
    let focusedTarget = Destination()
    guard focusedTarget.secure != true else {
      isError = true
      status = "密码框中已暂停语音输入"
      show()
      return
    }
    destination = nil
    self.held = held
    start(action, replay: false, triggeredAt: triggeredAt, forcedModeID: forcedModeID)
  }
  func release(_ action: VoiceAction) {
    if active == action && held { stop() }
  }
  func stop() {
    guard let mic else { return }
    if phase == .processing {
      return
    }
    if !recording {
      cancel()
      return
    }
    recording = false
    muteTask?.cancel()
    muteTask = nil
    phase = .processing
    limit?.cancel()
    limit = nil
    processingStarted = Date()
    status = "正在处理…"
    if panel?.isVisible != true { show() }
    let capture = mic
    let currentGeneration = generation
    tailStopTask?.cancel()
    // 松手后 HUD 立即进入处理态，后台静默多录 220ms 真实尾音再关麦发尾包，防止吞掉最后一个字。
    tailStopTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(Self.tailCaptureMilliseconds))
      guard let self, !Task.isCancelled, self.generation == currentGeneration else { return }
      self.tailStopTask = nil
      capture.stop()
      if self.mic === capture {
        self.mic = nil
      }
      SystemMuter.shared.restore()
      SoundFeedback.shared.playStop()
    }
  }
  /// 仅在仍在录音或麦克风启动阶段静默丢弃（用于按住模式 < 200ms 误触或单修饰键组合键误触），
  /// 绝不误杀已松手进入识别/润色阶段的会话。
  func discardIfListening() {
    guard active != nil, recording || phase == .preparingMicrophone else { return }
    cancel()
  }
  func handleEscapePress() {
    guard active != nil || isAskResult else { return }
    if escapeConfirmToast {
      cancel()
      return
    }
    escapeConfirmTask?.cancel()
    escapeConfirmToast = true
    if active != nil && panel?.isVisible != true { show() }
    let currentGeneration = generation
    escapeConfirmTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(Self.escapeConfirmWindowMilliseconds))
      guard let self, !Task.isCancelled, self.generation == currentGeneration else { return }
      self.escapeConfirmToast = false
      self.escapeConfirmTask = nil
    }
  }
  func cancel() {
    generation = UUID()
    job?.cancel()
    limit?.cancel()
    muteTask?.cancel()
    tailStopTask?.cancel()
    mic?.stop()
    SystemMuter.shared.restore()
    job = nil
    limit = nil
    muteTask = nil
    tailStopTask = nil
    mic = nil
    active = nil
    recording = false
    phase = .idle
    levels = RecordingWaveform.silence
    clearEscapeMonitors()
    panelFadeToken = UUID()
    panel?.alphaValue = 1
    panel?.orderOut(nil)
    destination = nil
    demoMode = false
    liveConfirmedTranscript = ""
    liveInterimTranscript = ""
    latestPartialTranscript = ""
    result = ""
    original = ""
    audio = Data()
    status = ""
    retry = nil
    isError = false
    isAskResult = false
    hudExpanded = false
    activeMode = nil
    modeSwitchToast = ""
    escapeConfirmToast = false
    forcedModeID = nil
    modeManuallyLocked = false
    modeSwitchToastTask?.cancel()
    modeSwitchToastTask = nil
    escapeConfirmTask?.cancel()
    escapeConfirmTask = nil
  }
  private func showModeToast(_ name: String) {
    modeSwitchToastTask?.cancel()
    modeSwitchToast = name
    modeSwitchToastTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(1800))
      guard let self, !Task.isCancelled else { return }
      self.modeSwitchToast = ""
    }
  }
  func selectMode(_ target: DictationMode) {
    guard active == .dictation, recording || phase == .preparingMicrophone else { return }
    activeMode = target
    forcedModeID = target.id
    modeManuallyLocked = true
    if !target.effectiveLivePreview {
      liveConfirmedTranscript = ""
      liveInterimTranscript = ""
    }
    showModeToast(target.name.isEmpty ? "未命名模式" : target.name)
  }
  private func switchMode(optionNumber: Int) {
    guard active == .dictation, recording || phase == .preparingMicrophone else { return }
    let store = ModeStoreModel.load()
    guard let target = store.mode(atOptionNumber: optionNumber) else { return }
    selectMode(target)
  }
  func start(
    _ action: VoiceAction, replay: Bool, triggeredAt: Double = CACurrentMediaTime(),
    forcedModeID: UUID? = nil
  ) {
    guard active == nil else { return }
    DictionaryAutoLearn.shared.finalizeActiveObservation()
    let id = UUID()
    generation = id
    let history = HistoryStore.shared
    if !replay { historyID = id }
    let recordID = historyID
    if replay, let previous = history.entry(recordID) {
      if !previous.output.isEmpty || previous.original != original {
        status = "历史记录已更新，请从历史记录查看最新结果"
        retry = nil
        return
      }
      guard !history.busy.contains(recordID) else {
        NSSound.beep()
        return
      }
      history.busy.insert(recordID)
      history.update(recordID) {
        $0.failure = nil
        $0.textTime = nil
        $0.textModel = nil
        $0.total = nil
        $0.retryTime = nil
      }
    }
    active = action
    phase = replay ? .processing : .preparingMicrophone
    rimStarted = Date()
    levels = RecordingWaveform.silence
    monitorEscape()
    processingStarted = Date()
    processingFinished = false
    retry = nil
    isError = false
    isAskResult = false
    hudExpanded = false
    liveConfirmedTranscript = ""
    liveInterimTranscript = ""
    latestPartialTranscript = ""
    muteTask?.cancel()
    muteTask = nil
    tailStopTask?.cancel()
    tailStopTask = nil
    if replay { result = "" }
    status = replay ? "正在处理…" : ""
    if replay { show() }
    let initialFrontApp = NSWorkspace.shared.frontmostApplication
    let initialStore = ModeStoreModel.load()
    self.forcedModeID = forcedModeID
    self.modeManuallyLocked = forcedModeID != nil
    let capture = Capture()
    if !replay { mic = capture }
    job = Task {
      defer {
        tailStopTask?.cancel()
        tailStopTask = nil
        capture.stop()
        muteTask?.cancel()
        muteTask = nil
        SystemMuter.shared.restore()
        history.busy.remove(recordID)
      }
      var textStart: Date?
      var promptContext = PromptContextSnapshot(
        clipboardText: (!replay && !demoMode && action == .dictation)
          ? ContextCapture.captureClipboardText() : "",
        vocabulary: UserDefaults.standard.stringArray(forKey: "words") ?? []
      )
      do {
        if action == .dictation {
          let needsURLCheck =
            forcedModeID == nil
            && initialStore.modes.contains { !$0.isDefault && $0.enabled && !$0.urls.isEmpty }
          let initialURL =
            needsURLCheck
            ? await ContextCapture.captureActiveBrowserURL(frontmostApp: initialFrontApp) : nil
          let initialMode = initialStore.resolveInitial(
            app: initialFrontApp?.bundleIdentifier ?? "",
            url: initialURL,
            forcedModeID: forcedModeID
          )
          activeMode = initialMode
          if forcedModeID != nil || !initialMode.isDefault {
            showModeToast(initialMode.name.isEmpty ? "未命名模式" : initialMode.name)
          }
        } else {
          activeMode = nil
        }

        if original.isEmpty {
          let services = try AIServiceStore.load()
          let selectedSpeechService: SpeechService? =
            (action == .dictation ? activeMode?.speechServiceID : nil)
            .flatMap { id in services.speechServices.first { $0.id == id } }
            ?? services.activeSpeechService
          guard let speechService = selectedSpeechService else {
            throw VoxError("请先在模型服务中配置语音转写服务")
          }
          let speechAdapter = speechService.provider.makeAdapter()
          let speechCapabilities = speechAdapter.capabilities(for: speechService)
          if speechCapabilities.requiresAPIKey,
            speechService.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          {
            throw VoxError("请先在模型服务中配置语音转写 API Key")
          }
          let prefs = UserDefaults.standard
          let speechName = speechService.historyName
          if replay {
            if history.entry(recordID) == nil {
              history.begin(
                HistoryEntry(id: recordID, action: action, speechModel: speechName),
                pcm: audio,
                sampleRate: speechCapabilities.sampleRate
              )
            } else {
              history.update(recordID) { $0.speechModel = speechName }
            }
          }
          let words =
            speechCapabilities.supportsHotwords ? (prefs.stringArray(forKey: "words") ?? []) : []
          let initialAccuracyOverride =
            action == .dictation ? activeMode?.speechLanguage.usesNonStreamMultilingual : nil
          let warmupContext = SpeechContext(
            hotwords: words,
            accuracyFirstOverride: initialAccuracyOverride
          )
          let warmupHandle: (any SpeechWarmupHandle)? =
            !replay ? speechAdapter.warmUp(service: speechService, context: warmupContext) : nil
          let shouldCaptureWindowContext =
            !replay && !demoMode && speechCapabilities.supportsWindowContext
            && ContextCapture.isEnabled
          async let capturedContext = ContextCapture.capture(
            frontmostApp: initialFrontApp,
            hotwords: words,
            includeWindowContext: shouldCaptureWindowContext
          )
          let shouldCaptureSelectedText = !replay && !demoMode && action == .dictation
          async let capturedSelectedText =
            shouldCaptureSelectedText
            ? ContextCapture.captureSelectedText(frontmostApp: initialFrontApp) : ""
          let pipe = AsyncStream<Data>.makeStream()
          var forward: Task<Void, Never>?
          var keepAlive: Task<Void, Never>?
          defer {
            warmupHandle?.cancelIfUnused()
            keepAlive?.cancel()
            forward?.cancel()
            pipe.continuation.finish()
          }
          if replay {
            pipe.continuation.yield(audio)
            pipe.continuation.finish()
          } else {
            let captureStart = CACurrentMediaTime()
            try await capture.start(
              prefs.string(forKey: "mic") ?? "",
              sampleRate: speechCapabilities.sampleRate
            )
            try Task.checkCancellation()
            let captureReady = CACurrentMediaTime()
            recording = true
            SoundFeedback.shared.playStart()
            if SystemMuter.isEnabled {
              let hasStartSound =
                (prefs.string(forKey: SoundFeedback.startSoundKey)
                  ?? SoundFeedback.defaultStartSound.rawValue) != RecordingSound.none.rawValue
              muteTask = Task { @MainActor [weak self] in
                if hasStartSound {
                  try? await Task.sleep(for: .milliseconds(110))
                }
                guard let self, !Task.isCancelled, self.generation == id, self.recording else {
                  return
                }
                SystemMuter.shared.muteIfNeeded()
              }
            }
            let warmTextService: TextModelService? =
              (action == .dictation ? activeMode?.textServiceID : nil)
              .flatMap { id in services.textServices.first { $0.id == id } }
              ?? services.activeTextService
            if action == .ask, let quickAskService = services.activeQuickAskService,
              quickAskService.isConfigured
            {
              quickAskService.provider.makeAdapter().warmUp(service: quickAskService)
            } else if (action == .translate
              || (action == .dictation && (activeMode?.effectivePolishActive ?? true))),
              let textService = warmTextService
            {
              textService.provider.makeAdapter().warmUp(service: textService)
            }
            phase = .recording
            status = action.title + " · 正在聆听"
            show()
            let setupMS = Int((captureStart - triggeredAt) * 1000)
            let micMS = Int((captureReady - captureStart) * 1000)
            let totalMS = Int((CACurrentMediaTime() - triggeredAt) * 1000)
            performanceLogger.info(
              "Voice startup: setup \(setupMS) ms, mic \(micMS) ms, total \(totalMS) ms")
            limit = Task {
              try? await Task.sleep(for: .seconds(300))
              if !Task.isCancelled && generation == id { stop() }
            }
            var lastChunkAt = ContinuousClock.now
            // 按引擎能力声明决定是否启用静音帧保活（例如豆包需防止 8 秒无包超时）。
            if let keepAliveInterval = speechCapabilities.keepAliveInterval {
              let silencePacket = Data(count: speechCapabilities.frame200msBytes)
              keepAlive = Task {
                while !Task.isCancelled && generation == id && recording {
                  try? await Task.sleep(for: .seconds(3))
                  guard !Task.isCancelled, generation == id, recording else { break }
                  if ContinuousClock.now - lastChunkAt >= keepAliveInterval {
                    pipe.continuation.yield(silencePacket)
                    lastChunkAt = ContinuousClock.now
                  }
                }
              }
            }
            forward = Task {
              var waveform = RecordingWaveform(sampleRate: speechCapabilities.sampleRate)
              for await data in capture.stream {
                guard generation == id && !Task.isCancelled else { break }
                lastChunkAt = ContinuousClock.now
                audio.append(data)
                pipe.continuation.yield(data)
                if recording, let next = waveform.consume(data), next != levels {
                  levels = next
                }
              }
              keepAlive?.cancel()
              pipe.continuation.finish()
              guard generation == id, !Task.isCancelled, phase == .processing else { return }
              if !audio.isEmpty {
                history.begin(
                  HistoryEntry(id: recordID, action: action, speechModel: speechName),
                  pcm: audio,
                  sampleRate: speechCapabilities.sampleRate
                )
              }
              let drainMS = Int(Date().timeIntervalSince(processingStarted) * 1000)
              performanceLogger.info("Capture drained after stop in \(drainMS) ms")
            }
          }
          let recognitionStarted = Date()
          var speechContext = await capturedContext
          if action == .dictation {
            speechContext.accuracyFirstOverride = activeMode?.speechLanguage.usesNonStreamMultilingual
            promptContext.screenText = speechContext.texts.joined(separator: "\n")
          }
          let allowLivePreview =
            !replay && speechCapabilities.supportsStreamingPreview
            && (action != .dictation || (activeMode?.effectiveLivePreview ?? true))
          let onPartial: @Sendable (SpeechPartialTranscript) -> Void = { [weak self] partial in
            Task { @MainActor [weak self] in
              guard let self, self.generation == id else { return }
              let useCJKSpacing = self.activeMode?.cjkSpacingEnabled ?? true
              let replacedConfirmed =
                partial.confirmed.isEmpty
                ? "" : DictionaryStore.shared.applyReplacements(to: partial.confirmed)
              let replacedInterim =
                partial.interim.isEmpty
                ? "" : DictionaryStore.shared.applyReplacements(to: partial.interim)
              let formattedConfirmed =
                useCJKSpacing && !replacedConfirmed.isEmpty
                ? CJKSpacing.apply(replacedConfirmed) : replacedConfirmed
              let formattedInterim =
                useCJKSpacing && !replacedInterim.isEmpty
                ? CJKSpacing.apply(replacedInterim) : replacedInterim
              let formattedFull = formattedConfirmed + formattedInterim
              if !formattedFull.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.latestPartialTranscript = formattedFull
              }
              guard self.recording else { return }
              if action == .dictation, let mode = self.activeMode, !mode.effectiveLivePreview {
                self.liveConfirmedTranscript = ""
                self.liveInterimTranscript = ""
                return
              }
              if allowLivePreview {
                self.liveConfirmedTranscript = formattedConfirmed
                self.liveInterimTranscript = formattedInterim
              }
            }
          }
          let text: String
          do {
            text = try await speechAdapter.recognize(
              service: speechService, words: words, context: speechContext, audio: pipe.stream,
              warmup: warmupHandle,
              onPartial: !replay ? onPartial : nil)
          } catch {
            try Task.checkCancellation()
            // 网络提前断开或触发服务端超时时，继续接收完整本地音频直到松键。
            await forward?.value
            try Task.checkCancellation()
            let canAutoRecover =
              !replay && self.audio.count >= speechCapabilities.minimumAudioBytes
              && ((error as? VoxError)?.retryable != false)
            if canAutoRecover {
              performanceLogger.info(
                "Stream ASR failed (\(error.localizedDescription, privacy: .public)); retrying once with full local audio"
              )
              let fallbackStream = AsyncStream<Data> { continuation in
                continuation.yield(self.audio)
                continuation.finish()
              }
              text = try await speechAdapter.recognize(
                service: speechService, words: words, context: speechContext, audio: fallbackStream,
                warmup: nil,
                onPartial: nil)
            } else {
              let asrFailureWait = Date().timeIntervalSince(self.processingStarted)
              performanceLogger.error(
                "ASR failed after stop in \(asrFailureWait, format: .fixed(precision: 2), privacy: .public)s: \(error.localizedDescription, privacy: .public)"
              )
              throw error
            }
          }
          let asrWaitAfterStop = Date().timeIntervalSince(self.processingStarted)
          let capturedAudioDuration =
            Double(self.audio.count) / Double(speechCapabilities.bytesPerSecond)
          let recognizerElapsed = Date().timeIntervalSince(recognitionStarted)
          performanceLogger.info(
            "ASR ready after stop in \(asrWaitAfterStop, format: .fixed(precision: 2), privacy: .public)s; audio duration \(capturedAudioDuration, format: .fixed(precision: 2), privacy: .public)s; recognizer elapsed \(recognizerElapsed, format: .fixed(precision: 2), privacy: .public)s"
          )
          try Task.checkCancellation()
          guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoxError("没有识别到语音，请重试", retryable: false)
          }
          original = text
          if action == .dictation {
            promptContext.selectedText = await capturedSelectedText
          }
          history.update(recordID) {
            $0.original = text
            $0.speechTime = asrWaitAfterStop
          }
          audio = Data()
        }
        if !demoMode && destination == nil {
          // 以进入润色阶段时的前台应用和焦点作为本轮目标，不沿用开始录音时的窗口。
          let currentTarget = Destination()
          guard !currentTarget.secure else {
            throw VoxError("当前焦点是安全输入框，已停止处理", retryable: false)
          }
          destination = currentTarget
        }
        let rawOutputText: String
        let app = destination?.bundle ?? ""
        let modeStore = ModeStoreModel.load()
        var workingOriginal = original
        let resolvedMode: DictationMode
        if action == .dictation {
          if modeManuallyLocked, let locked = activeMode {
            resolvedMode = modeStore.mode(id: locked.id) ?? locked
          } else {
            let needsURLCheck = modeStore.modes.contains {
              !$0.isDefault && $0.enabled && !$0.urls.isEmpty
            }
            let activeURL =
              needsURLCheck
              ? await ContextCapture.captureActiveBrowserURL(
                frontmostApp: NSWorkspace.shared.frontmostApplication)
              : nil
            var candidate = modeStore.resolveInitial(app: app, url: activeURL, forcedModeID: nil)
            if let triggerMatch = modeStore.matchTriggerWord(in: original) {
              candidate = triggerMatch.mode
              workingOriginal = triggerMatch.stripped
            }
            resolvedMode = candidate
          }
          activeMode = resolvedMode
        } else {
          resolvedMode = modeStore.defaultMode
        }

        let promptLibrary = PromptLibraryModel.load()
        let resolvedPromptItem =
          action == .dictation && resolvedMode.llmPolishEnabled
          ? resolvedMode.resolvedPrompt(in: promptLibrary) : nil
        let llmPolishDisabled = action == .dictation && resolvedPromptItem == nil
        let skipShort =
          action == .dictation && !llmPolishDisabled
          && !(resolvedPromptItem?.transformsExternalText ?? false)
          && ShortDictation.shouldSkip(
            action, text: workingOriginal, threshold: resolvedMode.shortDictationThreshold)
        let shouldPolish = action == .dictation && !llmPolishDisabled && !skipShort
        let modeDisplayName = resolvedMode.name.isEmpty ? "默认模式" : resolvedMode.name

        history.update(recordID) {
          $0.target = app.isEmpty ? nil : app
          $0.skill =
            action == .dictation
            ? (shouldPolish ? modeDisplayName : "\(modeDisplayName)（直出）")
            : action.title
          $0.skipped = action == .dictation && !shouldPolish
        }
        if llmPolishDisabled {
          performanceLogger.info("Mode LLM polish disabled (\(modeDisplayName, privacy: .public)): outputting ASR transcript directly")
        } else if skipShort {
          performanceLogger.info("Short dictation: skipped polishing in mode \(modeDisplayName, privacy: .public)")
        }
        if action == .dictation && !shouldPolish {
          rawOutputText = workingOriginal
        } else if action == .ask {
          let services = try AIServiceStore.load()
          guard let quickAskService = services.activeQuickAskService, quickAskService.isConfigured
          else {
            let hint =
              services.activeQuickAskService?.provider == .chatGPT
              ? "请先在模型服务 → 快速问答中登录 ChatGPT 订阅账号"
              : "请先在模型服务 → 快速问答中配置模型服务"
            throw VoxError(hint)
          }
          phase = .processing
          status = quickAskService.displayTitle + " · 快速问答…"
          try Task.checkCancellation()
          history.update(recordID) { $0.textModel = quickAskService.historyModelName }
          let textProcessingStarted = Date()
          textStart = textProcessingStarted
          rawOutputText = try await quickAskService.provider.makeAdapter().ask(
            service: quickAskService, question: original)
          let textProcessingElapsed = Date().timeIntervalSince(textProcessingStarted)
          try Task.checkCancellation()
          history.update(recordID) { $0.textTime = textProcessingElapsed; $0.output = rawOutputText }
          performanceLogger.info(
            "Quick ask completed in \(textProcessingElapsed, format: .fixed(precision: 2), privacy: .public)s"
          )
        } else {
          let services = try AIServiceStore.load()
          let selectedTextService: TextModelService? =
            (action == .dictation ? resolvedMode.textServiceID : nil)
            .flatMap { id in services.textServices.first { $0.id == id } }
            ?? services.activeTextService
          guard let textService = selectedTextService,
            textService.isConfigured
          else {
            throw VoxError("请先在模型服务中配置文本处理服务")
          }
          phase = .processing
          status =
            textService.name + " · "
            + (action == .dictation ? modeDisplayName : action.title) + "…"
          try Task.checkCancellation()
          history.update(recordID) { $0.textModel = textService.model }
          let textProcessingStarted = Date()
          textStart = textProcessingStarted
          rawOutputText = try await action.process(
            workingOriginal,
            promptText: action == .dictation ? resolvedPromptItem?.trimmedContent : nil,
            service: textService,
            promptItem: action == .dictation ? resolvedPromptItem : nil,
            promptContext: action == .dictation ? promptContext : nil
          )
          let textProcessingElapsed = Date().timeIntervalSince(textProcessingStarted)
          try Task.checkCancellation()
          history.update(recordID) { $0.textTime = textProcessingElapsed }
          performanceLogger.info(
            "Text processing completed in \(textProcessingElapsed, format: .fixed(precision: 2), privacy: .public)s"
          )
        }
        let text: String
        if action == .dictation {
          let replaced = DictionaryStore.shared.applyReplacements(to: rawOutputText)
          let spaced = resolvedMode.cjkSpacingEnabled ? CJKSpacing.apply(replaced) : replaced
          text = TrailingPunctuationTrimmer.trimIfNeeded(
            spaced, bundle: app, isSearchField: destination?.isSearchField == true,
            enabled: resolvedMode.trimTrailingPeriod)
          history.update(recordID) { $0.output = text }
        } else {
          text = rawOutputText
        }
        try Task.checkCancellation()
        processingFinished = true
        if action != .ask {
          dismissPanelSmoothly()
        }
        let readyMS = Int(Date().timeIntervalSince(processingStarted) * 1000)
        performanceLogger.info("Result ready after stop in \(readyMS) ms")
        result = text
        if action == .dictation && !shouldPolish { history.update(recordID) { $0.output = text } }
        let insertStart = Date()
        let insertion: TextInsertionOutcome =
          action == .ask ? .unavailable : await destination?.insert(text) ?? .unavailable
        guard generation == id else { return }
        if insertion == .inserted && action == .dictation && resolvedMode.autoSend != .none {
          await destination?.sendAutoKey(resolvedMode.autoSend)
        }
        let autoCopied =
          insertion != .inserted && action != .ask && !demoMode && InsertionFallbackCopy.isEnabled
          && InsertionFallbackCopy.copyToPasteboard(text)
        let elapsed = Date().timeIntervalSince(processingStarted)
        history.update(recordID) {
          $0.total = elapsed
          if action != .ask && !demoMode {
            $0.insertTime = Date().timeIntervalSince(insertStart)
            if insertion == .inserted {
              $0.insertion = destination?.insertionMethod ?? "已上屏"
            } else if autoCopied {
              $0.insertion = insertion == .unconfirmed ? "未能确认（已复制）" : "未上屏（已复制）"
            } else {
              $0.insertion = insertion == .unconfirmed ? "未能确认" : "未上屏"
            }
          }
        }
        let finishMS = Int(Date().timeIntervalSince(processingStarted) * 1000)
        performanceLogger.info("Output handling finished after stop in \(finishMS) ms")
        if insertion == .inserted {
          if action == .dictation, let destination {
            DictionaryAutoLearn.shared.beginObservation(insertedText: text, destination: destination)
          }
          active = nil
          phase = .idle
          clearEscapeMonitors()
          status = "已输入"
        } else {
          active = nil
          phase = .idle
          clearEscapeMonitors()
          switch action {
          case .ask:
            isError = false
            isAskResult = true
            status = "快速问答"
            SoundFeedback.shared.playStop()
            monitorAskEscape()
          case .translate:
            isError = insertion == .unconfirmed
            isAskResult = false
            if autoCopied {
              status =
                insertion == .unconfirmed
                ? "未能确认上屏，已自动复制到剪贴板，可直接 ⌘V"
                : "翻译完成，已自动复制到剪贴板，可直接 ⌘V"
            } else {
              status =
                insertion == .unconfirmed
                ? "未能确认内容已上屏，可先复制"
                : "翻译完成，结果保留在此"
            }
          case .dictation:
            isError = insertion == .unconfirmed
            isAskResult = false
            if autoCopied {
              status =
                insertion == .unconfirmed
                ? "未能确认上屏，已自动复制到剪贴板，可直接 ⌘V"
                : (shouldPolish ? "已应用\(modeDisplayName)" : "\(modeDisplayName) · 识别原文")
                  + "，已自动复制，可直接 ⌘V"
            } else {
              status =
                insertion == .unconfirmed
                ? "未能确认内容已上屏，可先复制"
                : (shouldPolish ? "已应用\(modeDisplayName)" : "\(modeDisplayName) · 识别原文") + "，可点击复制"
            }
          }
          show()
        }
      } catch {
        guard generation == id else { return }
        history.update(recordID) {
          $0.failure = error.localizedDescription
          $0.total = Date().timeIntervalSince(processingStarted)
          if original.isEmpty { $0.speechTime = $0.total }
          if let textStart { $0.textTime = Date().timeIntervalSince(textStart) }
        }
        FailureLog.record("语音处理", error: error)
        limit?.cancel()
        limit = nil
        tailStopTask?.cancel()
        tailStopTask = nil
        recording = false
        mic = nil
        active = nil
        phase = .idle
        clearEscapeMonitors()
        isError = true
        let partialFallback =
          original.isEmpty
          ? latestPartialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
          : ""
        if !partialFallback.isEmpty {
          status = "\(error.localizedDescription)（已保底保留已识别字幕，可复制或重试）"
          result = partialFallback
        } else {
          status = error.localizedDescription
          result = original
        }
        if (error as? VoxError)?.retryable != false && (!audio.isEmpty || !original.isEmpty) {
          retry = action
        }
        show()
      }
    }
  }
  private static let optionDigitKeyCodes: [UInt16: Int] = [
    18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
  ]

  private func optionNumber(from event: NSEvent) -> Int? {
    let flags = event.modifierFlags.intersection([.option, .command, .control, .shift])
    guard flags == .option else { return nil }
    return Self.optionDigitKeyCodes[event.keyCode]
  }

  private func monitorEscape() {
    clearEscapeMonitors()
    // 通过临时 Carbon HotKey 真正吞掉 Esc，避免双击取消时误关前台应用的弹窗或退出编辑器模式。
    HotKeys.shared.setEscapeInterceptActive(true) { [weak self] in
      self?.handleEscapePress()
    }
    localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, self.active != nil else { return event }
      if event.keyCode == 53 {
        self.handleEscapePress()
        return nil
      }
      if let number = self.optionNumber(from: event) {
        self.switchMode(optionNumber: number)
        return nil
      }
      return event
    }
    // HUD 是非激活面板，录音时键盘焦点仍留在目标应用，因此也需要监听其他应用的 Option + 1–9 切模式。
    globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) {
      [weak self] event in
      let flags = event.modifierFlags.intersection([.option, .command, .control, .shift])
      if flags == .option, let number = Self.optionDigitKeyCodes[event.keyCode] {
        Task { @MainActor [weak self] in
          guard let self, self.active == .dictation else { return }
          self.switchMode(optionNumber: number)
        }
      }
    }
  }
  private func monitorAskEscape() {
    clearAskEscapeMonitors()
    // 问答结果浮窗展示时监听全局/本地双击 Esc（不吞掉其他应用的单次 Esc）。
    askLocalEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
      [weak self] event in
      guard let self, self.isAskResult, self.active == nil, event.keyCode == 53 else {
        return event
      }
      self.handleEscapePress()
      return nil
    }
    askGlobalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) {
      [weak self] event in
      guard event.keyCode == 53 else { return }
      Task { @MainActor [weak self] in
        guard let self, self.isAskResult, self.active == nil else { return }
        self.handleEscapePress()
      }
    }
  }
  private func clearAskEscapeMonitors() {
    if let askLocalEscapeMonitor { NSEvent.removeMonitor(askLocalEscapeMonitor) }
    if let askGlobalEscapeMonitor { NSEvent.removeMonitor(askGlobalEscapeMonitor) }
    askLocalEscapeMonitor = nil
    askGlobalEscapeMonitor = nil
  }
  private func clearEscapeMonitors() {
    clearAskEscapeMonitors()
    HotKeys.shared.setEscapeInterceptActive(false)
    escapeConfirmTask?.cancel()
    escapeConfirmTask = nil
    escapeConfirmToast = false
    if let localEscapeMonitor { NSEvent.removeMonitor(localEscapeMonitor) }
    if let globalEscapeMonitor { NSEvent.removeMonitor(globalEscapeMonitor) }
    localEscapeMonitor = nil
    globalEscapeMonitor = nil
  }
  private func dismissPanelSmoothly() {
    guard let panel, panel.isVisible else { return }
    let token = UUID()
    panelFadeToken = token
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.12
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = 0
    } completionHandler: { [weak self, weak panel] in
      Task { @MainActor [weak self, weak panel] in
        guard let self, let panel, self.panelFadeToken == token else { return }
        panel.orderOut(nil)
        panel.alphaValue = 1
      }
    }
  }
  func show() {
    panelFadeToken = UUID()
    if panel == nil {
      let window = NSPanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
        defer: false)
      window.level = .floating
      window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      window.backgroundColor = .clear
      window.isOpaque = false
      window.hidesOnDeactivate = false
      window.isMovableByWindowBackground = true
      window.hasShadow = false
      window.contentView = NSHostingView(rootView: VoiceHUD(voice: self))
      panel = window
    }
    guard let panel, let screen = NSScreen.main?.visibleFrame else { return }
    panel.alphaValue = 1
    let bottomMargin: CGFloat = 60
    if active != nil {
      hudExpanded = false
      let width: CGFloat = 420
      let height: CGFloat = 196
      panel.setFrame(
        NSRect(
          x: screen.midX - width / 2, y: screen.minY + bottomMargin, width: width, height: height
        ), display: true)
      panel.orderFrontRegardless()
    } else {
      // 先保持胶囊收起态并对齐底部锚点，待一帧提交后再由小胶囊原地丝滑撑开成大卡片。
      // 问答浮窗四周预留 36pt 阴影缓冲，避免阴影在白色背景下被 NSPanel 矩形边界裁出灰框。
      hudExpanded = false
      let width: CGFloat = isAskResult ? 652 : 456
      let height: CGFloat = isAskResult ? 672 : (result.isEmpty ? 156 : 316)
      let yOffset: CGFloat = isAskResult ? max(24, bottomMargin - 16) : bottomMargin
      panel.setFrame(
        NSRect(
          x: screen.midX - width / 2, y: screen.minY + yOffset, width: width, height: height
        ), display: true)
      panel.orderFrontRegardless()
      let currentGeneration = generation
      let shouldAutoDismiss = isError && result.isEmpty && retry == nil
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(16))
        guard self.generation == currentGeneration, self.active == nil else { return }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
          self.hudExpanded = true
        }
        if shouldAutoDismiss {
          try? await Task.sleep(for: .milliseconds(2200))
          guard self.generation == currentGeneration, self.active == nil else { return }
          self.cancel()
        }
      }
    }
  }
}

@MainActor
private final class ModeMenuHandler: NSObject {
  static let shared = ModeMenuHandler()

  @objc func selectItem(_ sender: NSMenuItem) {
    guard let mode = sender.representedObject as? DictationMode else { return }
    Voice.shared.selectMode(mode)
  }
}

struct VoiceHUD: View {
  let voice: Voice
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var askCopied = false
  @State private var copyHover = false
  @State private var closeHover = false
  @State private var copyResetTask: Task<Void, Never>?
  private let capsuleWidth: CGFloat = 144
  private let capsuleHeight: CGFloat = 36
  private let previewWidth: CGFloat = 380

  private var expandedWidth: CGFloat {
    voice.isAskResult ? 580 : 388
  }

  private var isExpanded: Bool {
    voice.active == nil && voice.hudExpanded
  }

  private var isLivePreviewExpanded: Bool {
    !isExpanded && voice.active != nil && voice.phase == .recording
      && !voice.liveTranscript.isEmpty
  }

  private var currentWidth: CGFloat {
    if isExpanded { return expandedWidth }
    if isLivePreviewExpanded { return previewWidth }
    return capsuleWidth
  }

  private var cornerRadius: CGFloat {
    if isExpanded { return voice.isAskResult ? 22 : 20 }
    if isLivePreviewExpanded { return 18 }
    return capsuleHeight / 2
  }

  private var usesRainbowRim: Bool {
    !isExpanded || voice.isAskResult
  }

  private var liveTranscriptAttributed: AttributedString {
    var result = AttributedString()
    if !voice.liveConfirmedTranscript.isEmpty {
      var confirmed = AttributedString(voice.liveConfirmedTranscript)
      confirmed.foregroundColor = Color.white.opacity(0.96)
      result.append(confirmed)
    }
    if !voice.liveInterimTranscript.isEmpty {
      var interim = AttributedString(voice.liveInterimTranscript)
      interim.foregroundColor = Color.white.opacity(0.50)
      result.append(interim)
    }
    return result
  }

  private var rimAccentColor: Color {
    voice.isError ? Color.orange.opacity(0.65) : Color.white.opacity(0.18)
  }

  var body: some View {
    VStack(spacing: 8) {
      if (voice.active != nil || (isExpanded && voice.isAskResult)), voice.escapeConfirmToast {
        HStack(spacing: 5) {
          Image(systemName: "escape")
            .font(.system(size: 10, weight: .semibold))
          Text(voice.active != nil ? "再按一次 Esc 取消" : "再按一次 Esc 关闭")
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.95))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.88), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
      } else if !isExpanded, voice.active != nil, !voice.modeSwitchToast.isEmpty {
        HStack(spacing: 5) {
          Image(systemName: voice.activeMode?.symbol ?? "sparkles")
            .font(.system(size: 10, weight: .semibold))
          Text(voice.modeSwitchToast)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.86), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
      }

      ZStack {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(isExpanded && !voice.isAskResult ? Color(white: 0.08) : Color.black)
        .shadow(
          color: .black.opacity(isExpanded ? 0.28 : (isLivePreviewExpanded ? 0.24 : 0.18)),
          radius: isExpanded ? 14 : (isLivePreviewExpanded ? 12 : 6),
          y: isExpanded ? 6 : (isLivePreviewExpanded ? 5 : 2)
        )

      if isExpanded {
        Group {
          if voice.isAskResult {
            askExpandedContent
          } else {
            expandedContent
          }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
      } else if voice.active != nil {
        VStack(spacing: 0) {
          if isLivePreviewExpanded {
            VStack(alignment: .leading, spacing: 0) {
              ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                  Text(liveTranscriptAttributed)
                    .font(.system(size: 14, weight: .regular))
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 66, alignment: .topLeading)
                    .id("live-transcript-bottom")
                }
                .defaultScrollAnchor(.bottom)
                .scrollDisabled(true)
                .frame(height: 66)
                .onChange(of: voice.liveTranscript) {
                  proxy.scrollTo("live-transcript-bottom", anchor: .bottom)
                }
                .onAppear {
                  proxy.scrollTo("live-transcript-bottom", anchor: .bottom)
                }
              }
              .padding(.horizontal, 16)
              .padding(.top, 14)
              .padding(.bottom, 10)

              Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 0.75)
            }
            .transition(.opacity)
          }

          compactContent
            .frame(
              width: isLivePreviewExpanded ? previewWidth : capsuleWidth,
              height: isLivePreviewExpanded ? 46 : capsuleHeight
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
      } else {
        // 展开前首帧保持「正在处理」胶囊态，实现无缝灵动岛原地撑开
        processingTitle(elapsed: 0, animated: false)
          .frame(width: capsuleWidth, height: capsuleHeight)
      }

      if usesRainbowRim {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { context in
          let elapsed = max(0, context.date.timeIntervalSince(voice.rimStarted))
          let speed = (isExpanded && voice.isAskResult) ? 8.0 : 30.0
          rim(angle: .degrees(reduceMotion ? 0 : elapsed * speed))
        }
        .allowsHitTesting(false)
      } else {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
          .strokeBorder(rimAccentColor, lineWidth: 1)
          .allowsHitTesting(false)
      }
    }
    .foregroundStyle(.white)
    .frame(width: currentWidth)
    .frame(minHeight: capsuleHeight)
    .fixedSize(horizontal: true, vertical: true)
    }
    .padding(isExpanded ? (voice.isAskResult ? 36 : 28) : (isLivePreviewExpanded ? 12 : 6))
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .animation(
      reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.36, dampingFraction: 0.82),
      value: isExpanded
    )
    .animation(
      reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.84),
      value: isLivePreviewExpanded
    )
    .animation(.easeOut(duration: 0.18), value: voice.modeSwitchToast)
    .animation(.easeOut(duration: 0.16), value: voice.escapeConfirmToast)
    .onExitCommand {
      if voice.active != nil || voice.isAskResult {
        voice.handleEscapePress()
      } else {
        voice.cancel()
      }
    }
  }

  @ViewBuilder
  private var compactContent: some View {
    if voice.phase == .recording {
      HStack(spacing: 0) {
        stopCancelButton
        Spacer(minLength: 0)
        HStack(spacing: isLivePreviewExpanded ? 2.5 : 2) {
          ForEach(voice.levels.indices, id: \.self) { i in
            let level = voice.levels[i]
            Capsule().fill(.white).frame(
              width: isLivePreviewExpanded ? 2.5 : 2,
              height: 3 + (isLivePreviewExpanded ? 24 : 23) * level
            )
          }
        }.frame(height: 28)
          .animation(
            reduceMotion ? nil : .spring(response: 0.105, dampingFraction: 0.84),
            value: voice.levels
          )
          .accessibilityLabel("正在录音")
        Spacer(minLength: 0)
        modeIndicatorButton
      }.padding(.horizontal, isLivePreviewExpanded ? 14 : 8)
    } else {
      TimelineView(
        .animation(minimumInterval: 1.0 / 60, paused: reduceMotion || voice.processingFinished)
      ) { context in
        let elapsed = max(0, context.date.timeIntervalSince(voice.processingStarted))
        processingTitle(
          elapsed: elapsed, animated: !reduceMotion && !voice.processingFinished)
      }
    }
  }

  private var askCloseButton: some View {
    Button {
      voice.cancel()
    } label: {
      Image(systemName: "xmark")
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(Color.white.opacity(closeHover ? 0.96 : 0.72))
        .frame(width: 26, height: 26)
        .background(
          Color.white.opacity(closeHover ? 0.16 : 0.08),
          in: Circle()
        )
        .overlay(
          Circle()
            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
        )
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .onHover { closeHover = $0 }
    .help("关闭（或双击 Esc）")
    .accessibilityLabel("关闭")
  }

  private var askExpandedContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      if !voice.original.isEmpty {
        VStack(alignment: .leading, spacing: 7) {
          HStack(spacing: 6) {
            Image(systemName: "bubble.left.fill")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(Color.white.opacity(0.52))
            Text("问题")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.56))
            Spacer(minLength: 0)
            askCloseButton
          }

          ScrollView {
            Text(voice.original)
              .font(.system(size: 13.5, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.92))
              .lineSpacing(4)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 72)
          .fixedSize(horizontal: false, vertical: voice.original.count < 85)
        }
        .padding(.horizontal, 16)
        .padding(.top, 11)
        .padding(.bottom, 12)
        .background(
          Color.white.opacity(0.055),
          in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.75)
        )
      }

      if !voice.result.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 6) {
            Image(systemName: "sparkles")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(Color(red: 0.56, green: 0.84, blue: 1))
            Text("回答")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.56))
            Spacer(minLength: 0)

            Button {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(voice.result, forType: .string)
              copyResetTask?.cancel()
              withAnimation(.easeOut(duration: 0.18)) {
                askCopied = true
              }
              copyResetTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                  askCopied = false
                }
              }
            } label: {
              HStack(spacing: 4) {
                Image(systemName: askCopied ? "checkmark" : "doc.on.doc")
                  .font(.system(size: 11.5, weight: .semibold))
                if askCopied {
                  Text("已复制")
                    .font(.system(size: 11, weight: .medium))
                }
              }
              .foregroundStyle(
                askCopied
                  ? Color(red: 0.36, green: 0.88, blue: 0.56)
                  : Color.white.opacity(copyHover ? 0.96 : 0.72)
              )
              .frame(minWidth: 26, minHeight: 26)
              .padding(.horizontal, askCopied ? 10 : 0)
              .background(
                askCopied
                  ? Color(red: 0.22, green: 0.78, blue: 0.45).opacity(0.18)
                  : Color.white.opacity(copyHover ? 0.16 : 0.08),
                in: Capsule()
              )
              .overlay(
                Capsule()
                  .strokeBorder(
                    askCopied
                      ? Color(red: 0.36, green: 0.88, blue: 0.56).opacity(0.32)
                      : Color.white.opacity(0.10),
                    lineWidth: 0.75
                  )
              )
              .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { copyHover = $0 }
            .help("复制回答")
            .accessibilityLabel("复制回答")

            if voice.original.isEmpty {
              askCloseButton
            }
          }

          ScrollView {
            MarkdownContentView(
              markdown: voice.result,
              fontSize: 14,
              lineSpacing: 5,
              isDarkHUD: true
            )
          }
          .frame(maxHeight: 380)
          .fixedSize(horizontal: false, vertical: voice.result.count < 360)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(
          Color.white.opacity(0.075),
          in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
      }
    }
    .padding(16)
    .onDisappear {
      copyResetTask?.cancel()
      copyResetTask = nil
      askCopied = false
      copyHover = false
      closeHover = false
    }
  }

  private var expandedContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .center, spacing: 10) {
        ZStack {
          Circle()
            .fill(
              voice.isError
                ? Color.orange.opacity(0.22)
                : Color(red: 0.42, green: 0.72, blue: 1).opacity(0.22)
            )
            .frame(width: 26, height: 26)
          Image(systemName: voice.isError ? "exclamationmark.triangle.fill" : "sparkles")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(
              voice.isError ? Color.orange : Color(red: 0.56, green: 0.84, blue: 1)
            )
        }

        Text(voice.status.isEmpty ? (voice.isError ? "处理失败" : "处理结果") : voice.status)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.white)
          .lineLimit(5)
          .fixedSize(horizontal: false, vertical: true)

        Spacer(minLength: 8)

        control("xmark", label: "关闭", prominent: false) { voice.cancel() }
      }

      if voice.isAskResult && !voice.original.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          Text("问题")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.48))

          ScrollView {
            Text(voice.original)
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.88))
              .lineSpacing(3)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 62)
          .fixedSize(horizontal: false, vertical: voice.original.count < 70)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
          Color.white.opacity(0.045),
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.75)
        )
      }

      if !voice.result.isEmpty {
        VStack(alignment: .leading, spacing: voice.isAskResult ? 5 : 0) {
          if voice.isAskResult {
            Text("回答")
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.48))
          }

          ScrollView {
            if voice.isAskResult {
              MarkdownContentView(
                markdown: voice.result,
                fontSize: 13.5,
                lineSpacing: 4.5,
                isDarkHUD: true
              )
            } else {
              Text(voice.result)
                .font(.system(size: 13))
                .foregroundStyle(Color.white.opacity(0.94))
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .frame(maxHeight: voice.isAskResult ? 280 : 136)
          .fixedSize(
            horizontal: false,
            vertical: voice.isAskResult ? voice.result.count < 260 : voice.result.count < 140
          )
        }
        .padding(.horizontal, voice.isAskResult ? 14 : 12)
        .padding(.vertical, voice.isAskResult ? 12 : 10)
        .background(
          Color.white.opacity(0.07),
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
      }

      if !voice.result.isEmpty || voice.retry != nil {
        HStack(spacing: 8) {
          if let action = voice.retry {
            Button {
              voice.start(action, replay: true)
            } label: {
              Label("重试", systemImage: "arrow.clockwise")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
          }

          Spacer(minLength: 0)

          if !voice.result.isEmpty {
            Button {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(voice.result, forType: .string)
              voice.cancel()
            } label: {
              Label("复制", systemImage: "doc.on.doc")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
    .padding(14)
  }

  private func rim(angle: Angle) -> some View {
    let ice = Color(red: 0.42, green: 0.88, blue: 1)
    let gradient = AngularGradient(
      stops: [
        .init(color: ice, location: 0),
        .init(color: Color(red: 0.42, green: 0.56, blue: 1), location: 0.10),
        .init(color: Color(red: 0.69, green: 0.52, blue: 1), location: 0.34),
        .init(color: Color(red: 1, green: 0.56, blue: 0.74), location: 0.46),
        .init(color: Color(red: 1, green: 0.77, blue: 0.60), location: 0.54),
        .init(color: Color(red: 0.88, green: 0.67, blue: 1), location: 0.67),
        .init(color: Color(red: 0.57, green: 0.72, blue: 1), location: 0.88),
        .init(color: ice, location: 1),
      ], center: .center, angle: angle)
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let strokeWidth: CGFloat = isExpanded ? 1.25 : (isLivePreviewExpanded ? 1.0 : 1.5)
    let glowWidth: CGFloat = isExpanded ? 2.5 : (isLivePreviewExpanded ? 2.0 : 3.0)
    let glowOpacity: Double = isExpanded ? 0.30 : (isLivePreviewExpanded ? 0.28 : 0.42)
    return shape
      .strokeBorder(gradient, lineWidth: strokeWidth)
      .background(
        shape
          .strokeBorder(gradient, lineWidth: glowWidth)
          .blur(radius: isExpanded ? 2.5 : 2)
          .opacity(glowOpacity)
      )
  }

  private func processingTitle(elapsed: Double, animated: Bool) -> some View {
    let title = Text("正在处理")
      .font(.system(size: 12.5, weight: .medium))
      .tracking(0.8)
    // 采用缓入缓出扫光曲线与柔和五段高光，模拟 Apple 风格细腻金属扫光，避免生硬色块与模糊外发光。
    let cycle = 1.45
    let phase = elapsed.truncatingRemainder(dividingBy: cycle) / cycle
    let eased = 0.5 - 0.5 * cos(phase * .pi)
    let center = -0.35 + eased * 1.70
    let beamHalfWidth = 0.42
    return title
      .foregroundStyle(Color.white.opacity(animated ? 0.42 : 0.92))
      .overlay {
        if animated {
          title
            .foregroundStyle(
              LinearGradient(
                stops: [
                  .init(color: .clear, location: 0.0),
                  .init(color: .white.opacity(0.28), location: 0.25),
                  .init(color: .white, location: 0.5),
                  .init(color: .white.opacity(0.28), location: 0.75),
                  .init(color: .clear, location: 1.0),
                ],
                startPoint: UnitPoint(x: center - beamHalfWidth, y: 0.2),
                endPoint: UnitPoint(x: center + beamHalfWidth, y: 0.8)
              )
            )
            .blendMode(.plusLighter)
            .accessibilityHidden(true)
        }
      }
  }

  private var stopCancelButton: some View {
    Button {
      voice.cancel()
    } label: {
      ZStack {
        Circle()
          .fill(Color(red: 0.92, green: 0.24, blue: 0.22))
          .frame(width: 22, height: 22)
        RoundedRectangle(cornerRadius: 2, style: .continuous)
          .fill(.white)
          .frame(width: 7.5, height: 7.5)
      }
      .frame(width: 26, height: 26)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .help("取消录音 (Esc)")
    .accessibilityLabel("取消录音")
  }

  @ViewBuilder
  private var modeIndicatorButton: some View {
    switch voice.active {
    case .dictation:
      let modes = ModeStoreModel.load().modes
      let current = voice.activeMode ?? modes.first
      let symbol = current?.symbol ?? "waveform"
      let modeName = (current?.name.isEmpty == false ? current?.name : nil) ?? "默认模式"

      Button {
        presentModeMenu(modes: modes, currentID: current?.id)
      } label: {
        modeBadge(symbol: symbol)
      }
      .buttonStyle(.plain)
      .help("\(modeName)（点击切换模式，或按 Option + 1–9）")
      .accessibilityLabel("当前模式：\(modeName)")

    case .ask:
      modeBadge(symbol: "questionmark.bubble")
        .help("快速问答")
        .accessibilityLabel("快速问答")

    case .translate:
      modeBadge(symbol: "translate")
        .help("翻译为英文")
        .accessibilityLabel("翻译为英文")

    case nil:
      Color.clear.frame(width: 26, height: 26)
    }
  }

  private func modeBadge(symbol: String) -> some View {
    ZStack {
      Circle()
        .fill(Color(red: 0.18, green: 0.78, blue: 0.44))
        .frame(width: 22, height: 22)
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.white)
    }
    .frame(width: 26, height: 26)
    .contentShape(Circle())
  }

  private func presentModeMenu(modes: [DictationMode], currentID: UUID?) {
    let menu = NSMenu()
    for (index, item) in modes.enumerated() {
      let name = item.name.isEmpty ? "未命名模式" : item.name
      let suffix = index < 9 ? "  ⌥\(index + 1)" : ""
      let menuItem = NSMenuItem(
        title: name + suffix,
        action: #selector(ModeMenuHandler.selectItem(_:)),
        keyEquivalent: ""
      )
      menuItem.target = ModeMenuHandler.shared
      menuItem.representedObject = item
      menuItem.state = item.id == currentID ? .on : .off
      if let img = NSImage(systemSymbolName: item.symbol, accessibilityDescription: name) {
        img.isTemplate = true
        menuItem.image = img
      }
      menu.addItem(menuItem)
    }
    menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
  }

  private func control(
    _ symbol: String, label: String, prominent: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
        .foregroundStyle(prominent ? .black : .white)
        .frame(width: 23, height: 23)
        .background(prominent ? Color.white : Color(white: 0.22), in: Circle())
        .frame(width: 25, height: 27)
        .contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(label).help(label)
  }
}
