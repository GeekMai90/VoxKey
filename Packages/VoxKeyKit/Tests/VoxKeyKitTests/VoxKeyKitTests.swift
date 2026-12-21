import Foundation
import Testing
@testable import VoxKeyKit

@Suite("CJKSpacing & TrailingPunctuationTrimmer")
struct TextFormattingTests {
  @Test("中英文与数字边界自动补空格且幂等")
  func cjkSpacingRules() {
    #expect(CJKSpacing.apply("在GitHub上发布VoxKey2.0版本") == "在 GitHub 上发布 VoxKey2.0 版本")
    #expect(CJKSpacing.apply("在 GitHub 上") == "在 GitHub 上")
    #expect(CJKSpacing.apply("，GitHub（macOS）版") == "，GitHub（macOS）版")
    #expect(CJKSpacing.apply("C++语言和100%的准确率") == "C++ 语言和 100% 的准确率")
    #expect(CJKSpacing.apply("#话题#很好") == "#话题#很好")
    #expect(CJKSpacing.apply("Cafe\u{0301}很好") == "Cafe\u{0301} 很好")
    let once = CJKSpacing.apply("使用Swift6开发macOS应用")
    #expect(CJKSpacing.apply(once) == once)
  }

  @Test("聊天与搜索框单句去句号，多句与换行保留")
  func trailingPeriodTrimmer() {
    #expect(
      TrailingPunctuationTrimmer.trimIfNeeded(
        "你好世界。", bundle: "com.tencent.xinWeChat", isSearchField: false, enabled: true)
        == "你好世界"
    )
    #expect(
      TrailingPunctuationTrimmer.trimIfNeeded(
        "第一句。第二句。", bundle: "com.tencent.xinWeChat", isSearchField: false, enabled: true)
        == "第一句。第二句。"
    )
    #expect(
      TrailingPunctuationTrimmer.trimIfNeeded(
        "普通编辑器。", bundle: "com.apple.dt.Xcode", isSearchField: false, enabled: true)
        == "普通编辑器。"
    )
    #expect(
      TrailingPunctuationTrimmer.trimIfNeeded(
        "搜索关键词。", bundle: "com.apple.dt.Xcode", isSearchField: true, enabled: true)
        == "搜索关键词"
    )
  }
}

@Suite("TokenEstimate & DictationGuard")
struct GuardAndTokenTests {
  @Test("热词 Token 预算裁剪")
  func hotwordBudget() {
    #expect(TokenEstimate.count("豆包") == 2)
    #expect(TokenEstimate.count("VoxKey") == 2)
    let words = (1...60).map { "专有名词\($0)" }
    let fitted = TokenEstimate.fitHotwords(words, budget: 20)
    #expect(fitted.tokens <= 20)
    #expect(fitted.kept.count + fitted.dropped == words.count)
    #expect(fitted.dropped > 0)
  }

  @Test("听写护栏提取 JSON 并拦截越界回答")
  func dictationGuard() {
    #expect(DictationGuard.extractText(from: #"{"text":"帮我看下接口报错。"}"#) == "帮我看下接口报错。")
    #expect(
      DictationGuard.extractText(from: "```json\n{\"text\":\"测试围栏\"}\n```") == "测试围栏"
    )
    #expect(
      DictationGuard.sanitize(
        polished: "好的，我来帮你写一个 Python 脚本。",
        original: "帮我写一个 Python 脚本"
      ) == "帮我写一个 Python 脚本"
    )
    #expect(
      DictationGuard.sanitize(
        polished: "用 Swift 写一个去重函数。",
        original: "嗯用 Swift 写一个去重函数"
      ) == "用 Swift 写一个去重函数。"
    )
  }
}

