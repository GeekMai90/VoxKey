import Foundation
import OSLog
import VoxKeyKit

/// 只在本次听写内保留请求和任务，不落盘、不写原文。复用前按最终路由重新构造并核对输入。
struct DictationPolishRequest: Equatable, Sendable {
  let text: String
  let mode: DictationMode
  let prompt: PromptItem
  let service: TextModelService
  let context: PromptContextSnapshot
  let pid: pid_t

  func run() async throws -> String {
    try Task.checkCancellation()
    return try await VoiceAction.dictation.process(
      text, promptText: prompt.trimmedContent, service: service, promptItem: prompt,
      promptContext: context, protectedTerms: context.vocabulary,
      polishGuardEnabled: mode.polishGuardEnabled)
  }

  enum Match: String {
    case exact, formatting
  }

  enum Mismatch: String, Error {
    case target, mode, prompt, service, vocabulary, context, unsafe, length, content, routing, cancelled
  }

  // 仅忽略汉字之间单个半角空格和汉字后的一个末尾句号。保留换行、问号、
  // 句内断句、数字分隔、代码和 Unicode 原始表示，不对模型输入或历史原文做归一化。
  private static func comparisonBytes(_ text: String) -> [UInt8] {
    let scalars = Array(text.unicodeScalars)
    func han(_ c: Unicode.Scalar) -> Bool {
      (0x3400...0x4DBF).contains(c.value) || (0x4E00...0x9FFF).contains(c.value)
    }
    var result = String.UnicodeScalarView()
    for (i, c) in scalars.enumerated() {
      if i > 0, han(scalars[i - 1]) {
        if c == "。", i == scalars.count - 1 { continue }
        if c == " ", i + 1 < scalars.count, han(scalars[i + 1]),
          scalars[i - 1].properties.numericType == nil, scalars[i + 1].properties.numericType == nil {
          continue
        }
      }
      result.append(c)
    }
    return Array(String(result).utf8)
  }

  /// 只记录差异范围和类型，比较依据与复用判断一致。不输出文字、哈希或实际数字。
  struct Difference {
    let location: String
    let kind: String
    let prefix: Int
    let suffix: Int
    let removed: Int
    let added: Int
  }

  static func difference(_ early: String, _ final: String) -> Difference {
    func units(_ value: String) -> [Unicode.Scalar] {
      Array(String(decoding: comparisonBytes(value), as: UTF8.self).unicodeScalars)
    }
    let a = units(early), b = units(final)
    let prefix = zip(a, b).prefix { $0 == $1 }.count
    let suffix = zip(a.dropFirst(prefix).reversed(), b.dropFirst(prefix).reversed()).prefix { $0 == $1 }.count
    let old = a.dropFirst(prefix).dropLast(suffix)
    let new = b.dropFirst(prefix).dropLast(suffix)
    let location: String
    if old.isEmpty && new.isEmpty { location = "equivalent" }
    else if suffix == 0 { location = old.isEmpty ? "append" : new.isEmpty ? "truncate" : "tail" }
    else { location = prefix == 0 ? "head" : "middle" }
    let changed = old + new
    let kind: String
    // “最后一句”的“一”也有 Unicode 数值属性。混合文字只把十进制数字和百分号标为数字变化。
    if changed.isEmpty { kind = "equivalent" }
    else if changed.contains(where: { "不没未无禁勿别非否免莫".unicodeScalars.contains($0) }) { kind = "negation" }
    else if changed.contains(where: { $0.properties.numericType == .decimal || "%％".unicodeScalars.contains($0) })
      || changed.allSatisfy({ $0.properties.numericType != nil }) { kind = "number" }
    else if changed.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.punctuationCharacters.contains($0) }) { kind = "punctuation" }
    else { kind = "text" }
    return Difference(location: location, kind: kind, prefix: prefix, suffix: suffix, removed: old.count, added: new.count)
  }

  func match(_ final: Self) -> Result<Match, Mismatch> {
    guard pid == final.pid else { return .failure(.target) }
    guard mode == final.mode else { return .failure(.mode) }
    guard prompt == final.prompt, prompt.content.utf8.elementsEqual(final.prompt.content.utf8)
    else { return .failure(.prompt) }
    guard service == final.service else { return .failure(.service) }
    guard mode.polishGuardEnabled, mode.llmPolishEnabled, !prompt.transformsExternalText,
      !final.text.isEmpty else { return .failure(.unsafe) }
    // 非选区模式不会向模型发送选区。该值仅在最终识别后填入，不能据此误判请求变化。
    guard context.vocabulary == final.context.vocabulary else { return .failure(.vocabulary) }
    guard context.screenText.utf8.elementsEqual(final.context.screenText.utf8),
      context.clipboardText.utf8.elementsEqual(final.context.clipboardText.utf8)
    else { return .failure(.context) }
    if text.utf8.elementsEqual(final.text.utf8) { return .success(.exact) }
    let early = Self.comparisonBytes(text)
    let confirmed = Self.comparisonBytes(final.text)
    guard early.count == confirmed.count else { return .failure(.length) }
    guard early == confirmed else { return .failure(.content) }
    return .success(.formatting)
  }

  func matches(_ final: Self) -> Bool {
    if case .success = match(final) { return true }
    return false
  }
}

