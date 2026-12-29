import Foundation
import OSLog
import Synchronization
import zlib

public final class DoubaoPreconnectedSession: SpeechWarmupHandle, @unchecked Sendable {
  let socket: URLSessionWebSocketTask
  let endpoint: String
  private let consumed = Atomic(false)

  init(socket: URLSessionWebSocketTask, endpoint: String) {
    self.socket = socket
    self.endpoint = endpoint
  }

  func take(matchingEndpoint expectedEndpoint: String) -> URLSessionWebSocketTask? {
    guard !consumed.exchange(true, ordering: .relaxed) else { return nil }
    guard endpoint == expectedEndpoint else {
      socket.cancel(with: .normalClosure, reason: nil)
      return nil
    }
    return socket
  }

  public func cancelIfUnused() {
    guard !consumed.exchange(true, ordering: .relaxed) else { return }
    socket.cancel(with: .normalClosure, reason: nil)
  }
}

public struct DoubaoParsedFrame: Sendable, Equatable {
  public let isLast: Bool
  public let text: String
  public let partial: SpeechPartialTranscript
  public let hasDefiniteBoundary: Bool
  var phrases: [SpeechPhrase] = []

  public init(
    isLast: Bool,
    text: String,
    partial: SpeechPartialTranscript,
    hasDefiniteBoundary: Bool
  ) {
    self.isLast = isLast
    self.text = text
    self.partial = partial
    self.hasDefiniteBoundary = hasDefiniteBoundary
  }
}

// 只有切点复核是整窗一次传入，末包为空时无需再等一个间隔。其它复核保留原发送节奏。
enum SpeechVerification {
  case none, integrity, boundary

  func packetDelay(remainingBytes: Int, elapsed: Duration) -> Duration {
    switch self {
    case .none: return .milliseconds(12)
    case .integrity: return .milliseconds(24)
    case .boundary:
      guard remainingBytes > 0 else { return .zero }
      // 每包独立计时，慢发送只抵扣本包等待，不攒额度突发补发。
      return max(.zero, .milliseconds(12) - elapsed)
    }
  }
}

public struct DoubaoSpeechProviderAdapter: SpeechRecognitionProviderAdapter {
  public static let accuracyKey = "doubao.accuracyFirst"
  /// 豆包流式 VAD 静音判停窗口（毫秒）：自然停顿满 800ms 触发二遍精修定稿。
  public static let defaultEndWindowSizeMS = 800
  /// 豆包流式强制起音保护时间（毫秒）：说话满 1000ms 后才允许按静音窗口定稿，避免刚开口误切。
  public static let defaultForceToSpeechTimeMS = 1_000
  private static let sampleRate: Double = 16_000
  private static let bytesPerSecond = 32_000
  /// 批量重试/重转每段上限 20 秒，超长音频按静音点切分后并发识别，避免单连接长时间等待或触发 15s 超时。
  private static let maxBatchSegmentBytes = 20 * bytesPerSecond
  /// 实时流式滚动切段：超过 35 秒且检测到 0.5 秒自然换气静音即静默切段，最迟 52 秒硬切，避免触碰单会话时长上限。
  private static let softRollBytes = 35 * bytesPerSecond
  private static let hardRollBytes = 52 * bytesPerSecond
  private static let rollSilenceBytes = bytesPerSecond / 2