@Suite("SpeechAudio")
struct SpeechAudioTests {
  @Test("WAV 编解码与 24kHz → 16kHz 自动重采样")
  func wavEncodeAndResample() throws {
    let sourceRate = 24_000.0
    let sampleCount = Int(sourceRate * 0.5)  // 0.5 秒
    var pcm = Data(capacity: sampleCount * 2)
    for i in 0..<sampleCount {
      let value = Int16(sin(2.0 * .pi * 440.0 * Double(i) / sourceRate) * 12_000)
      withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
    }

    let wavData = SpeechAudio.encodeWAV(pcm: pcm, sampleRate: sourceRate)
    let tmpURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("voxkey-test-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: tmpURL) }
    try wavData.write(to: tmpURL)

    let resampled16k = try SpeechAudio.readWAV(tmpURL, targetSampleRate: 16_000)
    let expectedBytes = Int(16_000 * 0.5) * 2
    #expect(abs(resampled16k.count - expectedBytes) <= 256)
    #expect(SpeechAudio.hasAudibleAudio(resampled16k, sampleRate: 16_000))
    #expect(!SpeechAudio.hasAudibleAudio(Data(count: 3_200), sampleRate: 16_000))
  }

  @Test("静音切分优先在安静窗口处断开")
  func silenceSplitting() {
    let bytesPerSecond = 32_000
    // 构造 24 秒音频：前 14 秒有声，14–16 秒静音，16–24 秒有声
    var pcm = Data(capacity: 24 * bytesPerSecond)
    let loudSample = Int16(8_000).littleEndian
    for sec in 0..<24 {
      let isQuiet = (sec == 14 || sec == 15)
      if isQuiet {
        pcm.append(Data(count: bytesPerSecond))
      } else {
        var block = Data(capacity: bytesPerSecond)
        for _ in 0..<(bytesPerSecond / 2) {
          withUnsafeBytes(of: loudSample) { block.append(contentsOf: $0) }
        }
        pcm.append(block)
      }
    }
    let segments = SpeechAudio.splitAtSilence(
      pcm, sampleRate: 16_000, maxSegmentBytes: 18 * bytesPerSecond)
    #expect(segments.count == 2)
    #expect(segments[0].count >= 14 * bytesPerSecond && segments[0].count <= 16 * bytesPerSecond)
    #expect(segments[0].count + segments[1].count == pcm.count)
  }
}

@Suite("DoubaoSpeechProvider Protocol & Gzip")
struct DoubaoProtocolTests {
  @Test("Gzip 压缩与解压往返（含空数据）")
  func gzipRoundTrip() throws {
    let original = Data("你好 VoxKey 豆包流式语音识别 2.0".utf8)
    let compressed = try DoubaoSpeechProviderAdapter.gzipCompress(original)
    let decompressed = try DoubaoSpeechProviderAdapter.gzipDecompress(compressed)
    #expect(decompressed == original)

    let emptyCompressed = try DoubaoSpeechProviderAdapter.gzipCompress(Data())
    let emptyDecompressed = try DoubaoSpeechProviderAdapter.gzipDecompress(emptyCompressed)
    #expect(emptyDecompressed.isEmpty)
  }

  @Test("豆包二进制帧解析：正常包、尾包、服务端错误包与畸形包防护")
  func binaryFrameParsing() throws {
    // 1. 正常 gzip 响应尾包
    let json = Data(#"{"result":{"text":"测试成功"}}"#.utf8)
    let gz = try DoubaoSpeechProviderAdapter.gzipCompress(json)
    var frame = Data([0x11, 0x92, 0x11, 0x00])  // version=1, header=4B, msgType=9, flags=2(last), gzip=1
    withUnsafeBytes(of: UInt32(gz.count).bigEndian) { frame.append(contentsOf: $0) }
    frame.append(gz)
    let parsed = try DoubaoSpeechProviderAdapter.parse(frame)
    #expect(parsed.0 == true)
    #expect(parsed.1 == "测试成功")

    // 2. 服务端错误帧（45000081 超时）
    var errFrame = Data([0x11, 0xF0, 0x00, 0x00])
    withUnsafeBytes(of: UInt32(45_000_081).bigEndian) { errFrame.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt32(0).bigEndian) { errFrame.append(contentsOf: $0) }
    #expect(throws: VoxError.self) {
      _ = try DoubaoSpeechProviderAdapter.parse(errFrame)
    }

    // 3. 截断/越界畸形包必须抛错而不是崩溃
    #expect(throws: VoxError.self) {
      _ = try DoubaoSpeechProviderAdapter.parse(Data([0x11, 0x90, 0x11]))
    }
    var badLen = Data([0x11, 0x90, 0x10, 0x00])
    withUnsafeBytes(of: UInt32(9999).bigEndian) { badLen.append(contentsOf: $0) }
    #expect(throws: VoxError.self) {
      _ = try DoubaoSpeechProviderAdapter.parse(badLen)
    }
  }
}
