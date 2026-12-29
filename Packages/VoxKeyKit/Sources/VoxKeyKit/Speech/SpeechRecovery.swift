import Foundation
import Synchronization
import OSLog

extension VoxError {
  // 只匹配服务器返回空终帧且没有任何中间文字的情况，不把普通连接失败当成静音。
  static let emptyTranscript = VoxError("未检测到语音，请重试", retryable: false)
}

/// 所有自动恢复入口共用同一判定。内容问题只能交给显式复核，不能用重连碰运气。
public enum SpeechRecoveryPolicy {
  public enum Action: Equatable, Sendable {
    case stop, reviewSegment, recoverMissing, retryTransport
  }

  public static func action(for error: Error, mayReview: Bool = false, exhausted: Bool = false) -> Action {
    if exhausted || error is CancellationError { return .stop }
    if let issue = error as? SpeechReview {
      return mayReview && (issue == .incomplete || issue == .amount) ? .reviewSegment : .stop
    }
    if let plan = error as? SpeechSegmentRecovery { return plan.missingCount > 0 ? .recoverMissing : .stop }
    return (error as? VoxError)?.retryable == false ? .stop : .retryTransport
  }

  // 已进入最终收尾的静音短段仍保留原恢复范围，与预读窗口分开。
  static let tailContextLimit = 70_400
}

/// 分段任务全部结束后才交给上层恢复。保存失败段及短尾复核所需的有限前文，不持有服务凭据。
public struct SpeechSegmentRecovery: LocalizedError, Sendable {
  enum Part: Sendable {
    case final(String)
    case missing(Data)
  }
  enum QuietTailCheck: Sendable {
    case none
    case afterSilence
    case afterHardCut

    var maxBytes: Int {
      switch self {
      case .none: 0
      case .afterSilence: 2 * 32_000
      case .afterHardCut: 48_000
      }
    }
  }
  var parts: [Part] = []
  var boundaries: [Int: SpeechBoundary] = [:]

  // 保留补传前的切点信息。即使任一侧走了分段恢复，也必须经过相同的边界检查。
  typealias Review = @Sendable (Data) async throws -> String
  func resolved(prepared: [Int: Review] = [:], using verify: Review) async throws -> String {
    guard !boundaries.isEmpty else { return try merged() }
    guard missingCount == 0 else { throw self }
    var result = ""
    for (index, part) in parts.enumerated() {
      guard case .final(let text) = part else { throw self }
      if let boundary = boundaries[index] {
        do {
          result = try await boundary.merge(result, text) { pcm in
            if let existing = prepared[index] { return try await existing(pcm) }
            return try await verify(pcm)
          }
        } catch let issue as SpeechReview {
          try Task.checkCancellation()
          // 未通过的重叠区两侧都保留，连同后续终稿交给用户核对。草稿绝不当作识别成功。
          var draft = result
          for i in index..<parts.count {
            guard case .final(let part) = parts[i] else { throw self }
            if boundaries[i] != nil { draft += "\n【此处分段可能重复或缺字，请核对】\n" }
            draft += part
          }
          throw SpeechReview.boundary(draft: draft, amountConflict: issue == .amount)
        }
      } else {
        result = Self.joinSegments([result, text])
      }
    }
    guard !result.isEmpty else { throw SpeechReview.incomplete }
    return result
  }
  var quietTailCheck: QuietTailCheck = .none
  var tailContext: (previous: String, pcm: Data)?

  // 用上一段末尾的已定稿文字作为锚点。对齐失败时不猜测，也不重放整段正文。
  static func recoveredSuffix(previous: String, verified: String) throws -> String {
    let anchor = TranscriptIntegrity.compact(previous)
    let clean = TranscriptIntegrity.compact(verified)
    let limit = min(anchor.count, clean.count)
    guard limit >= 8 else { throw SpeechReview.tail }
    for n in stride(from: limit, through: 8, by: -1) {
      guard anchor.suffix(n) == clean.prefix(n) else { continue }
      var seen = 0
      for index in verified.indices where verified[index].isLetter || verified[index].isNumber {
        seen += 1
        if seen == n {
          let rest = verified[verified.index(after: index)...]
          return String(rest.drop(while: { $0.isWhitespace || "。，、！？,!?".contains($0) }))
        }
      }
    }
    throw SpeechReview.tail
  }

