import Foundation
import OSLog
import Synchronization

/// 仅采集计时和计数。相对时间单位为毫秒，-1 表示该事件未发生。
public final class SpeechDiagnostics: Sendable {
  @TaskLocal public static var current: SpeechDiagnostics?
  private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "audio-path")
  private let id = String(UUID().uuidString.prefix(8))
  private let origin: UInt64
  private let firstMic = Atomic<Int>(-1)
  private struct Session {
    var firstPCM = -1, lastPCM = -1, maxPCMGap = 0
    var firstHUD = -1, previewEnabled = false
    var pcmBytes = 0, queued = 0, peak = 0, rate = 0, retry = false
  }
  private let state = Mutex(Session())

  public init() { origin = DispatchTime.now().uptimeNanoseconds }
  var ms: Int { Int((DispatchTime.now().uptimeNanoseconds - origin) / 1_000_000) }

  // 音频 tap 线程不加锁、不写日志。
  public func microphoneFrame() {
    if firstMic.load(ordering: .relaxed) < 0 {
      _ = firstMic.compareExchange(expected: -1, desired: ms, ordering: .relaxed)
    }
  }

  public func enqueue(_ bytes: Int, bytesPerSecond: Int, silence: Bool = false) {
    let now = ms
    state.withLock { s in
      if !silence {
        if s.firstPCM < 0 { s.firstPCM = now }
        if s.lastPCM >= 0 { s.maxPCMGap = max(s.maxPCMGap, now - s.lastPCM) }
        s.lastPCM = now
        s.pcmBytes += bytes
      }
      s.rate = bytesPerSecond
      s.queued += bytes
      s.peak = max(s.peak, s.queued)
    }
  }

  public func preview(enabled: Bool) { state.withLock { $0.previewEnabled = enabled } }
  public func hudUpdated() {
    state.withLock { if $0.firstHUD < 0 { $0.firstHUD = ms } }
  }
  public func retrying() { state.withLock { $0.retry = true } }

  public func summary(cancelled: Bool) -> String {
    let s = state.withLock { $0 }
    let peak = s.rate > 0 ? s.peak * 1000 / s.rate : 0
    return "session=\(id) cancelled=\(cancelled) micMs=\(firstMic.load(ordering: .relaxed)) firstPCMms=\(s.firstPCM) lastPCMms=\(s.lastPCM) maxPCMGapMs=\(s.maxPCMGap) pcmBytes=\(s.pcmBytes) peakQueuedMs=\(peak) preview=\(s.previewEnabled) firstHUDms=\(s.firstHUD) retry=\(s.retry)"
  }

  public func finish(cancelled: Bool) {
    let line = summary(cancelled: cancelled)
    Self.logger.notice("\(line, privacy: .public)")
  }

  /// 一条 WebSocket 对应一次握手。任务标识可与 CFNetwork 的连接记录对照。
  final class Connection: NSObject, URLSessionWebSocketDelegate, Sendable {
    private struct Transfer {
      var opened = -1, configured = -1, firstSend = -1, firstSent = -1
      var lastSent = -1, maxGap = 0, maxSend = 0, sending = -1
      var packets = 0, bytes = 0, firstResponse = -1, firstText = -1, final = -1
    }
    private let state = Mutex(Transfer())
    private let session: SpeechDiagnostics
    private let start: Int
    private let taskID: Int
    private let retry: Bool

    init(_ session: SpeechDiagnostics, socket: URLSessionWebSocketTask) {
      self.session = session
      start = session.ms
      taskID = socket.taskIdentifier
      retry = session.state.withLock { $0.retry }
      super.init()
      socket.delegate = self
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
      state.withLock { $0.opened = self.session.ms }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}

    func configured() { state.withLock { $0.configured = session.ms } }
    func sending() {
      let now = session.ms
      state.withLock { s in
        if s.firstSend < 0 { s.firstSend = now }
        s.sending = now
      }
    }
    func sent(_ bytes: Int) {
      let now = session.ms
      state.withLock { s in
        if s.firstSent < 0 { s.firstSent = now }
        if s.lastSent >= 0 { s.maxGap = max(s.maxGap, now - s.lastSent) }
        s.maxSend = max(s.maxSend, now - s.sending)
        s.sending = -1
        s.lastSent = now
        s.packets += 1
        s.bytes += bytes
      }
      // send 完成仅表示本地提交成功，不代表服务端已收到。补传不重复扣减实时队列。
      if !retry { session.state.withLock { $0.queued = max(0, $0.queued - bytes) } }
    }
    func response() {
      state.withLock { if $0.firstResponse < 0 { $0.firstResponse = session.ms } }
    }
    func received(text: Bool, final: Bool) {
      state.withLock { s in
        if text && s.firstText < 0 { s.firstText = session.ms }
        if final { s.final = session.ms }
      }
    }
    func summary() -> String {
      let now = session.ms
      let s = state.withLock { $0 }
      let handshake = s.opened < 0 ? -1 : s.opened - start
      let pending = s.sending < 0 ? 0 : now - s.sending
      let gap = s.lastSent < 0 ? -1 : now - s.lastSent
      return "session=\(session.id) task=\(taskID) retry=\(retry) startMs=\(start) handshakeMs=\(handshake) configMs=\(s.configured) firstSendMs=\(s.firstSend) firstSentMs=\(s.firstSent) packets=\(s.packets) pcmBytes=\(s.bytes) maxGapMs=\(s.maxGap) maxSendMs=\(s.maxSend) pendingMs=\(pending) lastSentAgoMs=\(gap) firstResponseMs=\(s.firstResponse) firstTextMs=\(s.firstText) finalMs=\(s.final)"
    }
    func finish() {
      let line = summary()
      SpeechDiagnostics.logger.notice("\(line, privacy: .public)")
    }
  }

  static func observe(_ socket: URLSessionWebSocketTask) -> Connection? {
    current.map { Connection($0, socket: socket) }
  }
}
