import Foundation
import Testing
@testable import VoxKeyKit

@Suite("流式收尾和分段恢复")
struct SpeechRecoveryTests {
  @Test("按分段时长分档，有进展可延期但不超过 15 秒")
  func deadline() {
    let start = ContinuousClock.now
    for (bytes, seconds) in [(320_000, 4), (320_002, 5), (640_000, 5),
                             (640_002, 6), (1_120_000, 6), (1_120_002, 8)] {
      var budget = SpeechFinishWatch.Budget(bytes: bytes, now: start)
      #expect(budget.deadline == start + .seconds(seconds))
      budget.latest = start + .seconds(2)
      #expect(budget.deadline == start + .seconds(seconds + 2))
      budget.latest = start + .seconds(14)
      #expect(budget.deadline == start + .seconds(15))
    }
  }

  @Test("无进展时取消堵塞的连接，已结束的任务不受影响")
  func timeout() async throws {
    let watch = SpeechFinishWatch()
    let stopped = SpeechFinishWatch()
    let socket = URLSession.shared.webSocketTask(with: URL(string: "wss://example.invalid")!)
    // 不调用 resume，不发出网络请求。
    watch.attach(socket)
    watch.finish(bytes: 32_000)
    stopped.finish(bytes: 32_000)
    stopped.stop()
    try await Task.sleep(for: .milliseconds(4300))
    #expect(watch.timedOut)
    #expect(socket.state == .canceling || socket.state == .completed)
    #expect(!stopped.timedOut)
  }

