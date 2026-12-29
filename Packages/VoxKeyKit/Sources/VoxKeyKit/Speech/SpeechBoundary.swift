import Foundation
import OSLog
import Synchronization

/// 一次听写的一个硬切点。只缓存同一窗口的复核原文，不缓存通过判定或拼接结果。
final class BoundaryReview: Sendable {
  private static let log = Logger(subsystem: "com.geekmai.VoxKey", category: "voice-performance")
  private struct State: Sendable {
    var requests = [Data: Task<String, Error>]()
    var stopped = false
  }
  private let state = Mutex(State())
  private let index: Int
  init(index: Int) { self.index = index }

  func fetch(_ pcm: Data, early: Bool,
             verify: @escaping @Sendable (Data) async throws -> String) async throws -> String {
    try Task.checkCancellation()
    let session = SpeechDiagnostics.current?.id ?? "-"
    let (task, shared) = try state.withLock { s -> (Task<String, Error>, Bool) in
      guard !s.stopped else { throw CancellationError() }
      if let existing = s.requests[pcm] { return (existing, true) }
      let task = Task {
        try Task.checkCancellation()
        return try await verify(pcm)
      }
      s.requests[pcm] = task
      return (task, false)
    }
    Self.log.notice("ASR boundary ahead session=\(session, privacy: .public) segment=\(self.index) bytes=\(pcm.count) early=\(early) shared=\(shared)")
    let start = ContinuousClock.now
    do {
      let value = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: { task.cancel() }
      try Task.checkCancellation()
      if !early && shared {
        let wait = String(describing: start.duration(to: .now))
        Self.log.notice("ASR boundary reused session=\(session, privacy: .public) segment=\(self.index) wait=\(wait, privacy: .public)")
      }
      return value
    } catch {
      try Task.checkCancellation()
      // 后台连接失败时只允许正式路径补一次。内容冲突、金额异常及取消绝不靠重发消除。
      guard !early, shared, SpeechRecoveryPolicy.action(for: error) == .retryTransport else { throw error }
      Self.log.notice("ASR boundary retry session=\(session, privacy: .public) segment=\(self.index)")
      return try await verify(pcm)
    }
  }

  func cancel() {
    let requests = state.withLock { s in
      s.stopped = true
      return Array(s.requests.values)
    }
    for task in requests { task.cancel() }
  }
}


