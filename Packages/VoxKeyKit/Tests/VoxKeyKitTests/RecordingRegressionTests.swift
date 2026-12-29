import Foundation
import Testing
import CryptoKit
@testable import VoxKeyKit

// 原音频仍按历史保留策略管理。只有本机清单记录 UUID 和校验值，测试输出不含原文。
@Suite("历史听写录音离线回放")
struct RecordingRegressionTests {
  private struct Sample: Decodable { let id: UUID; let sha256: String }
  private static var manifest: String? { ProcessInfo.processInfo.environment["VOXKEY_RECORDING_FIXTURES"] }

  @Test("按采集包长重组，剔除重叠前文后逐字节比对", .enabled(if: manifest != nil))
  func replay() async throws {
    let root = URL.applicationSupportDirectory.appending(path: "VoxKey/Recordings")
    let file = try #require(Self.manifest)
    let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: URL(filePath: file)))
    try #require(!samples.isEmpty)
    for (i, sample) in samples.enumerated() {
      let data = try Data(contentsOf: root.appending(path: sample.id.uuidString + ".wav"))
      try #require(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sample.sha256)
      try #require(data.count > 44 && data[36..<40] == Data("data".utf8))
      let pcm = Data(data.dropFirst(44))
      for packet in [3200, 4096] {
        let input = AsyncStream<Data>.makeStream()
        for start in stride(from: packet, to: pcm.count, by: packet) {
          input.continuation.yield(pcm.subdata(in: start..<min(start + packet, pcm.count)))
        }
        input.continuation.finish()
        var iterator = input.stream.makeAsyncIterator()
        let parts = AsyncStream<(Int, Data)>.makeStream()
        // 这里专测传输顺序。替身不伪造识别通过，分段正文和冲突裁决由独立用例覆盖。
        do {
          _ = try await DoubaoSpeechProviderAdapter.recognizeStream(
            firstChunk: Data(pcm.prefix(packet)), iterator: &iterator, adaptive: true, keepShortTail: true,
            verifyBoundary: { _ in throw SpeechReview.incomplete }, onPartial: nil
          ) { index, stream, watch, _ in
            var part = Data()
            for await buffer in stream { part.append(buffer) }
            parts.continuation.yield((index, Data(part.dropFirst(watch.prefixBytes))))
            return "录音分段"
          }
        } catch SpeechReview.boundary { /* 替身没有提供切点证据，预期拒绝合并。 */ }
        parts.continuation.finish()
        let items = await parts.stream.reduce(into: [(Int, Data)]()) { $0.append($1) }
        let result = items.sorted { $0.0 < $1.0 }.reduce(into: Data()) { $0.append($1.1) }
        // 云端对极短末段要求补零至 100 ms，原录音不包含这些填充字节。
        let padded = result.dropFirst(pcm.count)
        let intact = result.starts(with: pcm) && padded.count < 3200 && padded.allSatisfy { $0 == 0 }
        #expect(intact, "样本 \(i + 1)，分包 \(packet)")
      }
    }
    print("历史录音回放完成，共 \(samples.count) 条，每条 2 种分包")
  }
}