@MainActor final class DictationPolishOverlap {
  private static let log = Logger(subsystem: "com.geekmai.VoxKey", category: "voice-performance")
  typealias Prepare = @MainActor (String) -> DictationPolishRequest?
  typealias Run = @Sendable (DictationPolishRequest) async throws -> String
  private let run: Run
  private var prepare: Prepare?
  private var latest = SpeechPartialTranscript()
  private var drained = false
  private var closed = false
  private var recognized: String?
  private var request: DictationPolishRequest?
  private var pending: Task<String, Error>?
  private var started: ContinuousClock.Instant?
  private var ended: ContinuousClock.Instant?
  private var recognizedAt: ContinuousClock.Instant?
  private let trace = SpeechDiagnostics.current
  private var reported = false

  static func overlapMS(start: ContinuousClock.Instant, end: ContinuousClock.Instant,
                        recognitionEnd: ContinuousClock.Instant) -> Int {
    let elapsed = max(.zero, start.duration(to: min(end, recognitionEnd))).components
    return Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
  }

  private func report(discarded: Bool) {
    guard let started, !reported else { return }
    reported = true
    let ms = Self.overlapMS(start: started, end: ended ?? .now, recognitionEnd: recognizedAt ?? .now)
    trace?.polishFinished(overlapMS: ms, discarded: discarded)
    Self.log.notice("Polish overlap measured session=\(self.trace?.id ?? "-", privacy: .public) actualMs=\(ms) discarded=\(discarded)")
  }

  init(run: @escaping Run = { try await $0.run() }) { self.run = run }

  func configure(_ prepare: @escaping Prepare) {
    guard !closed else { return }
    self.prepare = prepare
    schedule()
  }

  func captureDrained() {
    drained = true
    schedule()
  }

  func observe(_ partial: SpeechPartialTranscript) {
    guard !closed, !latest.polishOnly, partial != latest else { return }
    latest = partial
    schedule()
  }

  // 只让已定稿句子或各段终帧触发一次请求。临时字幕不再通过计时器升级为候选。
  private func schedule() {
    guard !closed, drained, request == nil, latest.endsAtDefiniteBoundary,
      !latest.hasHardCut || latest.polishOnly else { return }
    let candidate = (latest.polishText ?? latest.fullText).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !candidate.isEmpty, !MoneyGuard.isBroken(candidate), let input = prepare?(candidate) else { return }
    request = input
    pending = Task { [run, weak self] in
      try Task.checkCancellation()
      self?.started = .now
      defer { self?.ended = .now }
      return try await PolishHTTPMetrics.$early.withValue(true) { try await run(input) }
    }
    let source = latest.polishOnly ? "finalSegments" : "confirmed"
    Self.log.notice("Polish overlap started session=\(self.trace?.id ?? "-", privacy: .public) source=\(source, privacy: .public)")
  }

  func finishRecognition(_ text: String) {
    closed = true
    prepare = nil
    recognizedAt = .now
    if request != nil { recognized = text }
  }

  func cancel() { discard(.cancelled) }

  private func discard(_ reason: DictationPolishRequest.Mismatch) {
    closed = true
    recognized = nil
    prepare = nil
    if pending != nil { Self.log.notice("Polish overlap discarded reason=\(reason.rawValue, privacy: .public)") }
    if pending != nil { report(discarded: true) }
    pending?.cancel()
    pending = nil
    request = nil
  }

  /// 将所有权交给原流程，继续沿用超时直出、取消和安全上屏。预请求失败只回退一次。
  func take(matching final: DictationPolishRequest) -> Task<String, Error>? {
    guard closed, let request, let task = pending, let recognized,
      recognized.utf8.elementsEqual(final.text.utf8) else {
      discard(.routing)
      return nil
    }
    let kind: DictationPolishRequest.Match
    switch request.match(final) {
    case .failure(let reason):
      if reason == .length || reason == .content {
        let diff = DictationPolishRequest.difference(request.text, final.text)
        Self.log.notice("Polish overlap diff session=\(self.trace?.id ?? "-", privacy: .public) region=\(diff.location, privacy: .public) kind=\(diff.kind, privacy: .public) prefix=\(diff.prefix) suffix=\(diff.suffix) removed=\(diff.removed) added=\(diff.added)")
      }
      discard(reason)
      return nil
    case .success(let match): kind = match
    }
    self.recognized = nil
    pending = nil
    self.request = nil
    let lead = started?.duration(to: .now) ?? .zero
    return Task { [self, run] in
      var reused = false
      defer { report(discarded: !reused) }
      return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        let value: String
        do {
          value = try await task.value
        } catch {
          try Task.checkCancellation()
          Self.log.notice("Polish overlap failed, processing final once")
          return try await run(final)
        }
        try Task.checkCancellation()
        var output = value
        if kind == .formatting {
          // 提前润色返回原文时，必须使用最终原文。其他输出再次对照终稿执行完整护栏。
          let onlyAddedPeriod = final.text.hasSuffix("。")
            && value.utf8.elementsEqual((request.text + "。").utf8)
          if value.utf8.elementsEqual(request.text.utf8) || onlyAddedPeriod {
            output = final.text
          } else {
            let check = DictationGuard.evaluate(
              polished: value, original: final.text, protectedTerms: final.context.vocabulary,
              enableIntegrityGuard: true)
            guard !check.didFallback, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
              Self.log.notice("Polish overlap discarded reason=guard")
              try Task.checkCancellation()
              return try await run(final)
            }
            output = check.text
          }
        }
        try Task.checkCancellation()
        reused = true
        Self.log.notice("Polish overlap reused kind=\(kind.rawValue, privacy: .public) lead=\(String(describing: lead), privacy: .public)")
        return output
      } onCancel: {
        task.cancel()
      }
    }
  }
}
