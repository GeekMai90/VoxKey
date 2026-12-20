import AVFoundation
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
  private(set) var insertionMethod = "辅助功能"
  let pid: pid_t
  let bundle: String
  let element: AXUIElement?
  init() {
    let front = NSWorkspace.shared.frontmostApplication
    pid = front?.processIdentifier ?? 0
    bundle = front?.bundleIdentifier ?? ""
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
  func insert(_ text: String) async -> TextInsertionOutcome {
    guard let element, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      let current = Self.focus(pid), CFEqual(element, current), !secure
    else {
      insertionLogger.error("No valid focused input target for \(self.bundle, privacy: .public)")
      return .unavailable
    }
    let previousValue = Self.stringAttribute(kAXValueAttribute as CFString, of: element)
    // Codex 的编辑器可能报告 AX 写入成功但不更新正文，直接走粘贴。
    if bundle == "com.openai.codex" {
      return await pasteFallback(text, in: element, previousValue: previousValue)
    }
    let axStatus = AXUIElementSetAttributeValue(
      element, kAXSelectedTextAttribute as CFString, text as CFString)
    if axStatus == .success {
      if Self.verifyInsertion(text, previousValue: previousValue, in: element) == .inserted {
        return .inserted
      }
      try? await Task.sleep(for: .milliseconds(100))
      guard !Task.isCancelled else { return .unconfirmed }
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let current = Self.focus(pid), CFEqual(element, current)
      else {
        insertionLogger.error(
          "Focus changed after AX insertion for \(self.bundle, privacy: .public)")
        return .unconfirmed
      }
      switch Self.verifyInsertion(text, previousValue: previousValue, in: element) {
      case .inserted:
        insertionLogger.info("AX insertion confirmed for \(self.bundle, privacy: .public)")
        return .inserted
      case .unchanged:
        insertionLogger.info(
          "AX made no text change; trying paste fallback for \(self.bundle, privacy: .public)")
        return await pasteFallback(text, in: element, previousValue: previousValue)
      case .unknown:
        insertionLogger.error(
          "AX returned success without observable text for \(self.bundle, privacy: .public)")
        // 状态不明时不再尝试粘贴，避免重复输入；结果会留在小窗中。
        return .unconfirmed
      }
    }
    return await pasteFallback(text, in: element, previousValue: previousValue)
  }
  private func pasteFallback(
    _ text: String, in element: AXUIElement, previousValue: String?
  ) async -> TextInsertionOutcome {
    guard AXIsProcessTrusted(), let source = CGEventSource(stateID: .combinedSessionState),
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
    guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      let focused = Self.focus(pid), CFEqual(element, focused), !secure
    else { return .unavailable }
    board.clearContents()
    guard board.setString(text, forType: .string) else {
      insertionLogger.error(
        "Could not place result on pasteboard for \(self.bundle, privacy: .public)")
      return .unavailable
    }
    let change = board.changeCount
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    defer {
      if board.changeCount == change {
        board.clearContents()
        board.writeObjects(
          saved.map { entries in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
          })
      }
    }
    // 只在正文确实发生变化时提前恢复剪贴板，选区原本就可能等于待粘贴文字。
    let clock = ContinuousClock()
    let start = clock.now
    for delay in [50, 120, 250, 600] {
      try? await clock.sleep(until: start.advanced(by: .milliseconds(delay)))
      guard !Task.isCancelled else { return .unconfirmed }
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        let current = Self.focus(pid), CFEqual(element, current)
      else { continue }
      if let previousValue,
        let value = Self.stringAttribute(kAXValueAttribute as CFString, of: element),
        value != previousValue, value.contains(text)
      {
        insertionLogger.info("Paste confirmed for \(self.bundle, privacy: .public)")
        return .inserted
      }
      if delay == 600,
        Self.verifyInsertion(text, previousValue: previousValue, in: element) == .inserted
      {
        return .inserted
      }
    }
    insertionLogger.error("Paste unconfirmed for \(self.bundle, privacy: .public)")
    return .unconfirmed
  }
  private static func stringAttribute(_ attribute: CFString, of element: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
    return value as? String
  }
  private static func verifyInsertion(
    _ text: String, previousValue: String?, in element: AXUIElement
  ) -> InsertionVerification {
    if stringAttribute(kAXSelectedTextAttribute as CFString, of: element) == text {
      return .inserted
    }
    guard let previousValue,
      let currentValue = stringAttribute(kAXValueAttribute as CFString, of: element)
    else { return .unknown }
    guard currentValue != previousValue else { return .unchanged }
    return currentValue.contains(text) ? .inserted : .unknown
  }
}