  // 末尾停顿中的短促碰撞声也会触发单窗 RMS。仅对两次空终帧的短尾段复核，
  // 出现持续声音或累积声音较多时仍按识别失败处理。
  static func hasOnlyBriefImpulses(_ pcm: Data, maxBytes: Int = 2 * 32_000) -> Bool {
    guard pcm.count <= maxBytes else { return false }
    var consecutive = 0
    var total = 0
    for start in stride(from: 0, to: pcm.count, by: 320) {
      let end = min(start + 320, pcm.count)
      if SpeechAudio.rmsEnergy(pcm, range: start..<end) >= 0.0015 {
        consecutive += 1
        total += 1
        if consecutive >= 6 || total > 12 { return false }
      } else {
        consecutive = 0
      }
    }
    return true
  }
  public var missingCount: Int {
    parts.count { if case .missing = $0 { true } else { false } }
  }
  public var errorDescription: String? { "有 \(missingCount) 段录音未完成识别" }

  /// 串行补传，每段最多一次，短尾再次为空时另做一次带前文复核。任何一段失败都不能把不完整的结果交给上屏。
  public func recover(using recognize: @Sendable (Data) async throws -> String) async throws -> String {
    var completed = self
    for (index, part) in parts.enumerated() {
      try Task.checkCancellation()
      guard case .missing(let pcm) = part else { continue }
      do {
        let input = tailContext != nil && index == parts.count - 1 && pcm.count < 3200
          ? pcm + Data(count: 3200 - pcm.count) : pcm
        let text = try await recognize(input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VoxError("分段识别结果为空，请重试") }
        completed.parts[index] = .final(text)
      } catch let error as VoxError where error == .emptyTranscript {
        if let tailContext, index == parts.count - 1 {
          let verified: String
          do { verified = try await recognize(tailContext.pcm) }
          catch let error as VoxError where error == .emptyTranscript { throw SpeechReview.tail }
          let suffix = try Self.recoveredSuffix(previous: tailContext.previous, verified: verified)
          guard !suffix.isEmpty || (pcm.count >= 3200 &&
            Self.hasOnlyBriefImpulses(pcm, maxBytes: quietTailCheck.maxBytes))
          else { throw SpeechReview.tail }
          completed.parts[index] = .final(suffix)
          continue
        }
        guard quietTailCheck != .none, index > 0, index == parts.count - 1,
          Self.hasOnlyBriefImpulses(pcm, maxBytes: quietTailCheck.maxBytes)
        else {
          throw VoxError("部分录音未能识别，请重试")
        }
        completed.parts[index] = .final("")
      }
    }
    try Task.checkCancellation()
    return try await completed.resolved(using: recognize)
  }

  /// 拼接跨段识别文本；若相邻段首尾均为 ASCII 字母/数字，自动补一个空格避免英文单词或数字黏连。
  public static func joinSegments(_ parts: [String]) -> String {
    var result = ""
    for raw in parts {
      guard !raw.isEmpty else { continue }
      if let prev = result.last, let next = raw.first,
        prev.isASCII && (prev.isLetter || prev.isNumber),
        next.isASCII && (next.isLetter || next.isNumber)
      {
        result.append(" ")
      }
      result += raw
    }
    return result
  }

  func merged() throws -> String {
    var texts: [String] = []
    texts.reserveCapacity(parts.count)
    for part in parts {
      guard case .final(let text) = part else { throw self }
      texts.append(text)
    }
    let result = Self.joinSegments(texts)
    guard !result.isEmpty else { throw VoxError("未检测到语音，请重试", retryable: false) }
    return result
  }
}

