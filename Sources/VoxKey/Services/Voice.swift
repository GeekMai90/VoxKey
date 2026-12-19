import AVFoundation
import SwiftUI

@MainActor struct Destination {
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
  func insert(_ text: String) async -> Bool {
    guard let element, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      let current = Self.focus(pid), CFEqual(element, current), !secure
    else { return false }
    if AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
      == .success
    {
      return true
    }
    guard AXIsProcessTrusted(), let source = CGEventSource(stateID: .combinedSessionState),
      let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
    else { return false }
    let board = NSPasteboard.general
    let saved =
      board.pasteboardItems?.map { item in
        item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
      } ?? []
    board.clearContents()
    guard board.setString(text, forType: .string) else { return false }
    let change = board.changeCount
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    // 给目标应用时间读取剪贴板，期间用户复制的新内容必须保留。
    try? await Task.sleep(for: .milliseconds(600))
    if board.changeCount == change {
      board.clearContents()
      board.writeObjects(
        saved.map { entries in
          let item = NSPasteboardItem()
          for (type, data) in entries { item.setData(data, forType: type) }
          return item
        })
    }
    return true
  }
}

@MainActor @Observable final class Voice {
  static let shared = Voice()
  let auth = CodexAuthentication()
  var active: VoiceAction?
  var processingStarted = Date()
  var processingFinished = false
  var levels = Array(repeating: 0.0, count: 9)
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
  private var audio = Data()
  private var generation = UUID()
  private init() { auth.refresh() }

