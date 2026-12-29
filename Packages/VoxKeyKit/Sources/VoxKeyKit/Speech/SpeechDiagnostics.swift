import Foundation
import OSLog
import Synchronization

/// 仅采集计时和计数。相对时间单位为毫秒，-1 表示该事件未发生。
public final class SpeechDiagnostics: Sendable {
  @TaskLocal public static var current: SpeechDiagnostics?
  @TaskLocal static var backup = false
  private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "audio-path")
  public let id = String(UUID().uuidString.prefix(8))
  private let origin: UInt64
  private let firstMic = Atomic<Int>(-1)
  // 历史只保存聚合数值，不保存网络地址、提示词、分段文本或音频内容。
  public struct Metrics: Codable, Sendable {
    public fileprivate(set) var backupStarts = 0, backupWins = 0, backupFailures = 0, backupCancelled = 0
    public fileprivate(set) var bothFailed = 0, automaticRetries = 0, reviewRequests = 0
    public fileprivate(set) var uploadedBytes = 0, extraBytes = 0
    public fileprivate(set) var earlyCount = 0, discardedCount = 0, reusedOverlapMS = 0
    public fileprivate(set) var firstHUD = -1, maxHUDGapMS = -1
  }
  public var metrics: Metrics { state.withLock { $0.metrics } }
  private struct Session {
    var metrics = Metrics()
    var lastHUD = -1
    var polishOverlapMS = 0
    var firstPCM = -1, lastPCM = -1, maxPCMGap = 0
    var previewEnabled = false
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
    let now = ms
    state.withLock { s in
      if s.lastHUD < 0 { s.metrics.firstHUD = now }
      else { s.metrics.maxHUDGapMS = max(s.metrics.maxHUDGapMS, now - s.lastHUD) }
      s.lastHUD = now
    }
  }
  public func retrying() {
    state.withLock { $0.retry = true; $0.metrics.automaticRetries += 1 }
  }

  func startedBackup() { state.withLock { $0.metrics.backupStarts += 1 } }
  enum BackupOutcome { case won, cancelled, failed }
  func endedBackup(_ outcome: BackupOutcome, bothFailed: Bool) {
    state.withLock { s in
      switch outcome {
      case .won: s.metrics.backupWins += 1
      case .cancelled: s.metrics.backupCancelled += 1
      case .failed: s.metrics.backupFailures += 1
      }
      if bothFailed { s.metrics.bothFailed += 1 }
    }
  }
  func reviewing() { state.withLock { $0.metrics.reviewRequests += 1 } }
  func uploaded(_ bytes: Int, extra: Int) {
    state.withLock { s in
      s.metrics.uploadedBytes += bytes
      s.metrics.extraBytes += extra
      s.queued = max(0, s.queued - (bytes - extra))
    }
  }

  // 按次持久化明细由历史统一汇总，避免仅统计成功样本或应用重启后分母清零。
  public func dictationFinished(ms: Int, succeeded: Bool) {
    Self.logger.notice("dictation session=\(self.id, privacy: .public) totalMs=\(ms) success=\(succeeded)")
  }

  public func polishFinished(overlapMS: Int, discarded: Bool) {
    state.withLock {
      $0.polishOverlapMS += overlapMS
      $0.metrics.earlyCount += 1
      if discarded { $0.metrics.discardedCount += 1 }
      else { $0.metrics.reusedOverlapMS += overlapMS }
    }
  }

  public func summary(cancelled: Bool) -> String {
    let s = state.withLock { $0 }
    let peak = s.rate > 0 ? s.peak * 1000 / s.rate : 0
    let m = s.metrics
    return "session=\(id) cancelled=\(cancelled) micMs=\(firstMic.load(ordering: .relaxed)) firstPCMms=\(s.firstPCM) lastPCMms=\(s.lastPCM) maxPCMGapMs=\(s.maxPCMGap) pcmBytes=\(s.pcmBytes) peakQueuedMs=\(peak) preview=\(s.previewEnabled) firstHUDms=\(m.firstHUD) hedged=\(m.backupStarts > 0) retry=\(s.retry) earlyCount=\(m.earlyCount) discardedCount=\(m.discardedCount) polishOverlapMs=\(s.polishOverlapMS) reusedOverlapMs=\(m.reusedOverlapMS) backupStarts=\(m.backupStarts) backupWins=\(m.backupWins) backupCancelled=\(m.backupCancelled) backupFailures=\(m.backupFailures) bothFailed=\(m.bothFailed) reviews=\(m.reviewRequests) extraBytes=\(m.extraBytes) maxHUDGapMs=\(m.maxHUDGapMS)"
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
      var replayMS = 0
      var packets = 0, bytes = 0, firstResponse = -1, firstText = -1, final = -1
    }
    private let state = Mutex(Transfer())
    private let session: SpeechDiagnostics
    private let start: Int
    private let taskID: Int
    private let retry: Bool
    private let backup = SpeechDiagnostics.backup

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
    func sent(_ bytes: Int, replayed: Int = 0) {
      let now = session.ms
      state.withLock { s in
        if s.firstSent < 0 { s.firstSent = now }
        if s.lastSent >= 0 { s.maxGap = max(s.maxGap, now - s.lastSent) }
        s.maxSend = max(s.maxSend, now - s.sending)
        // 备用回放没有麦克风采集间隔，只累计实际发送耗时与封段后的限速下限。
        s.replayMS += max(BackupPacing.sealedMS, now - s.sending)
        s.sending = -1
        s.lastSent = now
        s.packets += 1
        s.bytes += bytes
      }
      // send 完成仅表示本地提交成功，不代表服务端已收到。补传不重复扣减实时队列。
      session.uploaded(bytes, extra: retry || backup ? bytes : replayed)
    }
    func estimatedReplayMS() -> Int? {
      let s = state.withLock { $0 }
      guard !backup, !retry, s.opened >= start, s.packets > 0 else { return nil }
      return BackupTiming.recent.estimate(
        handshakeMS: s.opened - start, uploadMS: s.replayMS, packets: s.packets)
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
      return "session=\(session.id) task=\(taskID) backup=\(backup) retry=\(retry) startMs=\(start) handshakeMs=\(handshake) configMs=\(s.configured) firstSendMs=\(s.firstSend) firstSentMs=\(s.firstSent) packets=\(s.packets) pcmBytes=\(s.bytes) maxGapMs=\(s.maxGap) maxSendMs=\(s.maxSend) pendingMs=\(pending) lastSentAgoMs=\(gap) firstResponseMs=\(s.firstResponse) firstTextMs=\(s.firstText) finalMs=\(s.final)"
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