private struct RecordingWaveform {
  static let silence = Array(repeating: 0.0, count: 15)
  private var levels = silence
  private var history = Array(repeating: 0.0, count: 5)
  private var gains = Array(repeating: 1.0, count: silence.count)
  private var remaining = Array(repeating: 0, count: silence.count)
  private var energy = 0.0
  private var count = 0

  // 16 kHz 单声道，每 20 ms 更新一次，避免动画节奏受录音分包影响。
  mutating func consume(_ data: Data) -> [Double]? {
    var updated = false
    data.withUnsafeBytes { bytes in
      for sample in bytes.bindMemory(to: Int16.self) {
        let value = Double(sample) / 32768
        energy += value * value
        count += 1
        if count == 320 {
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
  var result = ""
  var original = ""
  var retry: VoiceAction?
  private var held = false
  private var mic: Capture?
  private var job: Task<Void, Never>?
  private var destination: Destination?
  private var panel: NSPanel?
  private var limit: Task<Void, Never>?
  private var localEscapeMonitor: Any?
  private var globalEscapeMonitor: Any?
  @ObservationIgnored private var audio = Data()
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
      audio = try DoubaoSpeechProviderAdapter.sample()
      start(.dictation, replay: true)
    } catch {
      status = error.localizedDescription
      show()
    }
  }
  func trigger(_ action: VoiceAction, held: Bool = false) {
    let triggeredAt = CACurrentMediaTime()
    if let active {
      if active == action && !self.held { stop() } else { NSSound.beep() }
      return
    }
    cancel()
    demoMode = false
    let focusedTarget = Destination()
    guard focusedTarget.secure != true else {
      status = "密码框中已暂停语音输入"
      show()
      return
    }
    destination = nil
    self.held = held
    start(action, replay: false, triggeredAt: triggeredAt)
  }
  func release(_ action: VoiceAction) {
    if active == action && held { stop() }
  }
  func stop() {
    guard let mic else { return }
    if !recording {
      cancel()
      return
    }
    recording = false
    phase = .processing
    limit?.cancel()
    processingStarted = Date()
    status = "正在处理…"
    mic.stop()
    self.mic = nil
    if panel?.isVisible != true { show() }
  }
  func cancel() {
    generation = UUID()
    job?.cancel()
    limit?.cancel()
    mic?.stop()
    job = nil
    mic = nil
    active = nil
    recording = false
    phase = .idle
    levels = RecordingWaveform.silence
    clearEscapeMonitors()
    panel?.orderOut(nil)
    destination = nil
    demoMode = false
    result = ""
    original = ""
    audio = Data()
    status = ""
    retry = nil
  }
  func start(_ action: VoiceAction, replay: Bool, triggeredAt: Double = CACurrentMediaTime()) {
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
    if replay { result = "" }
    status = replay ? "正在处理…" : ""
    if replay { show() }
    let capture = Capture()
    if !replay { mic = capture }
    job = Task {
      defer {
        capture.stop()
        history.busy.remove(recordID)
      }
      var textStart: Date?
      do {
        if original.isEmpty {
          let services = try AIServiceStore.load()
          guard let speechService = services.activeSpeechService,
            !speechService.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else {
            throw VoxError("请先在模型服务中配置语音转写 API Key")
          }
          let prefs = UserDefaults.standard
          let speechName = speechService.historyName
          if replay {
            if history.entry(recordID) == nil {
              history.begin(
                HistoryEntry(id: recordID, action: action, speechModel: speechName), pcm: audio)
            } else {
              history.update(recordID) { $0.speechModel = speechName }
            }
          }
          let words = prefs.stringArray(forKey: "words") ?? []
          let pipe = AsyncStream<Data>.makeStream()
          var forward: Task<Void, Never>?
          defer {
            forward?.cancel()
            pipe.continuation.finish()
          }
          if replay {
            pipe.continuation.yield(audio)
            pipe.continuation.finish()
          } else {
            let captureStart = CACurrentMediaTime()
            try await capture.start(prefs.string(forKey: "mic") ?? "")
            try Task.checkCancellation()
            let captureReady = CACurrentMediaTime()
            recording = true
            phase = .recording
            status = action.title + " · 正在聆听"
            let showIndicator = prefs.object(forKey: "indicator") as? Bool != false
            if showIndicator { show() }
            let setupMS = Int((captureStart - triggeredAt) * 1000)
            let micMS = Int((captureReady - captureStart) * 1000)
            let totalMS = Int((CACurrentMediaTime() - triggeredAt) * 1000)
            performanceLogger.info(
              "Voice startup: setup \(setupMS) ms, mic \(micMS) ms, total \(totalMS) ms")
            limit = Task {
              try? await Task.sleep(for: .seconds(180))
              if !Task.isCancelled && generation == id { stop() }
            }
            forward = Task {
              var waveform = RecordingWaveform()
              for await data in capture.stream {
                guard generation == id && !Task.isCancelled else { break }
                audio.append(data)
                pipe.continuation.yield(data)
                if showIndicator, recording, let next = waveform.consume(data), next != levels {
                  levels = next
                }
              }
              pipe.continuation.finish()
              guard generation == id, !Task.isCancelled, phase == .processing else { return }
              if !audio.isEmpty {
                history.begin(
                  HistoryEntry(id: recordID, action: action, speechModel: speechName), pcm: audio)
              }
              let drainMS = Int(Date().timeIntervalSince(processingStarted) * 1000)
              performanceLogger.info("Capture drained after stop in \(drainMS) ms")
            }
          }
          let recognitionStarted = Date()
          let text: String
          do {
            text = try await speechService.provider.makeAdapter().recognize(
              service: speechService, words: words, audio: pipe.stream)
          } catch {
            try Task.checkCancellation()
            // 网络提前断开也继续接收本地音频，直到松键或达到时限。
            await forward?.value
            try Task.checkCancellation()
            let asrFailureWait = Date().timeIntervalSince(self.processingStarted)
            performanceLogger.error(
              "ASR failed after stop in \(asrFailureWait, format: .fixed(precision: 2), privacy: .public)s: \(error.localizedDescription, privacy: .public)"
            )
            throw error
          }
          let asrWaitAfterStop = Date().timeIntervalSince(self.processingStarted)
          let capturedAudioDuration = Double(self.audio.count) / 32_000
          let recognizerElapsed = Date().timeIntervalSince(recognitionStarted)
          performanceLogger.info(
            "ASR ready after stop in \(asrWaitAfterStop, format: .fixed(precision: 2), privacy: .public)s; audio duration \(capturedAudioDuration, format: .fixed(precision: 2), privacy: .public)s; recognizer elapsed \(recognizerElapsed, format: .fixed(precision: 2), privacy: .public)s"
          )
          try Task.checkCancellation()
          guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoxError("没有识别到语音，请重试", retryable: false)
          }
          original = text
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
        let text: String
        let app = destination?.bundle ?? ""
        let skipPolish = ShortDictation.shouldSkip(action, text: original)
        let skill = skipPolish ? nil : Skills.load().resolve(app)
        history.update(recordID) {
          $0.target = app.isEmpty ? nil : app
          $0.skill = action == .dictation ? skill?.name : action.title
          $0.skipped = action == .dictation && skill == nil
        }
        if skipPolish { performanceLogger.info("Short dictation: skipped polishing") }
        if action == .dictation && skill == nil {
          text = original
        } else {
          let services = try AIServiceStore.load()
          guard let textService = services.activeTextService,
            !textService.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else {
            throw VoxError("请先在模型服务中配置文本处理 API Key")
          }
          phase = .processing
          status =
            textService.name + " · "
            + (action == .dictation ? skill?.name ?? "听写" : action.title) + "…"
          try Task.checkCancellation()
          history.update(recordID) { $0.textModel = textService.model }
          let textProcessingStarted = Date()
          textStart = textProcessingStarted
          text = try await action.process(original, promptText: skill?.prompt, service: textService)
          let textProcessingElapsed = Date().timeIntervalSince(textProcessingStarted)
          try Task.checkCancellation()
          history.update(recordID) { $0.textTime = textProcessingElapsed; $0.output = text }
          performanceLogger.info(
            "Text processing completed in \(textProcessingElapsed, format: .fixed(precision: 2), privacy: .public)s"
          )
        }
        try Task.checkCancellation()
        processingFinished = true
        // 让 HUD 提交已补满的一帧，不附加固定完成等待。
        await Task.yield()
        try Task.checkCancellation()
        panel?.orderOut(nil)
        let readyMS = Int(Date().timeIntervalSince(processingStarted) * 1000)
        performanceLogger.info("Result ready after stop in \(readyMS) ms")
        result = text
        if action == .dictation && skill == nil { history.update(recordID) { $0.output = text } }
        let insertStart = Date()
        let insertion: TextInsertionOutcome =
          action == .ask ? .unavailable : await destination?.insert(text) ?? .unavailable
        guard generation == id else { return }
        let elapsed = Date().timeIntervalSince(processingStarted)
        history.update(recordID) {
          $0.total = elapsed
          if action != .ask && !demoMode {
            $0.insertTime = Date().timeIntervalSince(insertStart)
            $0.insertion =
              insertion == .inserted
              ? (destination?.insertionMethod ?? "已上屏")
              : (insertion == .unconfirmed ? "未能确认" : "未上屏")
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
          case .ask: status = "快速问答"
          case .translate:
            status =
              insertion == .unconfirmed
              ? "未能确认内容已上屏，结果保留在窗口中，可复制"
              : "翻译完成，结果保留在窗口中，可复制"
          case .dictation:
            status =
              insertion == .unconfirmed
              ? "未能确认内容已上屏，结果保留在窗口中，可复制"
              : (skill.map { "已应用" + $0.name } ?? "识别原文") + "，结果保留在窗口中，可复制"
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
        recording = false
        mic = nil
        active = nil
        phase = .idle
        clearEscapeMonitors()
        status = error.localizedDescription
        result = original
        if (error as? VoxError)?.retryable != false && (!audio.isEmpty || !original.isEmpty) {
          retry = action
        }
        show()
      }
    }
  }
  private func monitorEscape() {
    clearEscapeMonitors()
    localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard event.keyCode == 53, self?.active != nil else { return event }
      self?.cancel()
      return nil
    }
    // HUD 是非激活面板，录音时键盘焦点仍留在目标应用，因此也需要监听其他应用的 Esc。
    globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) {
      [weak self] event in
      guard event.keyCode == 53 else { return }
      Task { @MainActor [weak self] in
        guard let self, self.active != nil else { return }
        self.cancel()
      }
    }
  }
  private func clearEscapeMonitors() {
    if let localEscapeMonitor { NSEvent.removeMonitor(localEscapeMonitor) }
    if let globalEscapeMonitor { NSEvent.removeMonitor(globalEscapeMonitor) }
    localEscapeMonitor = nil
    globalEscapeMonitor = nil
  }
  func show() {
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
      panel = window
    }
    guard let panel, let screen = NSScreen.main?.visibleFrame else { return }
    let view = NSHostingView(rootView: VoiceHUD(voice: self))
    panel.contentView = view
    let size = view.fittingSize
    panel.setFrame(
      NSRect(
        x: screen.midX - size.width / 2, y: screen.minY + 60, width: size.width, height: size.height
      ), display: true)
    panel.orderFrontRegardless()
  }
}

struct ResultHUD: View {
  let voice: Voice
  var body: some View {
    GlassEffectContainer {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Image(systemName: voice.recording ? "waveform" : "mic.fill")
            .font(.system(size: 25, weight: .medium))
            .frame(width: 34, height: 34)
            .foregroundStyle(.tint)
          Text(voice.status).lineLimit(3).fixedSize(horizontal: false, vertical: true)
          Spacer()
          if voice.recording { Button("完成") { voice.stop() }.buttonStyle(.glassProminent) }
          if let action = voice.retry { Button("重试") { voice.start(action, replay: true) } }
          Button {
            voice.cancel()
          } label: {
            Image(systemName: "xmark")
          }.buttonStyle(.glass).help("关闭或取消")
        }
        if !voice.result.isEmpty {
          ScrollView {
            Text(voice.result).textSelection(.enabled).frame(
              maxWidth: .infinity, alignment: .leading)
          }.frame(height: 150)
          Button("复制") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(voice.result, forType: .string)
            voice.cancel()
          }
        }
      }.padding(16).frame(width: voice.result.isEmpty ? 370 : 460)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }.padding(10)
  }
}