/// 只在进程内保留最近五分钟的五段耗时。以当前段包数折算，避免长段抬高短段预算。
final class BackupTiming: Sendable {
  static let recent = BackupTiming()
  private struct Sample: Sendable {
    let time: ContinuousClock.Instant
    let handshakeMS: Int
    let uploadMS: Int
    let packets: Int
  }
  private let history = Mutex<[Sample]>([])

  func estimate(handshakeMS: Int, uploadMS: Int, packets: Int,
                now: ContinuousClock.Instant = .now) -> Int {
    history.withLock { samples in
      samples.removeAll { now - $0.time > .seconds(300) }
      samples.append(Sample(time: now, handshakeMS: handshakeMS, uploadMS: uploadMS,
                            packets: max(1, packets)))
      if samples.count > 5 { samples.removeFirst() }
      let costs = samples.map { $0.handshakeMS + $0.uploadMS * packets / $0.packets }.sorted()
      return (costs[(costs.count - 1) / 2] + costs[costs.count / 2]) / 2
    }
  }
}

/// 生产端结束分段时启动。即使发送端堵在普通音频包或尾包，也能取消对应连接。
final class SpeechFinishWatch: Sendable {
  struct Budget {
    let start: ContinuousClock.Instant
    let idle: Duration
    var latest: ContinuousClock.Instant
    init(bytes: Int, now: ContinuousClock.Instant) {
      start = now
      latest = now
      // 16 kHz 单声道 Int16，按 10、20、35 秒分档。
      switch bytes {
      case ...320_000: idle = .seconds(4)
      case ...640_000: idle = .seconds(5)
      case ...1_120_000: idle = .seconds(6)
      default: idle = .seconds(8)
      }
    }
    var deadline: ContinuousClock.Instant { min(start + .seconds(15), latest + idle) }
  }

  private struct State {
    var socket: URLSessionWebSocketTask?
    var budget: Budget?
    var timer: Task<Void, Never>?
    var ended = false
    var expired = false
    var protected = false, tail = false, backup = false, received = false
    var sent = 0
    var firstAudio: ContinuousClock.Instant?
    var lastUpload: ContinuousClock.Instant?
    var textChanged: ContinuousClock.Instant?
    var confirmedChanged: ContinuousClock.Instant?
    var tailSent: ContinuousClock.Instant?
    var rolling = false
    var replayMS = 0
    var phrases: [SpeechPhrase] = []
    var backupPhrases: [SpeechPhrase]?
  }
  let prefixBytes: Int
  init(prefixBytes: Int = 0) { self.prefixBytes = prefixBytes }
  private let state = Mutex(State())
  // 主连接被取消时仍可能迟到，不能让它覆盖胜出连接的时间证据。
  func record(_ phrases: [SpeechPhrase]) { state.withLock { $0.phrases = phrases } }
  func selectBackup(_ phrases: [SpeechPhrase]) { state.withLock { $0.backupPhrases = phrases } }
  var phrases: [SpeechPhrase] { state.withLock { $0.backupPhrases ?? $0.phrases } }
  var sealed: Bool { state.withLock { $0.budget != nil } }
  var timedOut: Bool { state.withLock { $0.expired } }

  var stopped: Bool { state.withLock { $0.ended && !$0.expired } }
  var isProtected: Bool { state.withLock { $0.protected } }
  func protect() { state.withLock { $0.protected = true } }
  func sendingTail() { state.withLock { $0.tail = true } }
  var prematureFinal: Bool { state.withLock { $0.protected && !$0.tail } }
  var backupStarted: Bool { state.withLock { $0.backup } }
  func markBackup() { state.withLock { $0.backup = true } }

