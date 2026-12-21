import AVFoundation
import Foundation
import OSLog
import Synchronization
import zlib

final class PreconnectedSpeechSession: @unchecked Sendable {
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

  func cancelIfUnused() {
    guard !consumed.exchange(true, ordering: .relaxed) else { return }
    socket.cancel(with: .normalClosure, reason: nil)
  }
}

struct VoxError: LocalizedError {
  let message: String
  let retryable: Bool
  init(_ text: String, retryable: Bool = true) {
    message = text
    self.retryable = retryable
  }
  var errorDescription: String? { message }
}

protocol SpeechRecognitionProviderAdapter: Sendable {
  func validate(service: SpeechService) async throws -> String
  func recognize(
    service: SpeechService,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    preconnected: PreconnectedSpeechSession?,
    onPartialText: (@Sendable (String) -> Void)?
  ) async throws -> String
}

extension SpeechRecognitionProviderAdapter {
  func recognize(
    service: SpeechService,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    onPartialText: (@Sendable (String) -> Void)?
  ) async throws -> String {
    try await recognize(
      service: service,
      words: words,
      context: context,
      audio: audio,
      preconnected: nil,
      onPartialText: onPartialText
    )
  }

  func recognize(service: SpeechService, words: [String], audio: AsyncStream<Data>) async throws
    -> String
  {
    try await recognize(
      service: service,
      words: words,
      context: SpeechContext(hotwords: words),
      audio: audio,
      preconnected: nil,
      onPartialText: nil
    )
  }
}