  func demo() {
    guard active == nil else { return }
    cancel()
    destination = nil
    do {
      audio = try SpeechConnectionValidator.sample()
      start(.dictation, replay: true)
    } catch {
      status = error.localizedDescription
      show()
    }
  }
  func trigger(_ action: VoiceAction, held: Bool = false) {
    if let active {
      if active == action && !self.held { stop() } else { NSSound.beep() }
      return
    }
    cancel()
    destination = Destination()
    guard destination?.secure != true else {
      status = "密码框中已暂停语音输入"
      show()
      return
    }
    self.held = held
    start(action, replay: false)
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
    limit?.cancel()
    processingStarted = Date()
    status = "正在识别…"
    mic.stop()
    self.mic = nil
    show()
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
    levels = Array(repeating: 0.0, count: 9)
    panel?.orderOut(nil)
    result = ""
    original = ""
    audio = Data()
    status = ""
    retry = nil
  }
  func start(_ action: VoiceAction, replay: Bool) {
    guard active == nil else { return }
    let id = UUID()
    generation = id
    active = action
    processingStarted = Date()
    processingFinished = false
    retry = nil
    if replay { result = "" }
    status = replay ? "正在处理…" : "正在准备麦克风…"
    show()
    let capture = Capture()
    if !replay { mic = capture }
    job = Task {
      defer { capture.stop() }
      do {
        if original.isEmpty {
          guard let key = SecretStore.read("volcengine.apiKey"), !key.isEmpty else {
            throw VoxError("请先在 AI 服务中保存豆包密钥")
          }
          let prefs = UserDefaults.standard
          let resource =
            prefs.string(forKey: "volcengine.asrResourceID") ?? "volc.seedasr.sauc.duration"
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
            try await capture.start(prefs.string(forKey: "mic") ?? "")
            try Task.checkCancellation()
            recording = true
            status = action.title + " · 正在聆听"
            show()
            if prefs.object(forKey: "indicator") as? Bool == false { panel?.orderOut(nil) }
            limit = Task {
              try? await Task.sleep(for: .seconds(180))
              if !Task.isCancelled && generation == id { stop() }
            }
            forward = Task {
              for await data in capture.stream {
                guard generation == id && !Task.isCancelled else { break }
                let values = data.withUnsafeBytes { raw in
                  Array(raw.bindMemory(to: Int16.self))
                }
                if !values.isEmpty {
                  let step = max(1, values.count / 9)
                  levels = (0..<9).map { bar in
                    let samples = values.dropFirst(bar * step).prefix(step)
                    let rms = sqrt(
                      samples.reduce(0.0) { $0 + pow(Double($1) / 32768, 2) }
                        / Double(max(1, samples.count)))
                    return min(1, pow(rms * 8, 0.65))
                  }
                }
                audio.append(data)
                pipe.continuation.yield(data)
              }
              pipe.continuation.finish()
            }
          }
          let text = try await SpeechConnectionValidator.recognize(
            key, resource, words, pipe.stream)
          try Task.checkCancellation()
          original = text
          audio = Data()
        }
        let text: String
        let app = destination?.bundle ?? ""
        let skill = Skills.load().resolve(app)
        if action == .dictation && skill == nil {
          text = original
        } else {
          status = "ChatGPT · " + (action == .dictation ? skill?.name ?? "听写" : action.title) + "…"
          guard let cli = CodexAuthentication.executableURL(),
            await CodexAuthentication.signedIn(cli)
          else { throw VoxError("请在 AI 服务中通过 ChatGPT 登录 Codex") }
          try Task.checkCancellation()
          text = try await action.process(original, promptText: skill?.prompt, executable: cli)
        }
        try Task.checkCancellation()
        processingFinished = true
        try await Task.sleep(for: .milliseconds(220))
        try Task.checkCancellation()
        result = text
        let inserted = action == .ask ? false : await destination?.insert(text) == true
        guard generation == id else { return }
        if inserted {
          guard generation == id else { return }
          active = nil
          status = "已输入"
          panel?.orderOut(nil)
        } else {
          active = nil
          switch action {
          case .ask: status = "快速问答"
          case .translate: status = "英文翻译完成，可复制结果"
          case .dictation: status = (skill.map { "已应用" + $0.name } ?? "豆包原文") + "，可复制结果"
          }
          show()
        }
      } catch {
        guard generation == id else { return }
        limit?.cancel()
        recording = false
        mic = nil
        active = nil
        status = error.localizedDescription
        result = original
        if !audio.isEmpty || !original.isEmpty { retry = action }
        show()
      }
    }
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
          Image(systemName: voice.recording ? "waveform" : "mic.fill").foregroundStyle(.tint)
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
  private let width: CGFloat = 168
  private let height: CGFloat = 42
  private var volume: Double {
    voice.levels.reduce(0, +) / Double(max(1, voice.levels.count))
  }
  var body: some View {
    if voice.active == nil {
      ResultHUD(voice: voice)
    } else {
      ZStack {
        Capsule().fill(.black)
        if voice.recording {
          HStack(spacing: 0) {
            control("xmark", label: "取消", prominent: false) { voice.cancel() }
            Spacer(minLength: 0)
            HStack(spacing: 3) {
              ForEach(0..<9) { i in
                // 中心包络保持山峰轮廓，幅度来自真实音量。
                let envelope = 1 - Double(abs(i - 4)) / 5
                Capsule().fill(.white).frame(width: 3, height: 3 + 22 * volume * envelope)
              }
            }.frame(width: 54, height: 26)
              .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: voice.levels)
              .accessibilityLabel("正在录音")
            Spacer(minLength: 0)
            control("checkmark", label: "完成录音", prominent: true) { voice.stop() }
          }.padding(.horizontal, 9)
        } else {
          TimelineView(
            .animation(minimumInterval: 0.05, paused: reduceMotion || voice.processingFinished)
          ) { context in
            let elapsed = max(0, context.date.timeIntervalSince(voice.processingStarted))
            // 服务没有百分比，等待动画最多到九成，真实响应后才填满。
            let progress =
              voice.processingFinished
              ? 1 : reduceMotion ? 0.45 : 0.08 + 0.82 * (1 - exp(-elapsed / 8))
            Rectangle().fill(Color(white: 0.19))
              .frame(width: width * progress, height: height)
              .frame(width: width, alignment: .leading)
              .animation(
                reduceMotion ? nil : .easeOut(duration: 0.18), value: voice.processingFinished)
          }.clipShape(Capsule())
          Text("思考中").font(.system(size: 14, weight: .semibold)).tracking(1)
        }
        Capsule().strokeBorder(
          LinearGradient(
            colors: [.yellow, .orange, .pink, .purple, .blue, .cyan],
            startPoint: .topLeading, endPoint: .bottomTrailing),
          lineWidth: 2
        )
        .allowsHitTesting(false)
      }.foregroundStyle(.white).frame(width: width, height: height)
        .padding(4)
        .onExitCommand { voice.cancel() }
    }
  }
  private func control(
    _ symbol: String, label: String, prominent: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
        .foregroundStyle(prominent ? .black : .white)
        .frame(width: 26, height: 26)
        .background(prominent ? Color.white : Color(white: 0.22), in: Circle())
        .frame(width: 30, height: 32)
        .contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(label).help(label)
  }
}