  private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "voice-performance")

  private static let sharedSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.waitsForConnectivity = false
    // 豆包语音节点（openspeech.bytedance.com）为国内直连服务；显式绕过系统 HTTP 代理，
    // 避免 macOS URLSessionWebSocketTask 经本地代理 HTTP CONNECT 隧道传输长连接二进制音频时偶发建连慢或 45000081 断流。
    config.connectionProxyDictionary = [:]
    return URLSession(configuration: config)
  }()

  public init() {}

  public func capabilities(for config: SpeechServiceConfig) -> SpeechProviderCapabilities {
    SpeechProviderCapabilities(
      sampleRate: Self.sampleRate,
      supportsStreamingPreview: !config.accuracyFirst,
      supportsWindowContext: true,
      supportsHotwords: true,
      hotwordTokenBudget: TokenEstimate.hotwordBudget,
      keepAliveInterval: .milliseconds(3500),
      requiresAPIKey: true
    )
  }

  public func historyDisplayName(for config: SpeechServiceConfig) -> String {
    let mode = config.accuracyFirst ? "准确率优先" : "速度优先"
    let resourceLabel =
      config.resourceID == config.defaultResourceID ? "Seed ASR 2.0" : config.resourceID
    return "\(config.name) · \(resourceLabel) · \(mode)"
  }

  public func warmUp(config: SpeechServiceConfig, context: SpeechContext)
    -> (any SpeechWarmupHandle)?
  {
    let trimmedKey = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedResource = config.resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty, !trimmedResource.isEmpty else { return nil }
    let isAgentPlan = trimmedKey.lowercased().hasPrefix("ark-")
    let accuracyFirst = context.accuracyFirstOverride ?? config.accuracyFirst
    let endpoint = accuracyFirst ? "bigmodel_nostream" : "bigmodel_async"
    let pathPrefix = isAgentPlan ? "plan/sauc" : "sauc"
    let request = Self.makeWebSocketRequest(
      key: trimmedKey, resource: trimmedResource, pathPrefix: pathPrefix, endpoint: endpoint)
    let socket = Self.sharedSession.webSocketTask(with: request)
    _ = SpeechDiagnostics.observe(socket)
    socket.resume()
    return DoubaoPreconnectedSession(socket: socket, endpoint: endpoint)
  }

  public func validate(config: SpeechServiceConfig, probeAudio: Data) async throws -> String {
    guard !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw VoxError("请填写豆包 API Key")
    }
    guard !config.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw VoxError("请填写豆包资源 ID")
    }
    return try await recognize(
      config: config, words: [],
      audio: AsyncStream {
        $0.yield(probeAudio)
        $0.finish()
      })
  }

  public func recognize(
    config: SpeechServiceConfig,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    warmup: (any SpeechWarmupHandle)? = nil,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> String {
    var effectiveContext = context
    if effectiveContext.hotwords.isEmpty { effectiveContext.hotwords = words }
    return try await Self.recognize(
      config.apiKey, config.resourceID,
      boostingTableID: config.boostingTableID,
      correctTableID: config.correctTableID,
      defaultAccuracyFirst: config.accuracyFirst,
      effectiveContext, audio,
      preconnected: warmup as? DoubaoPreconnectedSession,
      onPartial: onPartial)
  }

  private static func makeWebSocketRequest(
    key: String, resource: String, pathPrefix: String, endpoint: String
  ) -> URLRequest {
    var request = URLRequest(
      url: URL(string: "wss://openspeech.bytedance.com/api/v3/\(pathPrefix)/\(endpoint)")!,
      timeoutInterval: 15)
    request.setValue(key, forHTTPHeaderField: "X-Api-Key")
    request.setValue(resource, forHTTPHeaderField: "X-Api-Resource-Id")
    for name in ["X-Api-Request-Id", "X-Api-Connect-Id"] {
      request.setValue(UUID().uuidString, forHTTPHeaderField: name)
    }
    request.setValue("-1", forHTTPHeaderField: "X-Api-Sequence")
    return request
  }

  private struct BatchReview: Error {
    let original: TranscriptIntegrity
  }

  private static func recognize(
    _ key: String, _ resource: String,
    boostingTableID: String = "",
    correctTableID: String = "",
    defaultAccuracyFirst: Bool,
    _ context: SpeechContext, _ audio: AsyncStream<Data>,
    preconnected: DoubaoPreconnectedSession? = nil,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> String {
    defer { preconnected?.cancelIfUnused() }
    var iterator = audio.makeAsyncIterator()
    guard let firstChunk = await iterator.next() else {
      throw VoxError("未检测到语音", retryable: false)
    }

    // 1. 批量模式（重试 / 历史重新转写）：首包即超过 1 秒音频
    if firstChunk.count > bytesPerSecond {
      var fullAudio = firstChunk
      while let more = await iterator.next() {
        fullAudio.append(more)
      }
      if fullAudio.count <= maxBatchSegmentBytes {
        var emptyIt = AsyncStream<Data> { $0.finish() }.makeAsyncIterator()
        return try await recognizeSingleSession(
          key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
          defaultAccuracyFirst: defaultAccuracyFirst,
          context, firstChunk: fullAudio, iterator: &emptyIt, pacedBatch: true,
          preconnected: preconnected,
          onPartial: onPartial)
      }
      let segments = SpeechAudio.splitAtSilence(
        fullAudio, sampleRate: sampleRate, maxSegmentBytes: maxBatchSegmentBytes)
      let maxConcurrentSegments = 3
      logger.info(
        "Batch ASR splitting \(fullAudio.count) bytes into \(segments.count) segments (max concurrency \(maxConcurrentSegments))"
      )
      // 初识别和复核共用三条并发通道。先给所有原始分片排队，单片的复核不能堵住最后一片。
      struct Job: Sendable {
        let index: Int
        let pcm: Data
        var piece: Int? = nil
      }
      enum Outcome: Sendable {
        case text(String)
        case review(TranscriptIntegrity)
      }
      let merged = try await withThrowingTaskGroup(of: (Job, Outcome).self) { group in
        var jobs = segments.enumerated().map { Job(index: $0.offset, pcm: $0.element) }
        var nextIndex = 0, active = 0
        var texts = [String](repeating: "", count: segments.count)
        var originals: [Int: TranscriptIntegrity] = [:]
        var checks: [Int: [String]] = [:]
        func enqueueNext() {
          guard nextIndex < jobs.count else { return }
          let job = jobs[nextIndex]
          nextIndex += 1
          active += 1
          group.addTask {
            try Task.checkCancellation()
            let verifying = job.piece != nil
            var scope = context
            if verifying { scope.accuracyFirstOverride = true }
            do {
              var emptyIt = AsyncStream<Data> { $0.finish() }.makeAsyncIterator()
              let text = try await recognizeSingleSession(
                key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
                defaultAccuracyFirst: defaultAccuracyFirst,
                scope, firstChunk: job.pcm, iterator: &emptyIt, pacedBatch: true,
                requireTiming: !verifying, verification: verifying ? .integrity : .none, onPartial: nil)
              return (job, .text(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            } catch let review as BatchReview {
              return (job, .review(review.original))
            } catch {
              try Task.checkCancellation()
              if verifying { throw (error as? SpeechReview) ?? SpeechReview.incomplete }
              if let error = error as? VoxError, !error.retryable, !SpeechAudio.hasAudibleAudio(job.pcm) {
                return (job, .text(""))
              }
              throw error
            }
          }
        }
        for _ in 0..<min(maxConcurrentSegments, segments.count) { enqueueNext() }
        for try await (job, outcome) in group {
          active -= 1
          let i = job.index
          switch outcome {
          case .text(let text):
            if let piece = job.piece { checks[i]?[piece] = text }
            else { texts[i] = text }
          case .review(let original):
            let pieces = SpeechAudio.splitAtSilence(job.pcm, sampleRate: sampleRate,
                                                    maxSegmentBytes: 12 * bytesPerSecond)
            originals[i] = original
            checks[i] = Array(repeating: "", count: pieces.count)
            for (piece, pcm) in pieces.enumerated() {
              jobs.append(Job(index: i, pcm: pcm, piece: piece))
            }
          }
          while nextIndex < jobs.count && active < maxConcurrentSegments { enqueueNext() }
        }
        try Task.checkCancellation()
        for (index, original) in originals {
          guard let parts = checks[index], !parts.contains("") else { throw SpeechReview.incomplete }
          let verified = SpeechSegmentRecovery.joinSegments(parts)
          texts[index] = try original.verified(verified, pcm: segments[index])
        }
        logger.notice("ASR batch complete primary=\(segments.count) reviews=\(originals.count) jobs=\(jobs.count)")
        return SpeechSegmentRecovery.joinSegments(texts)
      }
      guard !merged.isEmpty else {
        throw VoxError("未检测到语音，请重试", retryable: false)
      }
      return merged
    }

    let adaptive = !(context.accuracyFirstOverride ?? defaultAccuracyFirst) && onPartial != nil
    let slot = SpeechBackupSlot()
    return try await recognizeStream(
      firstChunk: firstChunk, iterator: &iterator, adaptive: adaptive,
      keepShortTail: context.protectLiveDictation,
      verifyBoundary: { pcm in
        var checkContext = context
        checkContext.accuracyFirstOverride = true
        var empty = AsyncStream<Data> { $0.finish() }.makeAsyncIterator()
        return try await recognizeSingleSession(
          key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
          defaultAccuracyFirst: true, checkContext, firstChunk: pcm, iterator: &empty,
          pacedBatch: true, verification: .boundary, onPartial: nil)
      }, onPartial: onPartial
    ) { index, stream, watch, segmentCallback in
      let protected = adaptive && context.protectLiveDictation
      let relay = SpeechPreviewRelay()
      defer { relay.close() }
      let session: SpeechStreamRace.Run = { input, monitor, backup in
        var segIt = input.makeAsyncIterator()
        guard let first = await segIt.next() else {
          throw VoxError("未检测到语音", retryable: false)
        }
        return try await recognizeSingleSession(
          key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
          defaultAccuracyFirst: defaultAccuracyFirst,
          context, firstChunk: first, iterator: &segIt, pacedBatch: false,
          preconnected: index == 0 && !backup ? preconnected : nil,
          watch: adaptive ? monitor : nil, evidence: monitor, replayBytes: watch.prefixBytes,
          onPartial: { partial in
            relay.deliver(partial, backup: backup, to: segmentCallback)
          })
      }
      guard protected else { return try await session(stream, watch, false) }
      return try await SpeechStreamRace.recognize(stream, primary: watch, slot: slot, index: index, run: session)
    }
  }

  static func recognizeStream(
    firstChunk: Data, iterator: inout AsyncStream<Data>.AsyncIterator, adaptive: Bool,
    keepShortTail: Bool = false,
    verifyBoundary: (@Sendable (Data) async throws -> String)? = nil,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?,
    run: @escaping @Sendable (
      Int, AsyncStream<Data>, SpeechFinishWatch, @escaping @Sendable (SpeechPartialTranscript) -> Void
    ) async throws -> String
  ) async throws -> String {
    // 2. 实时云端流式模式：优先在豆包 definite 句尾边界滚动切段，兜底按本地静音切段
    final class SegmentPrefixBox: @unchecked Sendable {
      private let lock = NSLock()
      private var segments: [Int: SpeechPartialTranscript] = [:]
      private var definiteBoundaryBySegment: [Int: Bool] = [:]
      private var polishFinals: [Int: String] = [:]
      private var overlaps = Set<Int>()
      private var prepared: (index: Int, text: String)?

      func rememberPrefix(index: Int, text: String) {
        lock.withLock { prepared = (index, text) }
      }

      private func compose(base: (index: Int, text: String)?, finals: [Int: String], cuts: Set<Int>,
                           last: Int, current: String?) -> String? {
        guard last > (base?.index ?? -1) else { return nil }
        var prefix = base?.text ?? ""
        for i in ((base?.index ?? -1) + 1)...last {
          guard let text = i == last ? current : finals[i], !text.isEmpty else { return nil }
          if cuts.contains(i) {
            guard let value = SpeechBoundary.preview(prefix, text) else { return nil }
            prefix = value
          } else {
            prefix = SpeechSegmentRecovery.joinSegments([prefix, text])
          }
        }
        return prefix
      }

      // 末段已定稿、仍在等切点复核时，可用完整候选准备润色，但绝不直接交付。
      func finalCandidate(last: Int) -> SpeechPartialTranscript? {
        let (base, finals, cuts) = lock.withLock { (prepared, polishFinals, overlaps) }
        guard cuts.contains(where: { $0 > (base?.index ?? -1) }),
          let prefix = compose(base: base, finals: finals, cuts: cuts, last: last, current: finals[last])
        else { return nil }
        var candidate = SpeechPartialTranscript(confirmed: prefix)
        candidate.hasHardCut = true
        candidate.polishText = prefix
        candidate.polishOnly = true
        return candidate
      }

      func markOverlap(_ index: Int) { lock.withLock { _ = overlaps.insert(index) } }

      func rememberForPolish(index: Int, text: String) {
        lock.withLock { polishFinals[index] = text.trimmingCharacters(in: .whitespacesAndNewlines) }
      }

      func update(index: Int, partial: SpeechPartialTranscript, atDefiniteBoundary: Bool)
        -> SpeechPartialTranscript
      {
        lock.lock()
        segments[index] = partial
        definiteBoundaryBySegment[index] = atDefiniteBoundary
        let sortedKeys = segments.keys.sorted()
        let lastKey = sortedKeys.last
        var confirmedParts: [String] = []
        var interimText = ""
        for key in sortedKeys {
          guard let item = segments[key] else { continue }
          if key == lastKey {
            if !item.confirmed.isEmpty { confirmedParts.append(item.confirmed) }
            interimText = item.interim
          } else {
            let full = item.fullText
            if !full.isEmpty { confirmedParts.append(full) }
          }
        }
        let finals = polishFinals
        let cuts = overlaps
        let current = lastKey.flatMap { segments[$0] }
        lock.unlock()
        var snapshot = SpeechPartialTranscript(
          confirmed: SpeechSegmentRecovery.joinSegments(confirmedParts),
          interim: interimText
        )
        if !cuts.isEmpty, let lastKey, let current {
          // 润色可用经核对的前文，实时字幕仍严格沿用原来的预览规则。
          snapshot.hasHardCut = true
          let preview = compose(base: nil, finals: finals, cuts: cuts, last: lastKey, current: current.fullText)
          // 硬切时只在全部终帧到齐后拼一次润色候选，预览仍按原规则显示。
          snapshot.polishText = ""
          guard let prefix = preview else { return snapshot }
          if prefix.hasSuffix(current.interim) {
            snapshot.confirmed = String(prefix.dropLast(current.interim.count))
            snapshot.interim = current.interim
          } else {
            snapshot.confirmed = ""
            snapshot.interim = prefix
          }
        } else if let lastKey, lastKey > 0, let current {
          snapshot.polishText = ""
          let prefix = (0..<lastKey).compactMap { finals[$0] }
          if prefix.count == lastKey {
            snapshot.polishText = SpeechSegmentRecovery.joinSegments(prefix + [current.fullText])
          }
        }
        return snapshot
      }

      func isAtDefiniteBoundary(index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return definiteBoundaryBySegment[index] == true
      }
    }

    let prefixBox = SegmentPrefixBox()
    let protectBoundary = keepShortTail && verifyBoundary != nil

    func launchSegmentStream(index: Int, prefixBytes: Int = 0) -> (
      continuation: AsyncStream<Data>.Continuation, task: Task<String, Error>, watch: SpeechFinishWatch
    ) {
      let pipe = AsyncStream<Data>.makeStream()
      let segmentCallback: @Sendable (SpeechPartialTranscript) -> Void = { partial in
        let combined = prefixBox.update(
          index: index,
          partial: partial,
          atDefiniteBoundary: partial.endsAtDefiniteBoundary
        )
        if !combined.isEmpty {
          onPartial?(combined)
        }
      }
      let watch = SpeechFinishWatch(prefixBytes: prefixBytes)
      let task = Task<String, Error> {
        defer { watch.stop() }
        let text = try await run(index, pipe.stream, watch, segmentCallback)
        if adaptive && keepShortTail && onPartial != nil {
          prefixBox.rememberForPolish(index: index, text: text)
        }
        return text
      }
      return (pipe.continuation, task, watch)
    }

    var segmentIndex = 0
    var lastCutAtSilence = false
    // 保活帧只在上传流里存在，不能用网络字节偏移切本地 WAV。
    var segments: [(task: Task<String, Error>, watch: SpeechFinishWatch, pcm: Data)] = []
    var current = launchSegmentStream(index: segmentIndex)
    var pcm = Data()
    // 只在录音中的硬切点预取。任务链逐段产生可供润色准备的前文，采集循环从不等待网络。
    var reviews = [Int: BoundaryReview]()
    var starters = [Task<Void, Never>]()
    var prefixes = [Task<String?, Never>]()
    func prepareRollingPrefix() {
      guard adaptive, keepShortTail, let verifyBoundary, onPartial != nil else { return }
      let index = segmentIndex
      let prior = prefixes.last
      let task = current.task, rightWatch = current.watch
      let review = reviews[index]
      let leftWatch = segments.last?.watch
      let leftMS = ((segments.last?.pcm.count ?? 0) + (leftWatch?.prefixBytes ?? 0)) / 32
      let before = review == nil ? Data() : Data(segments[index - 1].pcm.suffix(SpeechBoundary.extendedFlank))
      let after = review == nil ? Data() : Data(pcm.prefix(SpeechBoundary.extendedFlank))
      prefixes.append(Task {
        do {
          let text = try await task.value.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty, !Task.isCancelled else { return nil }
          guard let prior else { return text }
          guard let prefix = await prior.value, !Task.isCancelled else { return nil }
          let joined: String
          if let review, let leftWatch {
            let boundary = SpeechBoundary(before: before, after: after, leftMS: leftMS,
                                          left: leftWatch.phrases, right: rightWatch.phrases)
            joined = try await boundary.merge(prefix, text) { window in
              try await review.fetch(window, early: true, verify: verifyBoundary)
            }
          } else {
            guard rightWatch.prefixBytes == 0 else { return nil }
            joined = SpeechSegmentRecovery.joinSegments([prefix, text])
          }
          if !Task.isCancelled { prefixBox.rememberPrefix(index: index, text: joined) }
          return joined
        } catch {
          // 后台失败不改变分段成功状态，最终路径仍需逐段验证。
          return nil
        }
      })
    }
    func sealSegment(rolling: Bool) {
      // 接口要求至少 100 ms。硬切后不足一包的真实尾音只在上传时补零，保留原始 PCM。
      if keepShortTail && segmentIndex > 0 && current.watch.prefixBytes == 0 && !pcm.isEmpty && pcm.count < 3200 {
        current.continuation.yield(Data(count: 3200 - pcm.count))
      }
      if adaptive { current.watch.finish(bytes: pcm.count + current.watch.prefixBytes, rolling: rolling) }
      current.continuation.finish()
      if rolling { prepareRollingPrefix() }
      segments.append((current.task, current.watch, pcm))
      pcm = Data()
    }
    defer {
      current.continuation.finish()
      for starter in starters { starter.cancel() }
      for prefix in prefixes { prefix.cancel() }
      for review in reviews.values { review.cancel() }
      current.task.cancel()
      current.watch.stop(cancel: true)
      for segment in segments {
        segment.task.cancel()
        segment.watch.stop(cancel: true)
      }
    }

    var sessionHasSpeech = false
    var breath = SpeechBreathDetector()
    var sessionBytes = 0
    var trailingSilenceBytes = 0

    // 仅在自然停顿的候选切点向前看，原始 PCM 要么并回当前段，要么完整交给下一段。
    // 不靠音量判定尾字能否丢弃，也不在停录后等待定时器。
    let lookaheadBytes = bytesPerSecond * 18 / 10
    var pending: [Data] = []
    var nextChunk: Data? = firstChunk
    while var chunk = nextChunk {
      try Task.checkCancellation()
      // 接近上限时按 20 ms 扫描，避免换气横跨两个采集包而被整包音量淹没。
      var nearPause = false
      if protectBoundary && sessionHasSpeech && sessionBytes + chunk.count >= 46 * bytesPerSecond {
        var start = 0
        while start < chunk.count {
          let end = min(start + breath.remaining, chunk.count)
          defer { start = end }
          let rms = SpeechAudio.rmsEnergy(chunk, range: start..<end)
          if breath.observe(rms: rms, bytes: end - start) && sessionBytes + end >= 46 * bytesPerSecond {
            if end < chunk.count {
              pending.append(Data(chunk.dropFirst(end)))
              chunk = Data(chunk.prefix(end))
            }
            nearPause = true
            break
          }
        }
      }
      // 确认下一段确有新音频后再重放前文，刚好在切点松手不会发起仅含前文的请求。
      if pcm.isEmpty, !chunk.isEmpty, current.watch.prefixBytes > 0, let previous = segments.last {
        current.continuation.yield(Data(previous.pcm.suffix(current.watch.prefixBytes)))
      }
      pcm.append(chunk)
      current.continuation.yield(chunk)
      if adaptive, onPartial != nil, let verifyBoundary, current.watch.prefixBytes > 0,
        pcm.count >= SpeechBoundary.flank, reviews[segmentIndex] == nil, let previous = segments.last {
        let review = BoundaryReview(index: segmentIndex)
        reviews[segmentIndex] = review
        let leftTask = previous.task, leftWatch = previous.watch
        let leftMS = (previous.pcm.count + leftWatch.prefixBytes) / 32
        let window = Data(previous.pcm.suffix(SpeechBoundary.flank)) + pcm.prefix(SpeechBoundary.flank)
        starters.append(Task {
          guard let text = try? await leftTask.value, !text.isEmpty, !Task.isCancelled,
            SpeechBoundary.needsReview(left: leftWatch.phrases, leftMS: leftMS) else { return }
          _ = try? await review.fetch(window, early: true, verify: verifyBoundary)
        })
      }


      let audible = SpeechAudio.hasAudibleAudio(chunk, sampleRate: sampleRate)
      if audible {
        sessionHasSpeech = true
        trailingSilenceBytes = 0
      } else if sessionHasSpeech {
        trailingSilenceBytes += chunk.count
      }
      if sessionHasSpeech {
        sessionBytes += chunk.count
      }

      let atDefiniteGap =
        sessionBytes >= softRollBytes
        && !audible
        && prefixBox.isAtDefiniteBoundary(index: segmentIndex)
      let atSilenceFallback =
        sessionBytes >= softRollBytes && trailingSilenceBytes >= rollSilenceBytes
      let shouldRoll = atDefiniteGap || atSilenceFallback || nearPause || sessionBytes >= hardRollBytes
      if shouldRoll {
        let window = min(lookaheadBytes, hardRollBytes - sessionBytes)
        if keepShortTail && window > 0 {
          pending.reverse()
          var buffered = pending.reduce(0) { $0 + $1.count }
          while buffered < window, let more = await iterator.next() {
            try Task.checkCancellation()
            pending.append(more)
            buffered += more.count
          }
          if buffered < window {
            try Task.checkCancellation()
            for tail in pending {
              pcm.append(tail)
              current.continuation.yield(tail)
            }
            logger.notice("ASR short tail kept in segment=\(segmentIndex) bytes=\(buffered)")
            break
          }
          // 倒序存放以便按原始顺序逐包消费，保留原来的静音与硬切计数。
          pending.reverse()
        }
        let reason = atDefiniteGap ? "definite" : (atSilenceFallback ? "silence" : (nearPause ? "breath" : "hard-limit"))
        logger.info(
          "Rolling cloud ASR segment at \(sessionBytes / bytesPerSecond)s (reason: \(reason, privacy: .public), silence \(trailingSilenceBytes)B)"
        )
        lastCutAtSilence = atDefiniteGap || atSilenceFallback || nearPause
        let replay = protectBoundary && !lastCutAtSilence ? SpeechBoundary.overlap : 0
        sealSegment(rolling: true)
        segmentIndex += 1
        if replay > 0 { prefixBox.markOverlap(segmentIndex) }
        current = launchSegmentStream(index: segmentIndex, prefixBytes: replay)
        sessionHasSpeech = false
        breath = SpeechBreathDetector()
        sessionBytes = replay
        trailingSilenceBytes = 0
      }

      if let buffered = pending.popLast() { nextChunk = buffered }
      else { nextChunk = await iterator.next() }
    }
    // 刚好在硬切后松键且新段没有语音时，上一段才是用户实际等待的末段。
    if adaptive && keepShortTail && pcm.count <= SpeechRecoveryPolicy.tailContextLimit && !SpeechAudio.hasAudibleAudio(pcm) {
      segments.last?.watch.prioritizeAtStop()
    }
    sealSegment(rolling: false)
    var recovery = SpeechSegmentRecovery()
    var preparedReviews = [Int: SpeechSegmentRecovery.Review]()
    for index in segments.indices {
      let segment = segments[index]
      try Task.checkCancellation()
      if segment.watch.prefixBytes > 0, !segment.pcm.isEmpty {
        let previous = segments[index - 1]
        let part = recovery.parts.count
        guard part > 0 else { throw SpeechReview.incomplete }
        if let review = reviews[index], let verifyBoundary {
          preparedReviews[part] = { pcm in
            try await review.fetch(pcm, early: false, verify: verifyBoundary)
          }
        }
        recovery.boundaries[part] = SpeechBoundary(
          before: Data(previous.pcm.suffix(SpeechBoundary.extendedFlank)),
          after: Data(segment.pcm.prefix(SpeechBoundary.extendedFlank)),
          leftMS: (previous.pcm.count + previous.watch.prefixBytes) / 32,
          left: previous.watch.phrases, right: [])
      }
      do {
        let text = try await withTaskCancellationHandler {
          try await segment.task.value.trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
          segment.task.cancel()
          segment.watch.stop(cancel: true)
        }
        guard !text.isEmpty else { throw VoxError("未检测到语音", retryable: false) }
        recovery.boundaries[recovery.parts.count]?.right = segment.watch.phrases
        recovery.parts.append(.final(text))
        // 后续仅需上一段的原始末尾做边界复核和极短尾音补传。
        if index > 0 { segments[index - 1].pcm = Data() }
      } catch {
        try Task.checkCancellation()
        if let review = error as? SpeechReview { throw review }
        guard segments.count > 1 else {
          // 两条连接均已失败时保留本地录音供手动重试，避免自动发起第三次请求。
          if segment.watch.backupStarted { throw VoxError(error.localizedDescription, retryable: false) }
          throw error
        }
        if segment.pcm.isEmpty { continue }
        if segment.watch.prefixBytes > 0 {
          // 补传同一段及其上下文，仍按原始切点复核，不能把重叠前文直接拼上。
          recovery.parts.append(.missing(Data(segments[index - 1].pcm.suffix(segment.watch.prefixBytes)) + segment.pcm))
          continue
        }
        if let failure = error as? VoxError, !failure.retryable {
          // 滚动切段后若最后一段不足 100ms（< 3_200B），复传必然失败；直接忽略以免拖垮前面已识别的长录音。
          if !keepShortTail && index == segments.count - 1 && index > 0 && segment.pcm.count < 3_200 {
            continue
          }
          guard SpeechAudio.hasAudibleAudio(segment.pcm) else { continue }
          if index == segments.count - 1 && index > 0
            && failure == .emptyTranscript && recovery.missingCount == 0
          {
            recovery.quietTailCheck = lastCutAtSilence ? .afterSilence : .afterHardCut
          } else {
            recovery.quietTailCheck = .none
          }
        } else if index == segments.count - 1 && index > 0
          && segment.watch.timedOut && lastCutAtSilence && recovery.missingCount == 0
        {
          // 静音切段后的短尾段若因偶发握手/收尾超时失败，仍允许补传返回空终帧时走静默尾段能量复核，
          // 避免因最后 1~2 秒停顿丢弃前面已完整识别的 35 秒正文。
          guard SpeechAudio.hasAudibleAudio(segment.pcm) else { continue }
          recovery.quietTailCheck = .afterSilence
        }
        logger.info("ASR segment \(index) failed, bytes=\(segment.pcm.count), timeout=\(segment.watch.timedOut)")
        if keepShortTail, index == segments.count - 1, index > 0, segment.pcm.count <= SpeechRecoveryPolicy.tailContextLimit,
          recovery.missingCount == 0, case .final(let previous)? = recovery.parts.last {
          let prefix = segments[index - 1].pcm.suffix(6 * bytesPerSecond)
          recovery.tailContext = (previous, Data(prefix) + segment.pcm)
        }
        recovery.parts.append(.missing(segment.pcm))
      }
    }
    try Task.checkCancellation()
    if let verifyBoundary {
      if recovery.missingCount == 0, !recovery.boundaries.isEmpty,
        let candidate = prefixBox.finalCandidate(last: segments.count - 1) {
        onPartial?(candidate)
      }
      return try await recovery.resolved(prepared: preparedReviews, using: verifyBoundary)
    }
    return try recovery.merged()
  }

  public static func buildRequestSettings(
    accuracyFirst: Bool,
    context: SpeechContext,
    boostingTableID: String = "",
    correctTableID: String = ""
  ) throws -> [String: Any] {
    var settings: [String: Any] = [
      "model_name": "bigmodel",
      "enable_itn": true,
      "enable_punc": true,
      "enable_ddc": true,
      "show_utterances": true,
      "result_type": "full",
    ]
    if !accuracyFirst {
      settings["enable_nonstream"] = true
      settings["end_window_size"] = defaultEndWindowSizeMS
      settings["force_to_speech_time"] = defaultForceToSpeechTimeMS
    }

    let fittedHotwords = TokenEstimate.fitHotwords(context.hotwords)
    var corpusContext: [String: Any] = [:]
    if !fittedHotwords.kept.isEmpty {
      corpusContext["hotwords"] = fittedHotwords.kept.map { ["word": $0] }
    }
    if !context.texts.isEmpty {
      corpusContext["context_type"] = "dialog_ctx"
      corpusContext["context_data"] = context.texts.map { ["text": $0] }
    }
    var corpus: [String: Any] = [:]
    if !corpusContext.isEmpty {
      let corpusData = try JSONSerialization.data(withJSONObject: corpusContext)
      corpus["context"] = String(decoding: corpusData, as: UTF8.self)
    }
    let trimmedBoostingID = boostingTableID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedBoostingID.isEmpty {
      corpus["boosting_table_id"] = trimmedBoostingID
    }
    let trimmedCorrectID = correctTableID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedCorrectID.isEmpty {
      corpus["correct_table_id"] = trimmedCorrectID
    }
    if !corpus.isEmpty {
      settings["corpus"] = corpus
    }
    return settings
  }

  private static func recognizeSingleSession(
    _ key: String, _ resource: String,
    boostingTableID: String,
    correctTableID: String,
    defaultAccuracyFirst: Bool,
    _ context: SpeechContext,
    firstChunk: Data, iterator: inout AsyncStream<Data>.AsyncIterator,
    pacedBatch: Bool,
    requireTiming: Bool = false,
    verification: SpeechVerification = .none,
    literalNumbers: Bool = false,
    preconnected: DoubaoPreconnectedSession? = nil,
    watch: SpeechFinishWatch? = nil,
    evidence: SpeechFinishWatch? = nil,
    replayBytes: Int = 0,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> String {
    let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
    let isAgentPlan = trimmedKey.lowercased().hasPrefix("ark-")
    let accuracyFirst = context.accuracyFirstOverride ?? defaultAccuracyFirst
    let endpoint = accuracyFirst ? "bigmodel_nostream" : "bigmodel_async"
    let pathPrefix = isAgentPlan ? "plan/sauc" : "sauc"

    var byteCount = 0
    var replayRemaining = verification != .none ? firstChunk.count : replayBytes
    // 复核连接没有主流的超时监控。单独借用尾包状态，保留原有批量超时和取消路径。
    let responseWatch = verification == .boundary ? SpeechFinishWatch() : watch
    if verification == .boundary { responseWatch?.protect() }
    var settings = try buildRequestSettings(
      accuracyFirst: accuracyFirst,
      context: context,
      boostingTableID: boostingTableID,
      correctTableID: correctTableID
    )

    if literalNumbers { settings["enable_itn"] = false }
    let config = try JSONSerialization.data(withJSONObject: [
      "user": ["uid": "VoxKey"],
      "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1]
        as [String: Any],
      "request": settings,
    ])
    final class ReceiverFailureBox: @unchecked Sendable {
      private let lock = NSLock()
      private var failure: Error?

      func record(_ error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
      }

      var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return failure
      }
    }

    var diagnostics: SpeechDiagnostics.Connection?
    var socket: URLSessionWebSocketTask?
    var receiver: Task<TranscriptIntegrity, Error>?
    var reviewPCM = Data()
    let receiverFailure = ReceiverFailureBox()
    var uploadBuffer = Data()
    let checkedBatch = pacedBatch && context.protectLiveDictation
    let packetBytes = pacedBatch && !checkedBatch ? 16_000 : 6_400
    let backupUpload = SpeechDiagnostics.backup && verification == .none
    var throttleTime = Duration.zero
    let pacingInterval: Duration = pacedBatch ? .milliseconds(4) : .milliseconds(12)
    defer {
      diagnostics?.finish()
      receiver?.cancel()
      socket?.cancel(with: .normalClosure, reason: nil)
    }

    func ensureConnected() async throws -> URLSessionWebSocketTask {
      if let socket { return socket }
      let connection: URLSessionWebSocketTask
      if let reused = preconnected?.take(matchingEndpoint: endpoint) {
        connection = reused
      } else {
        let request = makeWebSocketRequest(
          key: trimmedKey, resource: resource, pathPrefix: pathPrefix, endpoint: endpoint)
        connection = sharedSession.webSocketTask(with: request)
        _ = SpeechDiagnostics.observe(connection)
        connection.resume()
      }
      if verification != .none { SpeechDiagnostics.current?.reviewing() }
      let trace = connection.delegate as? SpeechDiagnostics.Connection
      diagnostics = trace
      socket = connection
      watch?.attach(connection)
      let started = ContinuousClock.now
      try await connection.send(.data(try frame(0x10, config)))
      trace?.configured()
      watch?.progress()
      receiver = Task {
        do {
          return try await receiveTranscript(from: connection, started: started, diagnostics: trace, watch: responseWatch, onPartial: onPartial)
        } catch {
          receiverFailure.record(error)
          // 接收端已报错/断链时立刻关闭连接，解除发送循环可能存在的阻塞。
          connection.cancel(with: .goingAway, reason: nil)
          throw error
        }
      }
      return connection
    }

    do {
      let connection = try await ensureConnected()

      var currentChunk: Data? = firstChunk
      while let chunk = currentChunk {
        try Task.checkCancellation()
        if let err = receiverFailure.error {
          throw err
        }
        if context.protectLiveDictation { reviewPCM.append(chunk) }
        byteCount += chunk.count
        uploadBuffer.append(chunk)

        let needsPacing = pacedBatch || uploadBuffer.count > packetBytes * 4
        while uploadBuffer.count >= packetBytes {
          try Task.checkCancellation()
          if let err = receiverFailure.error {
            throw err
          }
          let packetStart = ContinuousClock.now
          let packet = Data(uploadBuffer.prefix(packetBytes))
          uploadBuffer.removeFirst(packetBytes)
          let message = try frame(0x20, packet)
          diagnostics?.sending()
          try await connection.send(.data(message))
          let replayed = min(replayRemaining, packet.count)
          diagnostics?.sent(packet.count, replayed: replayed)
          replayRemaining -= replayed
          watch?.uploaded(packet.count)
          watch?.progress()
          if needsPacing && backupUpload {
            if uploadBuffer.count >= packetBytes {
              let sentAt = ContinuousClock.now
              let pause = BackupPacing.remaining(
                sealed: watch?.sealed == true, elapsed: packetStart.duration(to: sentAt))
              if pause > .zero {
                try await Task.sleep(until: sentAt + pause, clock: .continuous)
                throttleTime += sentAt.duration(to: .now)
              }
            }
          } else if checkedBatch {
            let sentAt = ContinuousClock.now
            let pause = verification.packetDelay(remainingBytes: uploadBuffer.count,
                                                 elapsed: packetStart.duration(to: sentAt))
            if pause > .zero {
              try await Task.sleep(until: sentAt + pause, clock: .continuous)
              throttleTime += sentAt.duration(to: .now)
            }
          } else if needsPacing {
            try await Task.sleep(for: pacingInterval)
          }
        }
        currentChunk = await iterator.next()
      }

      if let err = receiverFailure.error {
        throw err
      }
      if !byteCount.isMultiple(of: 2) {
        byteCount -= 1
        if !uploadBuffer.isEmpty { uploadBuffer.removeLast() }
      }
      guard byteCount >= 3_200 else {
        throw VoxError("录音时间太短，未检测到语音", retryable: false)
      }
      guard let receiver else {
        throw VoxError("未检测到语音", retryable: false)
      }

      try Task.checkCancellation()
      let tailStart = Date()
      if watch != nil { logger.info("ASR final packet sending, bytes=\(byteCount)") }
      let message = try frame(0x22, uploadBuffer)
      responseWatch?.sendingTail()
      diagnostics?.sending()
      try await connection.send(.data(message))
      diagnostics?.sent(uploadBuffer.count, replayed: min(replayRemaining, uploadBuffer.count))
      watch?.sentTail(replayMS: watch?.isProtected == true && !backupUpload
        ? diagnostics?.estimatedReplayMS() : nil)
      if verification == .boundary {
        let session = SpeechDiagnostics.current?.id ?? "-"
        logger.notice("ASR boundary upload session=\(session, privacy: .public) bytes=\(byteCount) pacing=\(String(describing: throttleTime), privacy: .public)")
      }
      if backupUpload {
        logger.notice("ASR backup upload complete bytes=\(byteCount) pacing=\(String(describing: throttleTime), privacy: .public)")
      }
      watch?.progress()
      let timeoutSeconds = pacedBatch ? 25 : 15
      let deadline: Task<Void, Error>? = watch == nil ? Task {
        try await Task.sleep(for: .seconds(timeoutSeconds))
        connection.cancel(with: .goingAway, reason: nil)
      } : nil
      defer { deadline?.cancel() }
      let result = try await withTaskCancellationHandler {
        try await receiver.value
      } onCancel: {
        connection.cancel(with: .goingAway, reason: nil)
      }
      let tailMS = Int(Date().timeIntervalSince(tailStart) * 1000)
      logger.info("ASR \(endpoint, privacy: .public) last packet to final: \(tailMS) ms")
      guard context.protectLiveDictation else { return result.text }
      do {
        let text = try result.checked(pcm: reviewPCM, requireTiming: requireTiming)
        evidence?.record(result.phrases)
        return text
      } catch let issue as SpeechReview {
        guard SpeechRecoveryPolicy.action(for: issue, mayReview: verification == .none) == .reviewSegment else { throw issue }
        // 原连接已经拿到终帧。只复核当前段，不重新发送其他已成功段，不递归重试。
        watch?.stop()
        connection.cancel(with: .normalClosure, reason: nil)
        deadline?.cancel()
        logger.notice("ASR integrity review amount=\(issue == .amount) bytes=\(byteCount) timing=\(result.hasTiming(for: reviewPCM)) phrases=\(result.phrases.count)")
        if requireTiming && issue == .incomplete { throw BatchReview(original: result) }
        var checkContext = context
        checkContext.accuracyFirstOverride = true
        func recheck(_ literal: Bool) async throws -> String {
          var parts = [String]()
          // 避免以完全相同的切点重现长录音的批量漏句。
          let limit = issue == .incomplete ? 12 * bytesPerSecond : maxBatchSegmentBytes
          for piece in SpeechAudio.splitAtSilence(reviewPCM, sampleRate: sampleRate, maxSegmentBytes: limit) {
            try Task.checkCancellation()
            var empty = AsyncStream<Data> { $0.finish() }.makeAsyncIterator()
            let verified = try await recognizeSingleSession(
              key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
              defaultAccuracyFirst: true, checkContext, firstChunk: piece, iterator: &empty,
              pacedBatch: true, verification: .integrity, literalNumbers: literal, onPartial: nil)
            parts.append(verified)
          }
          return SpeechSegmentRecovery.joinSegments(parts)
        }
        do {
          if issue == .amount && !MoneyGuard.isBroken(result.text) { throw issue }
          let first = try await recheck(false)
          if issue == .amount {
            let repaired = try MoneyGuard.repair(result.text, first: first, second: try await recheck(true))
            return try result.checkedAfterRepair(repaired, pcm: reviewPCM)
          }
          return try result.verified(first, pcm: reviewPCM)
        } catch let review as SpeechReview where review.boundaryDraft != nil {
          throw review
        } catch {
          try Task.checkCancellation()
          throw issue
        }
      }
    } catch let review as BatchReview {
      throw review
    } catch let review as SpeechReview {
      throw review
    } catch let error as VoxError {
      if let logID = (socket?.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Tt-Logid")
      {
        logger.error(
          "ASR error: \(error.message, privacy: .public) (logID: \(logID, privacy: .public))")
      }
      throw error
    } catch {
      try Task.checkCancellation()
      if watch?.timedOut == true {
        logger.info("ASR finish timeout, bytes=\(byteCount)")
        throw VoxError("等待豆包识别结果超时")
      }
      let status = (socket?.response as? HTTPURLResponse)?.statusCode ?? 0
      let networkError = error as NSError
      switch status {
      case 401:
        throw VoxError("豆包 API Key 无效或已失效（401），请检查密钥", retryable: watch?.isProtected != true)
      case 403:
        throw VoxError("豆包 API Key 没有调用资源 \(resource) 的权限（403），请在火山引擎控制台开通对应模型", retryable: watch?.isProtected != true)
      case 429: throw VoxError("豆包请求过多，请稍后重试", retryable: watch?.isProtected != true)
      default:
        if networkError.code == -1001 {
          throw VoxError("等待豆包识别结果超时，请检查网络后重试")
        }
        let code = status > 101 ? "HTTP \(status)" : "网络错误 \(networkError.code)"
        throw VoxError("豆包连接失败（\(code)）：\(networkError.localizedDescription)")
      }
    }
  }

  private static func receiveTranscript(
    from socket: URLSessionWebSocketTask, started: ContinuousClock.Instant,
    diagnostics: SpeechDiagnostics.Connection?,
    watch: SpeechFinishWatch?, onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> TranscriptIntegrity {
    var evidence = TranscriptIntegrity()
    var last = SpeechPartialTranscript()
    while true {
      guard case .data(let data) = try await socket.receive() else {
        throw VoxError("识别响应格式异常")
      }
      diagnostics?.response()
      let parsed = try parseFrame(data)
      evidence.ingest(parsed)
      watch?.responded(
        changed: !parsed.text.isEmpty && parsed.partial.fullText != last.fullText,
        confirmed: !parsed.partial.confirmed.isEmpty && parsed.partial.confirmed != last.confirmed)
      diagnostics?.received(text: !parsed.text.isEmpty, final: parsed.isLast)
      if !parsed.text.isEmpty {
        if last.isEmpty {
          logger.info("ASR first result after config send started: \(String(describing: started.duration(to: .now)), privacy: .public)")
        }
        if !parsed.isLast {
          if parsed.partial != last { watch?.progress() }
          last = parsed.partial
          onPartial?(parsed.partial)
        }
      }
      if parsed.isLast {
        if watch?.prematureFinal == true { throw VoxError("语音上传未完成，收到提前终帧") }
        // 空尾帧不能把尚未定稿的预览当作最终文字。
        let transcript = parsed.text
        if transcript.isEmpty && !last.isEmpty { throw VoxError("未收到最终识别结果") }
        guard !transcript.isEmpty else { throw VoxError.emptyTranscript }
        return evidence
      }
    }
  }

  private static func frame(_ type: UInt8, _ payload: Data) throws -> Data {
    let compressed = try gzipCompress(payload)
    let serialAndCompress: UInt8 = type == 0x10 ? 0x11 : 0x01
    var result = Data(capacity: 8 + compressed.count)
    result.append(contentsOf: [0x11, type, serialAndCompress, 0x00])
    withUnsafeBytes(of: UInt32(compressed.count).bigEndian) { result.append(contentsOf: $0) }
    result.append(compressed)
    return result
  }

  public static func gzipCompress(_ data: Data) throws -> Data {
    var stream = z_stream()
    guard
      deflateInit2_(
        &stream,
        Z_DEFAULT_COMPRESSION,
        Z_DEFLATED,
        MAX_WBITS + 16,
        8,
        Z_DEFAULT_STRATEGY,
        ZLIB_VERSION,
        Int32(MemoryLayout<z_stream>.size)
      ) == Z_OK
    else {
      throw VoxError("音频压缩初始化失败")
    }
    defer { deflateEnd(&stream) }

    if data.isEmpty {
      var output = Data(count: 64)
      let status: Int32 = output.withUnsafeMutableBytes { outPtr in
        stream.next_in = nil
        stream.avail_in = 0
        stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
        stream.avail_out = uInt(outPtr.count)
        return deflate(&stream, Z_FINISH)
      }
      guard status == Z_STREAM_END else { throw VoxError("音频压缩失败") }
      output.count = Int(stream.total_out)
      return output
    }

    let bound = deflateBound(&stream, uLong(data.count))
    var output = Data(count: Int(bound))
    let status: Int32 = data.withUnsafeBytes { inPtr in
      output.withUnsafeMutableBytes { outPtr in
        stream.next_in = UnsafeMutablePointer(mutating: inPtr.bindMemory(to: Bytef.self).baseAddress)
        stream.avail_in = uInt(inPtr.count)
        stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
        stream.avail_out = uInt(outPtr.count)
        return deflate(&stream, Z_FINISH)
      }
    }
    guard status == Z_STREAM_END else { throw VoxError("音频压缩失败") }
    output.count = Int(stream.total_out)
    return output
  }

  public static func gzipDecompress(_ data: Data) throws -> Data {
    guard !data.isEmpty else { return Data() }
    var stream = z_stream()
    guard
      inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        == Z_OK
    else {
      throw VoxError("无法读取豆包识别响应")
    }
    defer { inflateEnd(&stream) }

    var output = Data()
    let chunkSize = 16_384
    var chunk = [UInt8](repeating: 0, count: chunkSize)

    try data.withUnsafeBytes { inPtr in
      stream.next_in = UnsafeMutablePointer(mutating: inPtr.bindMemory(to: Bytef.self).baseAddress)
      stream.avail_in = uInt(inPtr.count)
      while true {
        let status: Int32 = chunk.withUnsafeMutableBytes { outPtr in
          stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
          stream.avail_out = uInt(chunkSize)
          return inflate(&stream, Z_NO_FLUSH)
        }
        let produced = chunkSize - Int(stream.avail_out)
        if produced > 0 {
          output.append(contentsOf: chunk[0..<produced])
        }
        if status == Z_STREAM_END { return }
        if status != Z_OK { throw VoxError("无法读取豆包识别响应") }
        if produced == 0 && stream.avail_in == 0 { return }
      }
    }
    return output
  }

  public static func parse(_ data: Data) throws -> (Bool, String) {
    let parsed = try parseFrame(data)
    return (parsed.isLast, parsed.text)
  }

  public static func parseFrame(_ data: Data) throws -> DoubaoParsedFrame {
    let invalid = VoxError("无法读取豆包识别响应")
    guard data.count >= 8, data[0] >> 4 == 1 else { throw invalid }
    var offset = Int(data[0] & 15) * 4
    func number() throws -> UInt32 {
      guard offset >= 4, offset + 4 <= data.count else { throw invalid }
      defer { offset += 4 }
      return data.withUnsafeBytes {
        $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian
      }
    }
    if data[1] >> 4 == 15 {
      let code = try number()
      var detail = ""
      if offset + 4 <= data.count {
        let size = Int(try number())
        if size > 0, offset + size == data.count {
          let payload = Data(data[offset..<data.count])
          if let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
            detail =
              (object["message"] as? String)
              ?? (object["error_message"] as? String)
              ?? ((object["error"] as? [String: Any])?["message"] as? String)
              ?? ""
          }
          if detail.isEmpty, let raw = String(data: payload, encoding: .utf8) {
            detail = raw.trimmingCharacters(in: .whitespacesAndNewlines)
          }
        }
      }
      if code == 45_000_081 {
        detail = "8 秒内未收到下一段音频，服务端已结束会话；请检查麦克风输入和网络后重试"
      }
      if detail.count > 240 { detail = String(detail.prefix(240)) + "…" }
      throw VoxError("豆包服务端错误 \(code)" + (detail.isEmpty ? "" : "：\(detail)"))
    }
    guard data[1] >> 4 == 9 else { throw invalid }
    if data[1] & 1 != 0 { _ = try number() }
    let count = Int(try number())
    guard offset + count == data.count else { throw invalid }
    var body = Data(data.dropFirst(offset))
    if data[2] & 15 == 1 {
      body = try gzipDecompress(body)
    }
    let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let result = json?["result"] as? [String: Any]
    let isLast = data[1] & 2 != 0
    let topText = result?["text"] as? String ?? ""

    if let utterances = result?["utterances"] as? [[String: Any]], !utterances.isEmpty {
      var confirmedParts: [String] = []
      var interimParts: [String] = []
      var lastNonEmptyDefinite = false
      var phrases: [SpeechPhrase] = []

      for item in utterances {
        guard let uttText = item["text"] as? String, !uttText.isEmpty else { continue }
        let isDefinite = (item["definite"] as? Bool) ?? false
        let words = (item["words"] as? [[String: Any]] ?? []).compactMap { word -> SpeechSpan? in
          guard let start = word["start_time"] as? Int, let end = word["end_time"] as? Int,
            start >= 0, end > start else { return nil }
          return SpeechSpan(start: start, end: end, text: word["text"] as? String ?? "")
        }
        phrases.append(SpeechPhrase(
          text: uttText, start: item["start_time"] as? Int ?? -1,
          end: item["end_time"] as? Int ?? -1, definite: isDefinite, words: words))
        if isDefinite || isLast {
          confirmedParts.append(uttText)
        } else {
          interimParts.append(uttText)
        }
        lastNonEmptyDefinite = isDefinite || isLast
      }

      let confirmed = confirmedParts.joined()
      let interim = interimParts.joined()
      let effectiveText = topText.isEmpty ? (confirmed + interim) : topText
      let partial: SpeechPartialTranscript
      if isLast {
        partial = SpeechPartialTranscript(confirmed: effectiveText, interim: "")
      } else if !confirmed.isEmpty || !interim.isEmpty {
        partial = SpeechPartialTranscript(confirmed: confirmed, interim: interim)
      } else {
        partial = SpeechPartialTranscript(confirmed: "", interim: effectiveText)
      }
      let hasDefiniteBoundary = !confirmed.isEmpty && interim.isEmpty && lastNonEmptyDefinite
      var parsed = DoubaoParsedFrame(
        isLast: isLast,
        text: effectiveText,
        partial: partial,
        hasDefiniteBoundary: hasDefiniteBoundary
      )
      parsed.phrases = phrases
      return parsed
    }

    let partial =
      isLast
      ? SpeechPartialTranscript(confirmed: topText, interim: "")
      : SpeechPartialTranscript(confirmed: "", interim: topText)
    return DoubaoParsedFrame(
      isLast: isLast,
      text: topText,
      partial: partial,
      hasDefiniteBoundary: isLast && !topText.isEmpty
    )
  }
}