  func uploaded(_ bytes: Int, now: ContinuousClock.Instant = .now) {
    guard bytes > 0 else { return }
    state.withLock { s in
      // 上传回调可能早于首包入队后的积压检查。
      if s.firstAudio == nil { s.firstAudio = now }
      s.sent += bytes
      s.lastUpload = now
    }
  }
  func responded(changed: Bool = false, confirmed: Bool = false, now: ContinuousClock.Instant = .now) {
    state.withLock { s in
      s.received = true
      if changed { s.textChanged = now }
      if confirmed { s.confirmedChanged = now }
    }
  }

  func sentTail(replayMS: Int? = nil, now: ContinuousClock.Instant = .now) {
    state.withLock {
      $0.tailSent = now
      $0.replayMS = replayMS ?? 0
    }
  }

  func prioritizeAtStop() { state.withLock { $0.rolling = false } }

  struct RecoveryWindow {
    let rolling: Bool
    let earliestMS: Int
    let limitMS: Int

    init(rolling: Bool, responsive: Bool, replayMS: Int) {
      // 录音中仍有时间等主连接；没有正常上传尾包或没有响应时不延后救援。
      self.rolling = rolling && responsive
      let extra = responsive ? min(1000, max(0, replayMS - 400)) : 0
      earliestMS = self.rolling ? 3600 + min(800, extra) : 1200 + extra
      limitMS = self.rolling ? 4800 : min(2600, earliestMS + 600)
    }
  }

  private static func window(_ s: State) -> RecoveryWindow {
    RecoveryWindow(rolling: s.rolling, responsive: s.received && s.tailSent != nil, replayMS: s.replayMS)
  }

  var recoveryWindow: RecoveryWindow { state.withLock { Self.window($0) } }

  // 心跳、重复字幕不能无限延后补救。最近有新字或定稿时给主连接短暂宽限。
  func shouldRecover(sealedAt: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> Bool {
    state.withLock { s in
      let elapsed = now - sealedAt
      let budget = Self.window(s)
      guard elapsed >= .milliseconds(budget.earliestMS) else { return false }
      if elapsed >= .milliseconds(budget.limitMS) { return true }
      if let at = s.confirmedChanged, now - at < .milliseconds(600) { return false }
      if let at = s.textChanged, now - at < .milliseconds(400) { return false }
      if let at = s.tailSent, now - at < .milliseconds(350) { return false }
      return true
    }
  }
  func stalled(bytes: Int, now: ContinuousClock.Instant = .now) -> Bool {
    state.withLock { s in
      // 分段准备和等待首包的时间不属于网络阻塞。
      guard bytes > 0 else { return false }
      let first = s.firstAudio ?? now
      s.firstAudio = first
      let blocked = bytes - s.sent >= 48_000 && now - (s.lastUpload ?? first) >= .milliseconds(800)
      let noReply = !s.received && s.sent >= 80_000 && now - first >= .milliseconds(2500)
      return blocked || noReply
    }
  }

  func attach(_ socket: URLSessionWebSocketTask) {
    let cancel = state.withLock { state in
      if state.ended { return true }
      state.socket = socket
      return false
    }
    if cancel { socket.cancel() }
  }

  func progress() {
    state.withLock { $0.budget?.latest = .now }
  }

  func finish(bytes: Int, rolling: Bool = false) {
    state.withLock { state in
      guard !state.ended, state.budget == nil else { return }
      let budget = Budget(bytes: bytes, now: .now)
      state.rolling = rolling
      state.budget = budget
      state.timer = Task { [weak self] in
        var deadline = budget.deadline
        while !Task.isCancelled {
          do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
          guard let next = self?.checkDeadline() else { return }
          deadline = next
        }
      }
    }
  }

  private func checkDeadline() -> ContinuousClock.Instant? {
    let decision = state.withLock { state -> (ContinuousClock.Instant?, URLSessionWebSocketTask?) in
      guard !state.ended, let budget = state.budget else { return (nil, nil) }
      if budget.deadline > .now { return (budget.deadline, nil) }
      state.expired = true
      state.ended = true
      return (nil, state.socket)
    }
    decision.1?.cancel()
    return decision.0
  }

  func stop(cancel: Bool = false) {
    let socket = state.withLock { state in
      state.ended = true
      state.timer?.cancel()
      state.timer = nil
      defer { state.socket = nil }
      return state.socket
    }
    if cancel { socket?.cancel() }
  }
}

/// 超时竞速仍只有一次。前段确实靠备用流完成时，允许后段在上传持续阻塞时再救援一次。
final class SpeechBackupSlot: Sendable {
  private let used = Atomic(false)
  private let winner = Atomic<Int>(-1)
  private let rescued = Atomic(false)
  func claim() -> Bool { !used.exchange(true, ordering: .relaxed) }
  var available: Bool { !used.load(ordering: .relaxed) }
  func won(index: Int) {
    _ = winner.compareExchange(expected: -1, desired: index, ordering: .relaxed)
  }
  func claimTransport(index: Int) -> Bool {
    let previous = winner.load(ordering: .relaxed)
    return previous >= 0 && index > previous && !rescued.exchange(true, ordering: .relaxed)
  }
}

/// 备用回放先追平已有字幕才允许接管，落后连接不能覆盖新字幕。绝不参与终稿选择。
final class SpeechPreviewRelay: Sendable {
  private struct State {
    var count = 0
    var backup = false
    var closed = false
  }
  private let state = Mutex(State())
  func close() { state.withLock { $0.closed = true } }

