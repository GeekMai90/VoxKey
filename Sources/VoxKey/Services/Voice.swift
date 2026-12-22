import AVFoundation
import Carbon
import OSLog
import SwiftUI

private let performanceLogger = Logger(
  subsystem: "com.geekmai.VoxKey", category: "voice-performance")

enum VoicePhase: Equatable {
  case idle
  case preparingMicrophone
  case recording
  case processing
}

struct HUDNotice: Equatable {
  let title: String
  var useOriginal = false
  var copyResult = false
  var modelSettings = false
  var microphoneSettings = false
  var seconds: Int? = 2

  static func failure(_ error: Error, action: VoiceAction, hasOriginal: Bool) -> Self {
    let message = error.localizedDescription
    if message.contains("隐私与安全性"), message.contains("麦克风") {
      return Self(title: "未开启麦克风权限", microphoneSettings: true, seconds: 8)
    }
    if message.contains("安全输入框") { return Self(title: "安全输入框已暂停听写") }
    if message.contains("录音时间太短") { return Self(title: "录音时间过短") }
    if message.contains("未检测到语音") || message.contains("没有识别到语音") {
      return Self(title: "未检测到语音")
    }
    let title: String
    if message.hasPrefix("请先在模型服务") {
      return Self(title: "请检查模型配置", useOriginal: hasOriginal && action == .dictation,
        modelSettings: true, seconds: 8)
    } else if message.contains("麦克风") {
      title = "麦克风不可用"
    } else if hasOriginal {
      switch action {
      case .dictation: title = "润色失败"
      case .translate: title = "翻译失败"
      case .ask: title = "回答失败"
      }
    } else if let code = (error as? URLError)?.code,
      [.notConnectedToInternet, .networkConnectionLost].contains(code) {
      title = "网络异常"
    } else {
      title = "识别失败"
    }
    return Self(title: title, useOriginal: hasOriginal && action == .dictation, seconds: 8)
  }
}

@MainActor @Observable final class Voice {
  static let shared = Voice()
  var active: VoiceAction?
  var phase = VoicePhase.idle
  var rimStarted = Date()
  var processingStarted = Date()
  var processingFinished = false
  var modelSettingsRequest: UUID?
  private(set) var notice: HUDNotice?
  private(set) var slowProcessing = false
  private var recoveringSpeech = false
  private var delayTask: Task<Void, Never>?
  var processingLabel: String {
    guard slowProcessing else { return "正在处理" }
    return recoveringSpeech ? "正在重试" : "耐心等待"
  }