  @Test("真实切段，保留首尾最终结果，仅重新发送失败的中段", arguments: [true, false])
  func missingMiddle(emptyResult: Bool) async throws {
    let first = Data(repeating: 1, count: 52 * 32_000)
    let middle = Data(repeating: 2, count: 52 * 32_000)
    let end = Data(repeating: 3, count: 32_000)
    var iterator = AsyncStream<Data> { stream in
      stream.yield(middle)
      stream.yield(end)
      stream.finish()
    }.makeAsyncIterator()
    do {
      _ = try await DoubaoSpeechProviderAdapter.recognizeStream(
        firstChunk: first, iterator: &iterator, adaptive: true, onPartial: nil
      ) { index, stream, _, partial in
        for await _ in stream {}
        if index == 1 {
          partial(SpeechPartialTranscript(interim: "不能上屏"))
          throw VoxError("模拟缺失", retryable: !emptyResult)
        }
        return index == 0 ? "首" : "尾"
      }
      Issue.record("存在缺失时不得直接上屏")
    } catch let plan as SpeechSegmentRecovery {
      #expect(plan.missingCount == 1)
      let result = try await plan.recover { data in
        #expect(data == middle)
        return "中"
      }
      #expect(result == "首中尾")
      await #expect(throws: VoxError.self) {
        try await plan.recover { _ in throw VoxError("补传失败") }
      }
      await #expect(throws: VoxError.self) {
        try await plan.recover { _ in " " }
      }
    }
  }

  @Test("切段后仅剩纯静音或空尾段", arguments: [0, 6400])
  func silence(bytes: Int) async throws {
    var iterator = AsyncStream<Data> { stream in
      if bytes > 0 { stream.yield(Data(count: bytes)) }
      stream.finish()
    }.makeAsyncIterator()
    let text = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: Data(repeating: 1, count: 52 * 32_000), iterator: &iterator,
      adaptive: true, onPartial: nil
    ) { index, stream, _, _ in
      for await _ in stream {}
      if index == 0 { return "正文" }
      throw VoxError("未检测到语音", retryable: false)
    }
    #expect(text == "正文")
  }

  @Test("切段后不足 100ms 的极短尾段不拖垮前面已识别的长录音")
  func shortTailSegmentIgnored() async throws {
    let tinyAudibleTail = Data(repeating: 2, count: 1_600)
    var iterator = AsyncStream<Data> { stream in
      stream.yield(tinyAudibleTail)
      stream.finish()
    }.makeAsyncIterator()
    let text = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: Data(repeating: 1, count: 52 * 32_000), iterator: &iterator,
      adaptive: true, onPartial: nil
    ) { index, stream, _, _ in
      for await _ in stream {}
      if index == 0 { return "长录音正文" }
      throw VoxError("录音时间太短，未检测到语音", retryable: false)
    }
    #expect(text == "长录音正文")
  }

  @Test("跨段拼接在英文/数字边界自动补空格，中文直接拼接")
  func joinSegmentsSpacing() {
    #expect(SpeechSegmentRecovery.joinSegments(["hello", "world"]) == "hello world")
    #expect(SpeechSegmentRecovery.joinSegments(["VoxKey", "2.0"]) == "VoxKey 2.0")
    #expect(SpeechSegmentRecovery.joinSegments(["第一段", "第二段"]) == "第一段第二段")
    #expect(SpeechSegmentRecovery.joinSegments(["测试", "Swift"]) == "测试Swift")
    #expect(SpeechSegmentRecovery.joinSegments(["v0.2.", "4"]) == "v0.2.4")
  }

  @Test("恢复时取消，禁止继续上传和返回拼接结果")
  func cancel() async {
    let plan = SpeechSegmentRecovery(parts: [.missing(Data([1])), .missing(Data([2]))])
    let task = Task {
      try await plan.recover { data in
        #expect(data == Data([1]))
        withUnsafeCurrentTask { $0?.cancel() }
        return "部分"
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test("13 秒录音无进展约 5 秒超时，有新进展则续等")
  func stalledRecording() async throws {
    let stalled = SpeechFinishWatch()
    let moving = SpeechFinishWatch()
    let start = ContinuousClock.now
    stalled.finish(bytes: 13 * 32_000)
    moving.finish(bytes: 13 * 32_000)
    defer { stalled.stop(); moving.stop() }
    try await Task.sleep(for: .seconds(3))
    moving.progress()
    #expect(!stalled.timedOut)
    while !stalled.timedOut && start.duration(to: .now) < .seconds(7) {
      try await Task.sleep(for: .milliseconds(20))
    }
    let elapsed = start.duration(to: .now)
    print("13s simulated stalled ASR: \(elapsed)")
    #expect(elapsed >= .seconds(5))
    #expect(stalled.timedOut)
    #expect(!moving.timedOut)
  }
}

@Suite("静音切段后的尾部杂音")
struct QuietTailTests {
  private func recovery(tail: Data, hardCut: Bool = false, networkFailure: Bool = false) async throws -> SpeechSegmentRecovery {
    let first = Data(repeating: 4, count: (hardCut ? 52 : 34) * 32_000)
    var iterator = AsyncStream<Data> { stream in
      if !hardCut { stream.yield(Data(count: 32_000)) }
      stream.yield(tail)
      stream.finish()
    }.makeAsyncIterator()
    do {
      _ = try await DoubaoSpeechProviderAdapter.recognizeStream(
        firstChunk: first, iterator: &iterator, adaptive: true, onPartial: nil
      ) { index, stream, _, _ in
        for await _ in stream {}
        if index == 0 { return "已定稿的正文" }
        if networkFailure { throw VoxError("连接失败") }
        throw VoxError.emptyTranscript
      }
      throw VoxError("未触发尾段复核")
    } catch let plan as SpeechSegmentRecovery { return plan }
  }

  @Test("短尾段再次为空时保留正文，补传有文字时保留尾字")
  func impulses() async throws {
    var tail = Data(count: 44_746)
    for (index, count) in [(39, 1), (105, 5), (115, 5)] {
      tail.replaceSubrange(index * 320..<(index+count) * 320, with: Data(repeating: 1, count: count * 320))
    }
    let plan = try await recovery(tail: tail)
    let result = try await plan.recover { _ in throw VoxError.emptyTranscript }
    #expect(result == "已定稿的正文")
    let withWord = try await plan.recover { _ in "好" }
    #expect(withWord == "已定稿的正文好")
    await #expect(throws: VoxError.self) {
      try await plan.recover { _ in throw VoxError("断网") }
    }
  }

  @Test("52 秒强制切段后不足 1.5 秒的短促杂音尾段，两次空识别时保留正文")
  func hardCutBriefQuietTail() async throws {
    let click = Data(repeating: 1, count: 640) + Data(count: 28_000)
    let plan = try await recovery(tail: click, hardCut: true)
    let result = try await plan.recover { _ in throw VoxError.emptyTranscript }
    #expect(result == "已定稿的正文")
  }

  @Test("强切超 1.5 秒尾段、首轮断网、持续短音都不能按静音尾段忽略")
  func guardrails() async throws {
    let click = Data(repeating: 1, count: 640) + Data(count: 16_000)
    let longHardCutTail = Data(repeating: 1, count: 640) + Data(count: 52_000)
    let word = Data(repeating: 2, count: 3_200) + Data(count: 12_800)
    for plan in try await [
      recovery(tail: longHardCutTail, hardCut: true),
      recovery(tail: click, networkFailure: true),
      recovery(tail: word),
      recovery(tail: word, hardCut: true),
    ] {
      await #expect(throws: VoxError.self) {
        try await plan.recover { _ in throw VoxError.emptyTranscript }
      }
    }
  }

  @Test("静音切段后短尾段首轮超时、补传确认无语音且无持续人声时保留前段正文")
  func silenceCutTimedOutQuietTailRecovered() async throws {
    let first = Data(repeating: 4, count: 34 * 32_000)
    // 1.7 秒静音尾段（含偶发按键杂音，非持续人声）
    var tail = Data(count: 54_442)
    tail.replaceSubrange(320..<960, with: Data(repeating: 1, count: 640))
    var iterator = AsyncStream<Data> { stream in
      stream.yield(Data(count: 32_000))
      stream.yield(tail)
      stream.finish()
    }.makeAsyncIterator()

    do {
      _ = try await DoubaoSpeechProviderAdapter.recognizeStream(
        firstChunk: first, iterator: &iterator, adaptive: true, onPartial: nil
      ) { index, stream, watch, _ in
        for await _ in stream {}
        if index == 0 { return "前35秒完整识别的正文" }
        // 模拟首轮尾段因握手抖动触发 SpeechFinishWatch 超时
        watch.finish(bytes: 0)
        try? await Task.sleep(for: .milliseconds(4200))
        throw VoxError("等待豆包识别结果超时")
      }
      Issue.record("Expected recovery plan")
    } catch let plan as SpeechSegmentRecovery {
      let recovered = try await plan.recover { _ in throw VoxError.emptyTranscript }
      #expect(recovered == "前35秒完整识别的正文")
    }
  }
}
