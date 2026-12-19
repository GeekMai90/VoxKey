import AVFoundation
import Foundation
import zlib

struct VoxError: LocalizedError {
  let message: String
  init(_ text: String) { message = text }
  var errorDescription: String? { message }
}

enum SpeechConnectionValidator {
  static func validate(apiKey: String, resourceID: String) async throws -> String {
    let data = try sample()
    return try await recognize(
      apiKey, resourceID, [],
      AsyncStream {
        $0.yield(data)
        $0.finish()
      })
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

  static func recognize(
    _ key: String, _ resource: String, _ words: [String], _ audio: AsyncStream<Data>
  ) async throws -> String {
    var request = URLRequest(
      url: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_nostream")!,
      timeoutInterval: 15)
    request.setValue(key, forHTTPHeaderField: "X-Api-Key")
    request.setValue(resource, forHTTPHeaderField: "X-Api-Resource-Id")
    for name in ["X-Api-Request-Id", "X-Api-Connect-Id"] {
      request.setValue(UUID().uuidString, forHTTPHeaderField: name)
    }
    request.setValue("-1", forHTTPHeaderField: "X-Api-Sequence")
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
    let socket = session.webSocketTask(with: request)
    socket.resume()
    defer {
      socket.cancel(with: .normalClosure, reason: nil)
      session.invalidateAndCancel()
    }
    do {
      return try await withTaskCancellationHandler {
        try await socket.send(.data(frame(0x10, config)))
        // 留下最后一个音频包，用结束标记提交，避免空尾包。
        var pending = Data()
        for await chunk in audio {
          try Task.checkCancellation()
          pending.append(chunk)
          while pending.count > 6400 {
            try await socket.send(.data(frame(0x20, pending.prefix(6400))))
            pending.removeFirst(6400)
          }
        }
        try Task.checkCancellation()
        guard !pending.isEmpty else { throw VoxError("没有收到音频，请检查麦克风") }
        try await socket.send(.data(frame(0x22, pending)))
        let deadline = Task {
          try await Task.sleep(for: .seconds(15))
          socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        var transcript = ""
        while true {
          guard case .data(let data) = try await socket.receive() else {
            throw VoxError("识别响应格式异常")
          }
          let (last, text) = try parse(data)
          if !text.isEmpty { transcript = text }
          if last {
            guard !transcript.isEmpty else { throw VoxError("没有识别到语音，请重试") }
            return transcript
          }
        }
      } onCancel: {
        socket.cancel(with: .goingAway, reason: nil)
      }
    } catch let error as VoxError { throw error } catch {
      let status = (socket.response as? HTTPURLResponse)?.statusCode ?? 0
      switch status {
      case 401, 403: throw VoxError("豆包鉴权失败，请检查密钥和资源权限（\(status)）")
      case 429: throw VoxError("豆包请求过多，请稍后重试")
      default:
        throw VoxError("豆包连接失败，请检查网络、密钥和资源 ID（\(status > 101 ? status : (error as NSError).code)）")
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
    if data[1] >> 4 == 15 { throw VoxError("豆包返回错误 \(try number())，请检查服务权限、余量和音频") }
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
