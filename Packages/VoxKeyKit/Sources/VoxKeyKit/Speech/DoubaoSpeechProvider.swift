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
    let effectiveContext =
      context.hotwords.isEmpty && !words.isEmpty
      ? SpeechContext(
        hotwords: words, texts: context.texts, accuracyFirstOverride: context.accuracyFirstOverride)
      : context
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
      let orderedParts: [(Int, String)] = try await withThrowingTaskGroup(
        of: (Int, String).self
      ) { group in
        var nextIndex = 0
        func enqueueNext() {
          guard nextIndex < segments.count else { return }
          let index = nextIndex
          let segment = segments[index]
          nextIndex += 1
          group.addTask {
            do {
              var emptyIt = AsyncStream<Data> { $0.finish() }.makeAsyncIterator()
              let text = try await recognizeSingleSession(
                key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
                defaultAccuracyFirst: defaultAccuracyFirst,
                context, firstChunk: segment, iterator: &emptyIt, pacedBatch: true,
                onPartial: nil)
              return (index, text.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch let error as VoxError where !error.retryable && !SpeechAudio.hasAudibleAudio(segment) {
              return (index, "")
            }
          }
        }
        for _ in 0..<min(maxConcurrentSegments, segments.count) {
          enqueueNext()
        }
        var results: [(Int, String)] = []
        results.reserveCapacity(segments.count)
        for try await item in group {
          results.append(item)
          enqueueNext()
        }
        return results
      }
      let merged = SpeechSegmentRecovery.joinSegments(
        orderedParts.sorted { $0.0 < $1.0 }.map(\.1)
      )
      guard !merged.isEmpty else {
        throw VoxError("未检测到语音，请重试", retryable: false)
      }
      return merged
    }

    let adaptive = !(context.accuracyFirstOverride ?? defaultAccuracyFirst) && onPartial != nil
    return try await recognizeStream(
      firstChunk: firstChunk, iterator: &iterator, adaptive: adaptive, onPartial: onPartial
    ) { index, stream, watch, segmentCallback in
      var segIt = stream.makeAsyncIterator()
      guard let first = await segIt.next() else {
        throw VoxError("未检测到语音", retryable: false)
      }
      return try await recognizeSingleSession(
        key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
        defaultAccuracyFirst: defaultAccuracyFirst,
        context, firstChunk: first, iterator: &segIt, pacedBatch: false,
        preconnected: index == 0 ? preconnected : nil,
        watch: adaptive ? watch : nil, onPartial: segmentCallback)
    }
  }

  static func recognizeStream(
    firstChunk: Data, iterator: inout AsyncStream<Data>.AsyncIterator, adaptive: Bool,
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
        lock.unlock()
        return SpeechPartialTranscript(
          confirmed: SpeechSegmentRecovery.joinSegments(confirmedParts),
          interim: interimText
        )
      }

      func isAtDefiniteBoundary(index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return definiteBoundaryBySegment[index] == true
      }
    }

    let prefixBox = SegmentPrefixBox()

    func launchSegmentStream(index: Int) -> (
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
      let watch = SpeechFinishWatch()
      let task = Task<String, Error> {
        defer { watch.stop() }
        return try await run(index, pipe.stream, watch, segmentCallback)
      }
      return (pipe.continuation, task, watch)
    }

    var segmentIndex = 0
    var lastCutAtSilence = false
    // 保活帧只在上传流里存在，不能用网络字节偏移切本地 WAV。
    var segments: [(task: Task<String, Error>, watch: SpeechFinishWatch, pcm: Data)] = []
    var current = launchSegmentStream(index: segmentIndex)
    var pcm = Data()
    func sealSegment() {
      if adaptive { current.watch.finish(bytes: pcm.count) }
      current.continuation.finish()
      segments.append((current.task, current.watch, pcm))
      pcm = Data()
    }
    defer {
      current.continuation.finish()
      current.task.cancel()
      current.watch.stop(cancel: true)
      for segment in segments {
        segment.task.cancel()
        segment.watch.stop(cancel: true)
      }
    }

    var sessionHasSpeech = false
    var sessionBytes = 0
    var trailingSilenceBytes = 0

    var nextChunk: Data? = firstChunk
    while let chunk = nextChunk {
      try Task.checkCancellation()
      pcm.append(chunk)
      current.continuation.yield(chunk)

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
      let shouldRoll = atDefiniteGap || atSilenceFallback || sessionBytes >= hardRollBytes
      if shouldRoll {
        let reason = atDefiniteGap ? "definite" : (atSilenceFallback ? "silence" : "hard-limit")
        logger.info(
          "Rolling cloud ASR segment at \(sessionBytes / bytesPerSecond)s (reason: \(reason, privacy: .public), silence \(trailingSilenceBytes)B)"
        )
        lastCutAtSilence = atDefiniteGap || atSilenceFallback
        sealSegment()
        segmentIndex += 1
        current = launchSegmentStream(index: segmentIndex)
        sessionHasSpeech = false
        sessionBytes = 0
        trailingSilenceBytes = 0
      }

      nextChunk = await iterator.next()
    }
    sealSegment()
    var recovery = SpeechSegmentRecovery()
    for index in segments.indices {
      let segment = segments[index]
      try Task.checkCancellation()
      do {
        let text = try await withTaskCancellationHandler {
          try await segment.task.value.trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
          segment.task.cancel()
          segment.watch.stop(cancel: true)
        }
        guard !text.isEmpty else { throw VoxError("未检测到语音", retryable: false) }
        recovery.parts.append(.final(text))
        segments[index].pcm = Data()
      } catch {
        try Task.checkCancellation()
        guard segments.count > 1 else { throw error }
        if segment.pcm.isEmpty { continue }
        if let failure = error as? VoxError, !failure.retryable {
          // 滚动切段后若最后一段不足 100ms（< 3_200B），复传必然失败；直接忽略以免拖垮前面已识别的长录音。
          if index == segments.count - 1 && index > 0 && segment.pcm.count < 3_200 {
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
        recovery.parts.append(.missing(segment.pcm))
      }
    }
    try Task.checkCancellation()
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
    preconnected: DoubaoPreconnectedSession? = nil,
    watch: SpeechFinishWatch? = nil,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> String {
    let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
    let isAgentPlan = trimmedKey.lowercased().hasPrefix("ark-")
    let accuracyFirst = context.accuracyFirstOverride ?? defaultAccuracyFirst
    let endpoint = accuracyFirst ? "bigmodel_nostream" : "bigmodel_async"
    let pathPrefix = isAgentPlan ? "plan/sauc" : "sauc"

    var byteCount = 0
    let settings = try buildRequestSettings(
      accuracyFirst: accuracyFirst,
      context: context,
      boostingTableID: boostingTableID,
      correctTableID: correctTableID
    )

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
    var receiver: Task<String, Error>?
    let receiverFailure = ReceiverFailureBox()
    var uploadBuffer = Data()
    let packetBytes = pacedBatch ? 16_000 : 6_400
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
          return try await receiveTranscript(from: connection, started: started, diagnostics: trace, watch: watch, onPartial: onPartial)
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
        byteCount += chunk.count
        uploadBuffer.append(chunk)

        let needsPacing = pacedBatch || uploadBuffer.count > packetBytes * 4
        while uploadBuffer.count >= packetBytes {
          try Task.checkCancellation()
          if let err = receiverFailure.error {
            throw err
          }
          let packet = Data(uploadBuffer.prefix(packetBytes))
          uploadBuffer.removeFirst(packetBytes)
          let message = try frame(0x20, packet)
          diagnostics?.sending()
          try await connection.send(.data(message))
          diagnostics?.sent(packet.count)
          watch?.progress()
          if needsPacing {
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
      diagnostics?.sending()
      try await connection.send(.data(message))
      diagnostics?.sent(uploadBuffer.count)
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
      return result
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
        throw VoxError("豆包 API Key 无效或已失效（401），请检查密钥")
      case 403:
        throw VoxError("豆包 API Key 没有调用资源 \(resource) 的权限（403），请在火山引擎控制台开通对应模型")
      case 429: throw VoxError("豆包请求过多，请稍后重试")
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
  ) async throws -> String {
    var last = SpeechPartialTranscript()
    while true {
      guard case .data(let data) = try await socket.receive() else {
        throw VoxError("识别响应格式异常")
      }
      diagnostics?.response()
      let parsed = try parseFrame(data)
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
        // 空尾帧不能把尚未定稿的预览当作最终文字。
        let transcript = parsed.text
        if transcript.isEmpty && !last.isEmpty { throw VoxError("未收到最终识别结果") }
        guard !transcript.isEmpty else { throw VoxError.emptyTranscript }
        return transcript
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

      for item in utterances {
        guard let uttText = item["text"] as? String, !uttText.isEmpty else { continue }
        let isDefinite = (item["definite"] as? Bool) ?? false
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
      return DoubaoParsedFrame(
        isLast: isLast,
        text: effectiveText,
        partial: partial,
        hasDefiniteBoundary: hasDefiniteBoundary
      )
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
