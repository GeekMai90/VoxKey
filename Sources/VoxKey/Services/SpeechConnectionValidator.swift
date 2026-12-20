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

  private static func recognize(
    _ key: String, _ resource: String, _ words: [String], _ audio: AsyncStream<Data>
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
      for await chunk in audio {
        try Task.checkCancellation()
        byteCount += chunk.count
        uploadBuffer.append(chunk)

        if socket == nil {
          // 只裁剪开头的静音。重试时整段录音可能在同一个 chunk 中。
          guard hasAudibleAudio(chunk) else {
            if uploadBuffer.count > preRollBytes {
              uploadBuffer = Data(uploadBuffer.suffix(preRollBytes))
            }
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
          while uploadBuffer.count > packetBytes {
            try Task.checkCancellation()
            let packet = Data(uploadBuffer.prefix(packetBytes))
            uploadBuffer.removeFirst(packetBytes)
            try await socket.send(.data(frame(0x20, packet)))
          }
        }
      }

      if !byteCount.isMultiple(of: 2) {
        byteCount -= 1
        if !uploadBuffer.isEmpty { uploadBuffer.removeLast() }
      }
      guard byteCount >= 3_200 else {
        throw VoxError("录音时间太短，没有录到可识别的语音", retryable: false)
      }
      guard let socket, let receiver else {
        throw VoxError("没有录到声音，请说话后再结束", retryable: false)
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
        throw VoxError("\(error.message)（火山引擎日志 ID：\(logID)）", retryable: error.retryable)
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
          throw VoxError("没有识别到语音，请重试", retryable: false)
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