  func deliver(_ partial: SpeechPartialTranscript, backup: Bool,
               to update: @Sendable (SpeechPartialTranscript) -> Void) {
    let count = partial.fullText.count
    state.withLock { state in
      guard !state.closed, count > 0 else { return }
      if backup != state.backup {
        guard count > state.count else { return }
        state.backup = backup
      }
      state.count = count
      update(partial)
    }
  }
}

/// 以每包起发时间为基准，发送本身的耗时抵扣间隔，不在最后一包后额外睡眠。
enum BackupPacing {
  static let sealedMS = 4
  static func interval(sealed: Bool) -> Duration {
    sealed ? .milliseconds(sealedMS) : .milliseconds(6)
  }
  static func remaining(sealed: Bool, elapsed: Duration) -> Duration {
    max(.zero, interval(sealed: sealed) - elapsed)
  }
}

/// 由同一个事件循环串行分发历史与新增 PCM，避免切换时重叠或漏帧。
enum SpeechStreamRace {
  typealias Run = @Sendable (AsyncStream<Data>, SpeechFinishWatch, Bool) async throws -> String
  private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "audio-path")
  private enum Event: Sendable {
    case audio(Data), sealed(ContinuousClock.Instant), delayed
    case completed(Bool, Result<String, Error>)
  }