/// 硬切之后，下一条连接会重放两秒。时间戳均相对各自的连接，复核 PCM 只含一次原始音频。
struct SpeechBoundary: Sendable {
  static let overlap = 2 * 32_000
  static let flank = 5 * 32_000
  static let extendedFlank = 8 * 32_000
  private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "voice-performance")
  let before: Data
  let after: Data
  let leftMS: Int
  let left: [SpeechPhrase]
  var right: [SpeechPhrase]

  // 仅忽略中文断句和空白。保留单位、符号、小数点及大小写，不能把 1.2、12 或 12% 当作相同文本。
  private static func separator(_ c: Character) -> Bool {
    c.isWhitespace || "，。！？、；".contains(c)
  }
  private static func key(_ value: String) -> String {
    String(value.filter { !separator($0) })
  }

  private static func overlaps(_ a: String, _ b: String) -> [Int] {
    let limit = min(32, a.count, b.count)
    return (0...limit).filter { a.suffix($0) == b.prefix($0) }
  }

  // 重放开头可能从一个音节中间开始。只有首字读音相同、其余至少六字相同、
  // 且整段原话被独立复核支持时，才沿用左段首字。数字和否定词不参与容错。
  private static func initialVariants(_ a: String, _ b: String) -> [Int] {
    let limit = min(32, a.count, b.count)
    guard limit >= 7, let first = b.first else { return [] }
    func sound(_ c: Character) -> String? {
      guard let scalar = c.unicodeScalars.first, (0x4E00...0x9FFF).contains(scalar.value), !c.isNumber, !"不没未无禁止勿别非否免莫".contains(c)
      else { return nil }
      return String(c).applyingTransform(.toLatin, reverse: false)?
        .folding(options: .diacriticInsensitive, locale: Locale(identifier: "zh_CN"))
    }
    return (7...limit).filter { n in
      let suffix = a.suffix(n)
      guard let original = suffix.first, original != first,
        suffix.dropFirst() == b.prefix(n).dropFirst(), let lhs = sound(original)
      else { return false }
      return lhs == sound(first)
    }
  }

  private static func unique(_ needle: String, in value: String) -> Bool {
    guard let first = value.range(of: needle) else { return false }
    return first == value.range(of: needle, options: .backwards)
  }

  // 用右段的连续语音决定接缝处的标点，避免把“完整的。初步方案”留给润色修补。
  private static func joined(_ previous: String, _ next: String, dropping count: Int) -> String {
    guard count > 0 else { return SpeechSegmentRecovery.joinSegments([previous, next]) }
    var tail = next[...]
    for _ in 0..<count {
      tail = tail.drop(while: separator).dropFirst()
    }
    var head = previous[...]
    while let c = head.last, separator(c) { head = head.dropLast() }
    return String(head) + tail
  }

  /// 预览仅用于显示和提前准备。真正上屏还需要终帧时间证据或独立音频复核。
  static func preview(_ previous: String, _ next: String) -> String? {
    let a = key(String(previous.suffix(100))), b = key(String(next.prefix(100)))
    let matches = overlaps(a, b).filter { $0 >= 4 }
    guard matches.count == 1, let n = matches.first, n < b.count else { return nil }
    return joined(previous, next, dropping: n)
  }

  // 左侧终帧不满足直接对齐的必要条件时，不必等待右侧终帧才能确定需要复核。
  static func needsReview(left: [SpeechPhrase], leftMS: Int) -> Bool {
    guard let last = left.last, last.start >= 0, last.end > last.start,
      (0...950).contains(leftMS - last.end) else { return true }
    return false
  }

  /// 同时验证两个连接上的结束时刻。句子跨切点时必须有逐词文本，不能按字数线性估算。
  private func aligned(_ anchor: String) -> Bool {
    guard !Self.needsReview(left: left, leftMS: leftMS), let last = left.last,
      Self.key(left.suffix(3).map(\.text).joined()).hasSuffix(anchor) else { return false }
    let expected = 2000 - (leftMS - last.end)
    var prefix = ""
    for phrase in right {
      guard phrase.start >= 0, phrase.end > phrase.start, phrase.start < 2000 else { return false }
      let sentence = Self.key(phrase.text)
      if prefix + sentence == anchor {
        return phrase.end <= 2050 && abs(phrase.end - expected) <= 240
      }
      if anchor.hasPrefix(prefix + sentence) {
        prefix += sentence
        continue
      }
      guard (prefix + sentence).hasPrefix(anchor) else { return false }
      var end = phrase.start
      for word in phrase.words {
        guard !word.text.isEmpty, word.start >= end, word.end > word.start, word.end <= phrase.end else { return false }
        prefix += Self.key(word.text)
        end = word.end
        if prefix == anchor { return end <= 2050 && abs(end - expected) <= 240 }
        if !anchor.hasPrefix(prefix) { return false }
      }
      return false
    }
    return false
  }

  // 仅供比对。终稿始终来自原连接，不把复核中的代词、字母或语气词写回。
  // 一个窗口只容许一处差异，不能用拼音近似匹配整句（如“不/部”）。
  private static func variants(_ span: String) -> Set<String> {
    var result = Set<String>()
    for i in span.indices {
      let c = span[i], head = String(span[..<i]), tail = String(span[span.index(after: i)...])
      if "他她它".contains(c) {
        for other in "他她它" where other != c { result.insert(head + String(other) + tail) }
      }
      // 避免把有独立含义的“嗯”、成串的语气词或数字之间的停顿当成噪声。
      guard let previous = head.last, !previous.isNumber, !previous.isASCII, previous != "呃" else { continue }
      if c == "呃" {
        if let next = tail.first, !next.isNumber, !next.isASCII, next != "呃" {
          result.insert(String(head + tail))
        }
      } else if !c.isNumber && !c.isASCII {
        result.insert(head + "呃" + String(span[i...]))
      }
    }
    return result
  }

  private struct Match {
    let drop: Int
    let span: String
    let relaxed: Bool

    // 短窗口最多缺两侧各三个字，只允许截在音频边缘。窗口内少一个“不”也不能直接放行。
    func consistent(with first: String) -> Bool {
      guard !first.isEmpty else { return true }
      let core = String(span.dropFirst(3).dropLast(3))
      guard SpeechBoundary.unique(core, in: first), let range = first.range(of: core) else { return false }
      let leading = first[..<range.lowerBound].suffix(3)
      let trailing = first[range.upperBound...].prefix(3)
      return span.prefix(3).hasSuffix(leading) && span.suffix(3).hasPrefix(trailing)
    }
  }

  private func match(_ a: String, _ b: String, candidates: [Int], bridge: String) -> [Match] {
    var valid = [Match]()
    func check(_ n: Int, overlap: Int, allowVariant: Bool) {
      let suffix = b.dropFirst(n)
      guard a.count >= overlap + 6, suffix.count >= 6 || after.count < 2 * 32_000 else { return }
      if suffix.isEmpty && SpeechAudio.hasAudibleAudio(after) { return }
      if a.last?.isNumber == true && suffix.first?.isNumber == true { return }
      let span = String(a.suffix(overlap + 6)) + suffix.prefix(8)
      if Self.unique(span, in: bridge), suffix.count >= 8 || bridge.hasSuffix(span) {
        valid.append(Match(drop: n, span: span, relaxed: !candidates.contains(n) || overlap != n))
        return
      }
      // 两段原文必须有唯一、足够长的相同重叠区。复核允许一处口语差异，短尾仍要求逐字一致。
      guard allowVariant, suffix.count >= 9, !bridge.contains(span),
        Self.unique(String(b.prefix(n)), in: a), Self.unique(String(b.prefix(n)), in: b) else { return }
      let alternatives = Self.variants(span).filter { bridge.contains($0) }
      if alternatives.count == 1, let only = alternatives.first, Self.unique(only, in: bridge) {
        valid.append(Match(drop: n, span: span, relaxed: true))
      }
    }

    // 包括“不删字”，避免仅凭最长前后缀误删刻意重复的词句。
    let long = candidates.filter { $0 >= 4 }
    for n in candidates { check(n, overlap: n, allowVariant: n >= 6 && long.count == 1) }
    for n in Self.initialVariants(a, b) { check(n, overlap: n, allowVariant: false) }
    // 重放区内部出现差异时，复核必须逐字支持左段和右段的新内容。
    if long.isEmpty && valid.isEmpty {
      let limit = min(32, a.count - 6, b.count - 7)
      guard limit >= 7 else { return valid }
      for length in 7...limit {
        let anchor = String(a.suffix(length))
        guard Self.unique(anchor, in: a) else { continue }
        for variant in Self.variants(anchor) where b.hasPrefix(variant) {
          guard Self.unique(variant, in: b) else { continue }
          check(variant.count, overlap: length, allowVariant: false)
        }
      }
    }
    return valid
  }

  func merge(_ previous: String, _ next: String,
             verify: @Sendable (Data) async throws -> String) async throws -> String {
    try Task.checkCancellation()
    let a = Self.key(String(previous.suffix(100))), b = Self.key(String(next.prefix(100)))
    let candidates = Self.overlaps(a, b)
    let matches = candidates.filter { $0 >= 4 }
    let session = SpeechDiagnostics.current?.id ?? "-"
    if matches.count == 1, let n = matches.first, n < b.count {
      let anchor = String(b.prefix(n))
      if anchor.allSatisfy({ $0.isLetter && !$0.isNumber && !$0.isASCII }),
        Self.unique(anchor, in: a), Self.unique(anchor, in: b), aligned(anchor) {
        Self.logger.notice("ASR boundary aligned chars=\(n) session=\(session, privacy: .public)")
        return Self.joined(previous, next, dropping: n)
      }
    }
    let reason: String
    if matches.isEmpty { reason = "noOverlap" }
    else if matches.count > 1 { reason = "ambiguousOverlap" }
    else if left.isEmpty || right.isEmpty { reason = "missingTiming" }
    else if let n = matches.first, !aligned(String(b.prefix(n))) { reason = "timingMismatch" }
    else { reason = "content" }
    var first = ""
    for flank in [Self.flank, Self.extendedFlank] {
      let expanded = flank > Self.flank
      if expanded && max(before.count, after.count) <= Self.flank { break }
      try Task.checkCancellation()
      let pcm = Data(before.suffix(flank)) + after.prefix(flank)
      Self.logger.notice("ASR boundary review bytes=\(pcm.count) session=\(session, privacy: .public) expanded=\(expanded) reason=\(reason, privacy: .public)")
      let bridge: String
      do {
        bridge = Self.key(try await verify(pcm))
      } catch {
        try Task.checkCancellation()
        if error is CancellationError { throw CancellationError() }
        let issue = error as? SpeechReview
        let cause = issue == .amount ? "amount" : issue == nil ? "request" : "integrity"
        Self.logger.notice("ASR boundary reviewFailed session=\(session, privacy: .public) reason=\(cause, privacy: .public)")
        if issue == .amount { throw SpeechReview.amount }
        // 请求本身超时或被拒绝时，避免把同一次网络故障的等待再叠加一遍。
        guard issue == .incomplete else { break }
        continue
      }
      try Task.checkCancellation()
      let valid = match(a, b, candidates: candidates, bridge: bridge)
      if valid.count == 1, let hit = valid.first {
        // 扩窗可以弥补短窗口缺少上下文，但不能覆盖已有的相反证据。
        if !hit.consistent(with: first) {
          Self.logger.notice("ASR boundary conflict session=\(session, privacy: .public)")
          break
        }
        Self.logger.notice("ASR boundary verified chars=\(hit.drop) session=\(session, privacy: .public) expanded=\(expanded) relaxed=\(hit.relaxed)")
        return Self.joined(previous, next, dropping: hit.drop)
      }
      Self.logger.notice("ASR boundary mismatch session=\(session, privacy: .public) candidates=\(valid.count) reviewChars=\(bridge.count)")
      first = bridge
    }
    Self.logger.notice("ASR boundary unresolved session=\(session, privacy: .public)")
    throw SpeechReview.incomplete
  }
}


/// 只在接近硬切时找持续平稳的低能量底噪。音量阈值不用于丢弃任何音频。
struct SpeechBreathDetector {
  private var recent: [Double] = []
  private var silence = 0
  private var squareSum = 0.0
  private(set) var remaining = 640

  mutating func observe(rms: Double, bytes: Int) -> Bool {
    // 跨采集包累计能量，不能把 128 ms 一包最后剩下的 8 ms 当成新窗口。
    squareSum += rms * rms * Double(bytes)
    remaining -= bytes
    guard remaining == 0 else { return false }
    let level = sqrt(squareSum / 640)
    squareSum = 0
    remaining = 640
    silence = level < 0.0015 ? silence + 640 : 0
    if silence >= 6400 { return true }
    recent.append(level)
    if recent.count > 75 { recent.removeFirst() }
    guard recent.count >= 20 else { return false }
    let quiet = recent.suffix(15)
    guard let high = quiet.max(), let low = quiet.min(),
      high < 0.005, low >= 0.001, high <= low * 1.5 else { return false }
    return recent.dropLast(15).filter { $0 >= high * 4 }.count >= 3
  }
}
