import AVFoundation
import Foundation

/// 与具体引擎无关的通用语音音频工具：WAV 编解码、跨采样率重采样、样音加载与静音分段。
public enum SpeechAudio {
  public static let defaultSampleRate: Double = 16_000
  private static let maxWAVBytes = 64_000_000

  public static func pcmFormat(sampleRate: Double) -> AVAudioFormat {
    AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: sampleRate,
      channels: 1,
      interleaved: true
    )!
  }

  /// 加载指定 Bundle 中的验证样音 `Probe.wav`，并按目标引擎采样率输出 Int16 单声道 PCM。
  public static func loadProbePCM(
    sampleRate: Double = defaultSampleRate,
    bundle: Bundle = .main
  ) throws -> Data {
    guard let url = bundle.url(forResource: "Probe", withExtension: "wav") else {
      throw VoxError("缺少验证音频")
    }
    return try readWAV(url, targetSampleRate: sampleRate)
  }

  /// 将 Int16 单声道 PCM 编码为标准 WAV 数据（写入真实采样率与字节率）。
  public static func encodeWAV(pcm: Data, sampleRate: Double = defaultSampleRate) -> Data {
    let rate = UInt32(max(8_000, Int(sampleRate.rounded())))
    let byteRate = rate * 2
    var data = Data("RIFF".utf8)
    func append<T: FixedWidthInteger>(_ number: T) {
      withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
    }
    append(UInt32(36 + pcm.count))
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))  // PCM
    append(UInt16(1))  // mono
    append(rate)
    append(byteRate)
    append(UInt16(2))  // block align
    append(UInt16(16))  // bits per sample
    data.append(contentsOf: "data".utf8)
    append(UInt32(pcm.count))
    data.append(pcm)
    return data
  }

  /// 读取任意采样率的本地 WAV 文件，并自动重采样为目标采样率的 Int16 单声道 PCM。
  public static func readWAV(_ url: URL, targetSampleRate: Double = defaultSampleRate) throws
    -> Data
  {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    if let size = attributes[.size] as? Int, size > maxWAVBytes {
      throw VoxError("录音文件过大，无法重新转写")
    }

    let file: AVAudioFile
    do {
      file = try AVAudioFile(forReading: url)
    } catch {
      throw VoxError("录音文件无效")
    }

    let frameCount = AVAudioFrameCount(file.length)
    guard frameCount > 0 else {
      throw VoxError("录音文件为空")
    }

    let fileFormat = file.processingFormat
    guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: frameCount)
    else {
      throw VoxError("无法读取录音文件")
    }
    try file.read(into: sourceBuffer)

    let targetFormat = pcmFormat(sampleRate: targetSampleRate)
    if fileFormat.commonFormat == .pcmFormatInt16,
      fileFormat.channelCount == 1,
      abs(fileFormat.sampleRate - targetSampleRate) < 1.0,
      let channelData = sourceBuffer.int16ChannelData
    {
      return Data(
        bytes: channelData[0],
        count: Int(sourceBuffer.frameLength) * MemoryLayout<Int16>.size
      )
    }

    guard let converter = AVAudioConverter(from: fileFormat, to: targetFormat) else {
      throw VoxError("无法初始化音频采样转换器")
    }
    converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

    let ratio = targetSampleRate / max(1, fileFormat.sampleRate)
    let targetCapacity = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64
    guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: targetCapacity)
    else {
      throw VoxError("无法分配音频转换缓冲区")
    }

    final class SingleBufferFeeder: @unchecked Sendable {
      private var buffer: AVAudioPCMBuffer?
      init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
      func next() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
      }
    }

    let feeder = SingleBufferFeeder(sourceBuffer)
    var convertError: NSError?
    let status = converter.convert(to: converted, error: &convertError) { _, outStatus in
      guard let nextBuffer = feeder.next() else {
        outStatus.pointee = .endOfStream
        return nil
      }
      outStatus.pointee = .haveData
      return nextBuffer
    }
    guard status != .error, convertError == nil, converted.frameLength > 0,
      let channelData = converted.int16ChannelData
    else {
      throw VoxError("音频采样率转换失败")
    }
    return Data(
      bytes: channelData[0],
      count: Int(converted.frameLength) * MemoryLayout<Int16>.size
    )
  }

  /// 按最大字节数切分 Int16 单声道 PCM，优先在每段末尾 6 秒窗口内寻找最安静的 200ms 停顿点切分。
  public static func splitAtSilence(
    _ pcm: Data,
    sampleRate: Double = defaultSampleRate,
    maxSegmentBytes: Int
  ) -> [Data] {
    let alignedTotal = pcm.count - (pcm.count % 2)
    guard alignedTotal > maxSegmentBytes else {
      return [Data(pcm.prefix(alignedTotal))]
    }
    let bytesPerSecond = max(2, Int(sampleRate) * MemoryLayout<Int16>.size)
    let windowBytes = 6 * bytesPerSecond
    let stepBytes = max(2, (Int(sampleRate * 0.2) * MemoryLayout<Int16>.size) & ~1)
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

  public static func hasAudibleAudio(_ pcm: Data, sampleRate: Double = defaultSampleRate) -> Bool {
    let windowSamples = max(1, Int(sampleRate * 0.05))
    return pcm.withUnsafeBytes { bytes in
      let samples = bytes.bindMemory(to: Int16.self)
      return stride(from: 0, to: samples.count, by: windowSamples).contains { start in
        let end = min(start + windowSamples, samples.count)
        let sum = samples[start..<end].reduce(0.0) { sum, sample in
          let value = Double(sample) / 32_768
          return sum + value * value
        }
        return sqrt(sum / Double(end - start)) >= 0.0015
      }
    }
  }

  public static func rmsEnergy(_ pcm: Data, range: Range<Int>) -> Double {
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
}