  static func recognize(
    _ input: AsyncStream<Data>, primary: SpeechFinishWatch,
    slot: SpeechBackupSlot = SpeechBackupSlot(), index: Int = 0, run: @escaping Run
  ) async throws -> String {
    let events = AsyncStream<Event>.makeStream()
    let main = AsyncStream<Data>.makeStream()
    let spare = AsyncStream<Data>.makeStream()
    let secondary = SpeechFinishWatch()
    primary.protect()
    secondary.protect()
    func launch(_ stream: AsyncStream<Data>, watch: SpeechFinishWatch, backup: Bool) -> Task<Void, Never> {
      Task {
        let result: Result<String, Error>
        do {
          let text = try await SpeechDiagnostics.$backup.withValue(backup) {
            try Task.checkCancellation()
            return try await run(stream, watch, backup)
          }
          guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoxError.emptyTranscript
          }
          result = .success(text)
        } catch {
          result = .failure(error)
        }
        events.continuation.yield(.completed(backup, result))
      }
    }
    let original = launch(main.stream, watch: primary, backup: false)
    let pump = Task {
      for await chunk in input {
        if Task.isCancelled { return }
        events.continuation.yield(.audio(chunk))
      }
      let end = ContinuousClock.now
      events.continuation.yield(.sealed(end))
      for ms in stride(from: 1200, through: 4800, by: 200) {
        do { try await Task.sleep(until: end + .milliseconds(ms), clock: .continuous) }
        catch { return }
        guard slot.available, !primary.stopped else { return }
        if ms == 1200 {
          let window = primary.recoveryWindow
          logger.notice("ASR backup policy rolling=\(window.rolling) segment=\(index) earliestMS=\(window.earliestMS) limitMS=\(window.limitMS)")
        }
        events.continuation.yield(.delayed)
      }
    }
    var backup: Task<Void, Never>?
    var outcome = SpeechDiagnostics.BackupOutcome.cancelled
    var bothFailed = false
    defer {
      if backup != nil { SpeechDiagnostics.current?.endedBackup(outcome, bothFailed: bothFailed) }
      events.continuation.finish()
      pump.cancel()
      original.cancel()
      backup?.cancel()
      main.continuation.finish()
      spare.continuation.finish()
      primary.stop(cancel: true)
      secondary.stop(cancel: true)
    }
    var cache = Data()
    var bytes = 0
    var sealedAt: ContinuousClock.Instant?
    var sealed: Bool { sealedAt != nil }
    var failed = false
    enum Trigger: String { case upload, rolling, final, disconnected }
    func startBackup(reason: Trigger) {
      let transport = reason == .upload
      guard !primary.stopped, backup == nil, bytes >= 3200,
        SpeechAudio.hasAudibleAudio(cache),
        slot.claim() || (transport && slot.claimTransport(index: index)) else { return }
      primary.markBackup()
      SpeechDiagnostics.current?.startedBackup()
      let wait = sealedAt.map { $0.duration(to: .now) } ?? .zero
      logger.notice("ASR backup started segment=\(index) reason=\(reason.rawValue, privacy: .public) afterSeal=\(sealed) wait=\(String(describing: wait), privacy: .public) bytes=\(bytes)")
      spare.continuation.yield(cache)
      cache = Data()
      if sealed {
        secondary.finish(bytes: bytes)
        spare.continuation.finish()
      }
      backup = launch(spare.stream, watch: secondary, backup: true)
    }
    for await event in events.stream {
      try Task.checkCancellation()
      switch event {
      case .audio(let chunk):
        bytes += chunk.count
        main.continuation.yield(chunk)
        if backup != nil {
          spare.continuation.yield(chunk)
        } else {
          // 前段可能尚未决出胜负，新段必须从第一包开始保留，不能从中间补传。
          cache.append(chunk)
          if primary.stalled(bytes: bytes) { startBackup(reason: .upload) }
        }
      case .sealed(let end):
        sealedAt = end
        main.continuation.finish()
        if backup != nil {
          secondary.finish(bytes: bytes)
          spare.continuation.finish()
        }
      case .delayed:
        if let sealedAt, primary.shouldRecover(sealedAt: sealedAt) {
          startBackup(reason: primary.recoveryWindow.rolling ? .rolling : .final)
        }
      case .completed(let isBackup, let result):
        if case .success(let text) = result, sealed {
          if isBackup {
            outcome = .won
            primary.selectBackup(secondary.phrases)
            slot.won(index: index)
          }
          if backup != nil { logger.notice("ASR race completed backupWon=\(isBackup)") }
          return text
        }
        let error: Error
        if case .failure(let cause) = result { error = cause }
        else { error = VoxError("识别提前结束，录音尚未上传完整") }
        if isBackup { outcome = .failed }
        bothFailed = backup != nil && failed
        if error is SpeechReview { throw error }
        // 已断开的段不必等整次录音结束。保留已有的空终帧、静音和配置错误处理。
        if !isBackup && backup == nil && SpeechRecoveryPolicy.action(for: error) == .retryTransport {
          startBackup(reason: .disconnected)
        }
        if backup == nil || failed { throw error }
        failed = true
      }
    }
    throw CancellationError()
  }
}