struct DoubaoSpeechProviderAdapter: SpeechRecognitionProviderAdapter {
  static let accuracyKey = "doubao.accuracyFirst"
  private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "voice-performance")
  func validate(service: SpeechService) async throws -> String {
    guard !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw VoxError("请填写豆包 API Key")
    }
    guard !service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw VoxError("请填写豆包资源 ID")
    }
    let data = try Self.sample()
    return try await recognize(
      service: service, words: [],
      audio: AsyncStream {
        $0.yield(data)
        $0.finish()
      })
  }

  private static let sharedSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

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

  /// 按下快捷键瞬间并行发起 DNS/TCP/TLS/WebSocket 握手，只等发送首帧配置时再消费该连接。
  static func preconnect(
    service: SpeechService, accuracyFirstOverride: Bool? = nil
  ) -> PreconnectedSpeechSession? {
    let trimmedKey = service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedResource = service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty, !trimmedResource.isEmpty else { return nil }
    let isAgentPlan = trimmedKey.lowercased().hasPrefix("ark-")
    let accuracyFirst =
      accuracyFirstOverride ?? UserDefaults.standard.bool(forKey: accuracyKey)
    let endpoint = accuracyFirst ? "bigmodel_nostream" : "bigmodel_async"
    let pathPrefix = isAgentPlan ? "plan/sauc" : "sauc"
    let request = makeWebSocketRequest(
      key: trimmedKey, resource: trimmedResource, pathPrefix: pathPrefix, endpoint: endpoint)
    let socket = sharedSession.webSocketTask(with: request)
    socket.resume()
    return PreconnectedSpeechSession(socket: socket, endpoint: endpoint)
  }

  func recognize(
    service: SpeechService,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    preconnected: PreconnectedSpeechSession? = nil,
    onPartialText: (@Sendable (String) -> Void)?
  ) async throws -> String {
    let effectiveContext =
      context.hotwords.isEmpty && !words.isEmpty
      ? SpeechContext(
        hotwords: words, texts: context.texts, accuracyFirstOverride: context.accuracyFirstOverride)
      : context
    return try await Self.recognize(
      service.apiKey, service.resourceID,
      boostingTableID: service.boostingTableID,
      correctTableID: service.correctTableID,
      effectiveContext, audio,
      preconnected: preconnected,
      onPartialText: onPartialText)
  }

  static func sample() throws -> Data {
    guard let url = Bundle.main.url(forResource: "Probe", withExtension: "wav") else {
      throw VoxError("缺少验证音频")
    }
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
    guard
      let buffer = AVAudioPCMBuffer(
        pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))
    else { throw VoxError("无法读取验证音频") }
    try file.read(into: buffer)
    return Data(bytes: buffer.int16ChannelData![0], count: Int(buffer.frameLength) * 2)

  }

  private static let bytesPerSecond = 32_000
  private static let maxBatchSegmentBytes = 48 * bytesPerSecond
  /// 实时流式滚动切段：超过 35 秒且检测到 0.5 秒自然换气静音即静默切段，最迟 52 秒硬切，避免触碰单会话时长上限。
  private static let softRollBytes = 35 * bytesPerSecond
  private static let hardRollBytes = 52 * bytesPerSecond
  private static let rollSilenceBytes = bytesPerSecond / 2

  private static func recognize(
    _ key: String, _ resource: String,
    boostingTableID: String = "",
    correctTableID: String = "",
    _ context: SpeechContext, _ audio: AsyncStream<Data>,
    preconnected: PreconnectedSpeechSession? = nil,
    onPartialText: (@Sendable (String) -> Void)?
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
          context, firstChunk: fullAudio, iterator: &emptyIt, pacedBatch: true,
          preconnected: preconnected,
          onPartialText: onPartialText)
      }
      let segments = splitAtSilence(fullAudio, maxSegmentBytes: maxBatchSegmentBytes)
      logger.info("Batch ASR splitting \(fullAudio.count) bytes into \(segments.count) concurrent segments")
      let orderedParts: [(Int, String)] = try await withThrowingTaskGroup(
        of: (Int, String).self
      ) { group in
        for (index, segment) in segments.enumerated() {
          group.addTask {
            do {
              var emptyIt = AsyncStream<Data> { $0.finish() }.makeAsyncIterator()
              let text = try await recognizeSingleSession(
                key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
                context, firstChunk: segment, iterator: &emptyIt, pacedBatch: true,
                onPartialText: nil)
              return (index, text.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch let error as VoxError where !error.retryable {
              return (index, "")
            }
          }
        }
        var results: [(Int, String)] = []
        for try await item in group {
          results.append(item)
        }
        return results
      }
      let merged = orderedParts.sorted { $0.0 < $1.0 }.map(\.1).filter { !$0.isEmpty }.joined()
      guard !merged.isEmpty else {
        throw VoxError("未检测到语音，请重试", retryable: false)
      }
      return merged
    }

    // 2. 实时云端流式模式：VAD 换气自动滚动分段识别
    final class SegmentPrefixBox: @unchecked Sendable {
      private let lock = NSLock()
      private var segments: [Int: String] = [:]

      func update(index: Int, text: String) -> String {
        lock.lock()
        segments[index] = text
        let combined = segments.keys.sorted().compactMap { segments[$0] }.filter { !$0.isEmpty }
          .joined()
        lock.unlock()
        return combined
      }
    }

    let prefixBox = SegmentPrefixBox()

    func launchSegmentStream(index: Int) -> (
      continuation: AsyncStream<Data>.Continuation, task: Task<String, Error>
    ) {
      let pipe = AsyncStream<Data>.makeStream()
      let segmentCallback: (@Sendable (String) -> Void)? =
        if let callback = onPartialText {
          { partial in
            let combined = prefixBox.update(index: index, text: partial)
            if !combined.isEmpty { callback(combined) }
          }
        } else {
          nil
        }
      let task = Task<String, Error> {
        var segIt = pipe.stream.makeAsyncIterator()
        guard let first = await segIt.next() else {
          throw VoxError("未检测到语音", retryable: false)
        }
        return try await recognizeSingleSession(
          key, resource, boostingTableID: boostingTableID, correctTableID: correctTableID,
          context, firstChunk: first, iterator: &segIt, pacedBatch: false,
          preconnected: index == 0 ? preconnected : nil,
          onPartialText: segmentCallback)
      }
      return (pipe.continuation, task)
    }

    var segmentIndex = 0
    var segmentTasks: [Task<String, Error>] = []
    var current = launchSegmentStream(index: segmentIndex)
    segmentTasks.append(current.task)
    defer {
      current.continuation.finish()
      for task in segmentTasks { task.cancel() }
    }

    var sessionHasSpeech = false
    var sessionBytes = 0
    var trailingSilenceBytes = 0

    var nextChunk: Data? = firstChunk
    while let chunk = nextChunk {
      try Task.checkCancellation()
      current.continuation.yield(chunk)

      let audible = hasAudibleAudio(chunk)
      if audible {
        sessionHasSpeech = true
        trailingSilenceBytes = 0
      } else if sessionHasSpeech {
        trailingSilenceBytes += chunk.count
      }
      if sessionHasSpeech {
        sessionBytes += chunk.count
      }

      let shouldRoll =
        (sessionBytes >= softRollBytes && trailingSilenceBytes >= rollSilenceBytes)
        || sessionBytes >= hardRollBytes
      if shouldRoll {
        logger.info(
          "Rolling cloud ASR segment at \(sessionBytes / bytesPerSecond)s (silence \(trailingSilenceBytes)B)"
        )
        current.continuation.finish()
        segmentIndex += 1
        current = launchSegmentStream(index: segmentIndex)
        segmentTasks.append(current.task)
        sessionHasSpeech = false
        sessionBytes = 0
        trailingSilenceBytes = 0
      }

      nextChunk = await iterator.next()
    }
    current.continuation.finish()

    var transcripts: [String] = []
    for (index, task) in segmentTasks.enumerated() {
      try Task.checkCancellation()
      do {
        let part = try await task.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !part.isEmpty { transcripts.append(part) }
      } catch let error as VoxError where !error.retryable {
        // 切段后末尾若没有继续说话，纯静音尾段直接忽略
        if segmentTasks.count > 1 && index > 0 { continue }
        throw error
      }
    }

    let merged = transcripts.joined()
    guard !merged.isEmpty else {
      throw VoxError("未检测到语音，请重试", retryable: false)
    }
    return merged
  }

  /// 按最大字节数切分 16kHz 16-bit PCM 音频，优先在每段末尾 6 秒窗口内寻找最安静的 200ms 停顿点切分。
  private static func splitAtSilence(_ pcm: Data, maxSegmentBytes: Int) -> [Data] {
    let alignedTotal = pcm.count - (pcm.count % 2)
    guard alignedTotal > maxSegmentBytes else {
      return [Data(pcm.prefix(alignedTotal))]
    }
    let windowBytes = 6 * bytesPerSecond
    let stepBytes = 6_400 // 200ms
    var segments: [Data] = []
    var start = 0
    while start < alignedTotal {
      let remaining = alignedTotal - start
      if remaining <= maxSegmentBytes {
        segments.append(Data(pcm[start..<alignedTotal]))
        break
      }
      let idealEnd = start + maxSegmentBytes
      let searchStart = max(start + bytesPerSecond * 10, idealEnd - windowBytes)
      var bestSplit = idealEnd
      var lowestEnergy = Double.greatestFiniteMagnitude
      var pos = searchStart
      while pos + stepBytes <= idealEnd {
        let energy = rmsEnergy(pcm, range: pos..<(pos + stepBytes))
        if energy < lowestEnergy {
          lowestEnergy = energy
          bestSplit = pos + stepBytes / 2
        }
        pos += stepBytes
      }
      bestSplit -= bestSplit % 2
      segments.append(Data(pcm[start..<bestSplit]))
      start = bestSplit
    }
    return segments
  }

  private static func rmsEnergy(_ pcm: Data, range: Range<Int>) -> Double {
    pcm.withUnsafeBytes { bytes in
      let sampleStart = range.lowerBound / 2
      let sampleEnd = range.upperBound / 2
      guard sampleEnd > sampleStart else { return 0 }
      let samples = bytes.bindMemory(to: Int16.self)
      var sum = 0.0
      for i in sampleStart..<sampleEnd {
        let v = Double(samples[i]) / 32_768
        sum += v * v
      }
      return sqrt(sum / Double(sampleEnd - sampleStart))
    }
  }

  private static func recognizeSingleSession(
    _ key: String, _ resource: String,
    boostingTableID: String,
    correctTableID: String,
    _ context: SpeechContext,
    firstChunk: Data, iterator: inout AsyncStream<Data>.AsyncIterator,
    pacedBatch: Bool,
    preconnected: PreconnectedSpeechSession? = nil,
    onPartialText: (@Sendable (String) -> Void)?
  ) async throws -> String {
    let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
    let isAgentPlan = trimmedKey.lowercased().hasPrefix("ark-")
    let accuracyFirst =
      context.accuracyFirstOverride ?? UserDefaults.standard.bool(forKey: accuracyKey)
    let endpoint = accuracyFirst ? "bigmodel_nostream" : "bigmodel_async"
    let pathPrefix = isAgentPlan ? "plan/sauc" : "sauc"

    var byteCount = 0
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

    let config = try JSONSerialization.data(withJSONObject: [
      "user": ["uid": "VoxKey"],
      "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1]
        as [String: Any],
      "request": settings,
    ])
    var socket: URLSessionWebSocketTask?
    var receiver: Task<String, Error>?
    var uploadBuffer = Data()
    let packetBytes = 6_400
    defer {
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
        connection.resume()
      }
      socket = connection
      try await connection.send(.data(try frame(0x10, config)))
      receiver = Task { try await receiveTranscript(from: connection, onPartialText: onPartialText) }
      return connection
    }

    do {
      // 收到首包即立刻发起 WebSocket 握手与首帧发送，不再等到开口检测到人声才建连，
      // 让 DNS/TLS/WS 握手与用户开口并行完成。
      let connection = try await ensureConnected()

      var currentChunk: Data? = firstChunk
      while let chunk = currentChunk {
        try Task.checkCancellation()
        byteCount += chunk.count
        uploadBuffer.append(chunk)

        // 保留最多 200 ms 作为结束包，双向流式模式在录音时同步识别其余音频。
        let needsPacing = pacedBatch || uploadBuffer.count > packetBytes * 4
        while uploadBuffer.count > packetBytes {
          try Task.checkCancellation()
          let packet = Data(uploadBuffer.prefix(packetBytes))
          uploadBuffer.removeFirst(packetBytes)
          try await connection.send(.data(try frame(0x20, packet)))
          if needsPacing {
            // 批量重传时以约 16x 实时速度温和节流，避免瞬间突发几百帧触发网关断连（Socket is not connected）。
            try await Task.sleep(for: .milliseconds(12))
          }
        }
        currentChunk = await iterator.next()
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
      try await connection.send(.data(try frame(0x22, uploadBuffer)))
      let deadline = Task {
        try await Task.sleep(for: .seconds(15))
        connection.cancel(with: .goingAway, reason: nil)
      }
      defer { deadline.cancel() }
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

  private static func hasAudibleAudio(_ pcm: Data) -> Bool {
    pcm.withUnsafeBytes { bytes in
      let samples = bytes.bindMemory(to: Int16.self)
      return stride(from: 0, to: samples.count, by: 800).contains { start in
        let end = min(start + 800, samples.count)
        let sum = samples[start..<end].reduce(0.0) { sum, sample in
          let value = Double(sample) / 32_768
          return sum + value * value
        }
        return sqrt(sum / Double(end - start)) >= 0.0015
      }
    }
  }

  private static func receiveTranscript(
    from socket: URLSessionWebSocketTask,
    onPartialText: (@Sendable (String) -> Void)?
  ) async throws -> String {
    var transcript = ""
    while true {
      guard case .data(let data) = try await socket.receive() else {
        throw VoxError("识别响应格式异常")
      }
      let (last, text) = try parse(data)
      if !text.isEmpty {
        transcript = text
        if !last {
          onPartialText?(text)
        }
      }
      if last {
        guard !transcript.isEmpty else {
          throw VoxError("未检测到语音，请重试", retryable: false)
        }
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

  static func gzipCompress(_ data: Data) throws -> Data {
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

  static func gzipDecompress(_ data: Data) throws -> Data {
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

  static func parse(_ data: Data) throws -> (Bool, String) {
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
    return (data[1] & 2 != 0, result?["text"] as? String ?? "")
  }
}