struct VoiceHUD: View {
  let voice: Voice
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private let width: CGFloat = 144
  private let height: CGFloat = 36
  var body: some View {
    if voice.active == nil {
      ResultHUD(voice: voice)
    } else {
      ZStack {
        Capsule().fill(.black)
        if voice.phase == .recording {
          HStack(spacing: 0) {
            control("xmark", label: "取消", prominent: false) { voice.cancel() }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
              ForEach(voice.levels.indices, id: \.self) { i in
                let level = voice.levels[i]
                Capsule().fill(.white).frame(width: 2, height: 3 + 23 * level)
              }
            }.frame(height: 28)
              .animation(
                reduceMotion ? nil : .spring(response: 0.105, dampingFraction: 0.84),
                value: voice.levels
              )
              .accessibilityLabel("正在录音")
            Spacer(minLength: 0)
            control("checkmark", label: "完成录音", prominent: true) { voice.stop() }
          }.padding(.horizontal, 8)
        } else {
          TimelineView(
            .animation(minimumInterval: 1.0 / 60, paused: reduceMotion || voice.processingFinished)
          ) { context in
            let elapsed = max(0, context.date.timeIntervalSince(voice.processingStarted))
            // 按处理耗时非线性推进，等待时逐渐接近完成；真实结果到达时立即补满。
            let progress =
              voice.processingFinished
              ? 1 : reduceMotion ? 0.45 : 0.06 + 0.90 * (1 - exp(-pow(elapsed / 0.7, 1.5)))
            ZStack {
              Rectangle().fill(Color(white: 0.19))
                .frame(width: width * progress, height: height)
                .frame(width: width, alignment: .leading)
              processingTitle(
                elapsed: elapsed, animated: !reduceMotion && !voice.processingFinished)
            }
          }.clipShape(Capsule())
        }
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
          let elapsed = max(0, context.date.timeIntervalSince(voice.rimStarted))
          rim(angle: .degrees(reduceMotion ? 0 : elapsed * 30))
        }
        .allowsHitTesting(false)
      }.foregroundStyle(.white).frame(width: width, height: height)
        .padding(3)
        .onExitCommand { voice.cancel() }
    }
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
    // 压扁渐变的色场，减少颜色经过长直边时的突然加速。边框和柔光共用同一相位。
    let colors =
      gradient
      .frame(width: width, height: height * 2)
      .scaleEffect(x: 1, y: 0.5)
      .frame(width: width, height: height)
    return colors.mask(Capsule().strokeBorder(lineWidth: 1.5))
      .background(colors.mask(Capsule().strokeBorder(lineWidth: 3)).blur(radius: 2).opacity(0.42))
  }

  private func processingTitle(elapsed: Double, animated: Bool) -> some View {
    let title = Text("正在处理").font(.system(size: 12, weight: .semibold)).tracking(0.5)
    // 光带完全离开文字后再循环，短请求也能立即看到第一道光。
    let x = elapsed.truncatingRemainder(dividingBy: 1.2) * 1.5 - 0.2
    return title.foregroundStyle(Color(white: animated ? 0.74 : 1))
      .overlay {
        if animated {
          title.foregroundStyle(
            LinearGradient(
              colors: [.clear, .white, .white, .clear],
              startPoint: UnitPoint(x: x - 0.32, y: 0.35),
              endPoint: UnitPoint(x: x + 0.32, y: 0.65))
          )
          .shadow(color: Color(red: 0.62, green: 0.8, blue: 1), radius: 2.5)
          .accessibilityHidden(true)
        }
      }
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
