import Foundation
import Synchronization

extension VoxError {
  // 只匹配服务器返回空终帧且没有任何中间文字的情况，不把普通连接失败当成静音。
  static let emptyTranscript = VoxError("未检测到语音，请重试", retryable: false)
}

/// 分段任务全部结束后才交给上层恢复。只保存失败段的音频，不持有服务凭据。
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
  var quietTailCheck: QuietTailCheck = .none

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

  /// 串行补传，每段最多一次。任何一段失败都不能把不完整的结果交给上屏。
  public func recover(using recognize: @Sendable (Data) async throws -> String) async throws -> String {
    var completed = self
    for (index, part) in parts.enumerated() {
      try Task.checkCancellation()
      guard case .missing(let pcm) = part else { continue }
      do {
        let text = try await recognize(pcm).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VoxError("分段识别结果为空，请重试") }
        completed.parts[index] = .final(text)
      } catch let error as VoxError where error == .emptyTranscript {
        guard quietTailCheck != .none, index > 0, index == parts.count - 1,
          Self.hasOnlyBriefImpulses(pcm, maxBytes: quietTailCheck.maxBytes)
        else {
          throw VoxError("部分录音未能识别，请重试")
        }
        completed.parts[index] = .final("")
      }
    }
    try Task.checkCancellation()
    return try completed.merged()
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
  }
  private let state = Mutex(State())
  var timedOut: Bool { state.withLock { $0.expired } }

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

  func finish(bytes: Int) {
    state.withLock { state in
      guard !state.ended, state.budget == nil else { return }
      let budget = Budget(bytes: bytes, now: .now)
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
