import AVFoundation
import Foundation
import OSLog
import zlib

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
  func recognize(service: SpeechService, words: [String], audio: AsyncStream<Data>) async throws
    -> String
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

  func recognize(
    service: SpeechService, words: [String], audio: AsyncStream<Data>
  ) async throws -> String {
    try await Self.recognize(service.apiKey, service.resourceID, words, audio)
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
    _ key: String, _ resource: String, _ words: [String], _ audio: AsyncStream<Data>
  ) async throws -> String {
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
          key, resource, words, firstChunk: fullAudio, iterator: &emptyIt, pacedBatch: true)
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
                key, resource, words, firstChunk: segment, iterator: &emptyIt, pacedBatch: true)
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
    func launchSegmentStream() -> (
      continuation: AsyncStream<Data>.Continuation, task: Task<String, Error>
    ) {
      let pipe = AsyncStream<Data>.makeStream()
      let task = Task<String, Error> {
        var segIt = pipe.stream.makeAsyncIterator()
        guard let first = await segIt.next() else {
          throw VoxError("未检测到语音", retryable: false)
        }
        return try await recognizeSingleSession(
          key, resource, words, firstChunk: first, iterator: &segIt, pacedBatch: false)
      }
      return (pipe.continuation, task)
    }

    var segmentTasks: [Task<String, Error>] = []
    var current = launchSegmentStream()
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
        current = launchSegmentStream()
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
    _ key: String, _ resource: String, _ words: [String],
    firstChunk: Data, iterator: inout AsyncStream<Data>.AsyncIterator,
    pacedBatch: Bool
  ) async throws -> String {
    let accuracyFirst = UserDefaults.standard.bool(forKey: accuracyKey)
    let endpoint = accuracyFirst ? "bigmodel_nostream" : "bigmodel_async"
    var byteCount = 0
    var settings: [String: Any] = [
      "model_name": "bigmodel", "enable_itn": true, "enable_punc": true, "result_type": "full",
    ]
    if !words.isEmpty {
      let context = try JSONSerialization.data(withJSONObject: [
        "hotwords": words.map { ["word": $0] }
      ])
      settings["corpus"] = ["context": String(decoding: context, as: UTF8.self)]
    }
    let config = try JSONSerialization.data(withJSONObject: [
      "user": ["uid": "VoxKey"],
      "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1]
        as [String: Any],
      "request": settings,
    ])
    let session = URLSession(configuration: .ephemeral)
    var socket: URLSessionWebSocketTask?
    var receiver: Task<String, Error>?
    var uploadBuffer = Data()
    let packetBytes = 6_400
    let preRollBytes = 32_000
    defer {
      receiver?.cancel()
      socket?.cancel(with: .normalClosure, reason: nil)
      session.invalidateAndCancel()
    }
    do {
      var currentChunk: Data? = firstChunk
      while let chunk = currentChunk {
        try Task.checkCancellation()
        byteCount += chunk.count
        uploadBuffer.append(chunk)

        if socket == nil {
          // 只裁剪开头的静音。重试时整段录音可能在同一个 chunk 中。
          guard hasAudibleAudio(chunk) else {
            if uploadBuffer.count > preRollBytes {
              uploadBuffer = Data(uploadBuffer.suffix(preRollBytes))
            }
            currentChunk = await iterator.next()
            continue
          }
          var request = URLRequest(
            url: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/\(endpoint)")!,
            timeoutInterval: 15)
          request.setValue(key, forHTTPHeaderField: "X-Api-Key")
          request.setValue(resource, forHTTPHeaderField: "X-Api-Resource-Id")
          for name in ["X-Api-Request-Id", "X-Api-Connect-Id"] {
            request.setValue(UUID().uuidString, forHTTPHeaderField: name)
          }
          request.setValue("-1", forHTTPHeaderField: "X-Api-Sequence")
          let connection = session.webSocketTask(with: request)
          socket = connection
          connection.resume()
          try await connection.send(.data(frame(0x10, config)))
          receiver = Task { try await receiveTranscript(from: connection) }
        }

        // 保留最多 200 ms 作为结束包，双向流式模式在录音时同步识别其余音频。
        if let socket {
          let needsPacing = pacedBatch || uploadBuffer.count > packetBytes * 4
          while uploadBuffer.count > packetBytes {
            try Task.checkCancellation()
            let packet = Data(uploadBuffer.prefix(packetBytes))
            uploadBuffer.removeFirst(packetBytes)
            try await socket.send(.data(frame(0x20, packet)))
            if needsPacing {
              // 批量重传时以约 16x 实时速度温和节流，避免瞬间突发几百帧触发网关断连（Socket is not connected）。
              try await Task.sleep(for: .milliseconds(12))
            }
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
      guard let socket, let receiver else {
        throw VoxError("未检测到语音", retryable: false)
      }

      try Task.checkCancellation()
      let tailStart = Date()
      try await socket.send(.data(frame(0x22, uploadBuffer)))
      let deadline = Task {
        try await Task.sleep(for: .seconds(15))
        socket.cancel(with: .goingAway, reason: nil)
      }
      defer { deadline.cancel() }
      let result = try await withTaskCancellationHandler {
        try await receiver.value
      } onCancel: {
        socket.cancel(with: .goingAway, reason: nil)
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

  private static func receiveTranscript(from socket: URLSessionWebSocketTask) async throws -> String
  {
    var transcript = ""
    while true {
      guard case .data(let data) = try await socket.receive() else {
        throw VoxError("识别响应格式异常")
      }
      let (last, text) = try parse(data)
      if !text.isEmpty { transcript = text }
      if last {
        guard !transcript.isEmpty else {
          throw VoxError("未检测到语音，请重试", retryable: false)
        }
        return transcript
      }
    }
  }

  private static func frame(_ type: UInt8, _ payload: Data) -> Data {
    var result = Data([0x11, type, type == 0x10 ? 0x10 : 0, 0])
    withUnsafeBytes(of: UInt32(payload.count).bigEndian) { result.append(contentsOf: $0) }
    result.append(payload)
    return result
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
      var stream = z_stream()
      guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
      else { throw invalid }
      defer { inflateEnd(&stream) }
      var output = Data(count: 2 * 1024 * 1024)
      let code = body.withUnsafeMutableBytes { source in
        output.withUnsafeMutableBytes { target in
          stream.next_in = source.bindMemory(to: UInt8.self).baseAddress
          stream.avail_in = UInt32(source.count)
          stream.next_out = target.bindMemory(to: UInt8.self).baseAddress
          stream.avail_out = UInt32(target.count)
          return inflate(&stream, Z_FINISH)
        }
      }
      guard code == Z_STREAM_END else { throw invalid }
      body = output.prefix(Int(stream.total_out))
    }
    let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let result = json?["result"] as? [String: Any]
    return (data[1] & 2 != 0, result?["text"] as? String ?? "")
  }
}