  // 从停录或手动重试开始计时，自动重传和润色不重置等待时间。
  private func beginProcessingFeedback() {
    delayTask?.cancel()
    slowProcessing = false
    processingStarted = Date()
    delayTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(10))
      guard !Task.isCancelled, let self, self.phase == .processing,
        !self.processingFinished else { return }
      self.slowProcessing = true
    }
  }

  func dismissNoticeIfSafe(_ current: HUDNotice) {
    guard notice == current, active == nil else { return }
    if retry != nil || current.copyResult || current.useOriginal {
      let history = HistoryStore.shared
      guard history.warning == nil, let entry = history.entry(historyID),
        entry.audioSaved == true || !entry.original.isEmpty || !entry.output.isEmpty else { return }
    }
    cancel()
  }

  func showNoticeDetails() {
    guard notice != nil else { return }
    notice = nil
    show()
  }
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
  private(set) var hudPresented = false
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
      notice = HUDNotice.failure(error, action: .dictation, hasOriginal: false)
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
      notice = HUDNotice(title: status)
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
    beginProcessingFeedback()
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
    if notice != nil { cancel(); return }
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
    delayTask?.cancel()
    notice = nil
    slowProcessing = false
    recoveringSpeech = false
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
    hidePanel()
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
    forcedModeID: UUID? = nil, useOriginal: Bool = false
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
        notice = HUDNotice(title: "请查看最新历史记录", seconds: 8)
        show()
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
    notice = nil
    slowProcessing = false
    recoveringSpeech = replay && !demoMode && !useOriginal
    active = action
    phase = replay ? .processing : .preparingMicrophone
    rimStarted = Date()
    levels = RecordingWaveform.silence
    monitorEscape()
    if replay { beginProcessingFeedback() }
    processingFinished = false
    retry = nil
    isError = false
    isAskResult = false
    hudExpanded = false
    liveConfirmedTranscript = ""
    liveInterimTranscript = ""
    if !replay { latestPartialTranscript = "" }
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
    let trace = replay ? nil : SpeechDiagnostics()
    let capture = Capture()
    capture.diagnostics = trace
    if !replay { mic = capture }
    job = SpeechDiagnostics.$current.withValue(trace) { Task { @MainActor in
      defer {
        trace?.finish(cancelled: Task.isCancelled)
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
                    trace?.enqueue(silencePacket.count, bytesPerSecond: speechCapabilities.bytesPerSecond, silence: true)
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
                trace?.enqueue(data.count, bytesPerSecond: speechCapabilities.bytesPerSecond)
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
          trace?.preview(enabled: allowLivePreview)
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
                if !formattedFull.isEmpty { trace?.hudUpdated() }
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
              trace?.retrying()
              recoveringSpeech = true
              let recoveryStart = ContinuousClock.now
              let retryContext = speechContext
              let retryAudio: @Sendable (Data) async throws -> String = { pcm in
                try Task.checkCancellation()
                return try await speechAdapter.recognize(
                  service: speechService, words: words, context: retryContext,
                  audio: AsyncStream { $0.yield(pcm); $0.finish() },
                  warmup: nil, onPartial: nil)
              }
              if let plan = error as? SpeechSegmentRecovery {
                performanceLogger.info("ASR retrying \(plan.missingCount) failed segments only")
                text = try await plan.recover(using: retryAudio)
              } else {
                performanceLogger.info("ASR single stream failed, retrying once with local audio")
                text = try await retryAudio(self.audio)
              }
              performanceLogger.info("ASR recovered in \(String(describing: recoveryStart.duration(to: .now)), privacy: .public)")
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
          recoveringSpeech = false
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
        let shouldPolish = action == .dictation && !llmPolishDisabled && !skipShort && !useOriginal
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
        delayTask?.cancel()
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
        if !useOriginal && insertion == .inserted && action == .dictation && resolvedMode.autoSend != .none {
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
          case .translate, .dictation:
            let uncertain = insertion == .unconfirmed
            isError = !autoCopied || uncertain
            if demoMode {
              status = "处理结果"
            } else if autoCopied {
              status = uncertain ? "未确认上屏，已复制" : "已复制，按 ⌘V 粘贴"
              notice = HUDNotice(title: status, seconds: 3)
            } else {
              status = uncertain ? "未确认上屏" : "未能上屏"
              notice = HUDNotice(title: status, copyResult: true, seconds: 10)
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
        delayTask?.cancel()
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
        var feedback = HUDNotice.failure(error, action: action, hasOriginal: !original.isEmpty)
        if retry != nil || !result.isEmpty { feedback.seconds = 10 }
        // 未保存的音频和临时字幕可能是唯一副本，不能随倒计时丢弃。
        if !partialFallback.isEmpty || (retry != nil && original.isEmpty
          && history.entry(recordID)?.audioSaved != true) || (!result.isEmpty && history.warning != nil) {
          feedback.seconds = nil
        }
        notice = feedback
        show()
      }
    } }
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
  private func hidePanel() {
    panel?.orderOut(nil)
    hudPresented = false
    panel?.alphaValue = 1
  }

  private func dismissPanelSmoothly() {
    guard let panel, panel.isVisible else { return }
    let token = UUID()
    panelFadeToken = token
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.12
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = 0
    } completionHandler: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.panelFadeToken == token else { return }
        self.hidePanel()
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
    hudPresented = true
    panel.alphaValue = 1
    let bottomMargin: CGFloat = 60
    if active != nil || notice != nil {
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
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(16))
        guard self.generation == currentGeneration, self.active == nil else { return }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
          self.hudExpanded = true
        }
      }
    }
  }
}
