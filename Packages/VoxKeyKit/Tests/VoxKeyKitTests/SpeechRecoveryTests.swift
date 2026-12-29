import Foundation
import Testing
@testable import VoxKeyKit

@Suite("流式收尾和分段恢复")
struct SpeechRecoveryTests {
  @Test("长听写仅提前润色使用前段终稿，预览和最终识别各自保持原有内容")
  func polishPrefix() async throws {
    let updates = AsyncStream<SpeechPartialTranscript>.makeStream()
    let body = Data(repeating: 8, count: 52 * 32000)
    let tail = Data(repeating: 3, count: 2 * 32000)
    var it = AsyncStream<Data> { $0.yield(tail); $0.finish() }.makeAsyncIterator()
    let result = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: body, iterator: &it, adaptive: true, keepShortTail: true,
      onPartial: { updates.continuation.yield($0) }
    ) { index, stream, _, partial in
      for await _ in stream {}
      if index == 0 {
        partial(.init(interim: "旧字幕"))
        return "前段终稿。"
      }
      // 模拟第二段持续送来字幕，等待第一段任务交还终稿。
      for _ in 0..<15 {
        partial(.init(interim: "后段"))
        try await Task.sleep(for: .milliseconds(10))
      }
      return "后段最终文字。"
    }
    updates.continuation.finish()
    var sawFinalPrefix = false
    for await update in updates.stream where update.polishText == "前段终稿。后段" {
      #expect(update.fullText == "旧字幕后段")
      sawFinalPrefix = true
    }
    #expect(sawFinalPrefix)
    #expect(result == "前段终稿。后段最终文字。")
  }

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

@Suite("实时听写异常恢复")
struct SpeechStreamRaceTests {
  private static let prefix = Data(repeating: 7, count: 48_000)
  private static let tail = Data(repeating: 19, count: 3_202)

  @Test("准备分段耗时不计入上传阻塞，首包过大也不能抢占备用名额")
  func delayedFirstPacket() {
    let watch = SpeechFinishWatch()
    let first = ContinuousClock.now + .seconds(5)
    #expect(!watch.stalled(bytes: 52 * 32_000, now: first))
    #expect(!watch.stalled(bytes: 52 * 32_000, now: first + .milliseconds(799)))
    #expect(watch.stalled(bytes: 52 * 32_000, now: first + .milliseconds(800)))
  }

  @Test("首包上传先于积压检查时，首次响应的等待时间也从音频开始算")
  func delayedFirstUpload() {
    let watch = SpeechFinishWatch()
    let first = ContinuousClock.now + .seconds(5)
    #expect(!watch.stalled(bytes: 0))
    watch.uploaded(80_000, now: first)
    #expect(!watch.stalled(bytes: 80_000, now: first + .milliseconds(2499)))
    #expect(watch.stalled(bytes: 80_000, now: first + .milliseconds(2500)))
    watch.responded(now: first + .seconds(3))
    #expect(!watch.stalled(bytes: 80_000, now: first + .seconds(4)))
  }

  @Test("发送积压和阻塞必须同时成立，提前终帧不得接收")
  func thresholds() {
    let watch = SpeechFinishWatch()
    watch.protect()
    #expect(watch.prematureFinal)
    watch.uploaded(6400)
    #expect(!watch.stalled(bytes: 54_400))
    let later = ContinuousClock.now + .seconds(1)
    #expect(!watch.stalled(bytes: 54_398, now: later))
    #expect(watch.stalled(bytes: 54_400, now: later))
    watch.uploaded(80_000)
    #expect(watch.stalled(bytes: 86_400, now: later + .seconds(2)))
    watch.sendingTail()
    #expect(!watch.prematureFinal)
    watch.responded()
    #expect(!watch.shouldRecover(sealedAt: .now))
    #expect(!watch.stalled(bytes: 86_400, now: later + .seconds(2)))
  }

  @Test("主连接正常时不重传，静音也不启动备用")
  func healthy() async throws {
    let watch = SpeechFinishWatch()
    let text = try await SpeechStreamRace.recognize(
      AsyncStream { $0.yield(Self.prefix); $0.finish() }, primary: watch
    ) { input, _, backup in
      #expect(!backup)
      for await _ in input {}
      return "完整原文"
    }
    #expect(text == "完整原文")
    #expect(!watch.backupStarted)
    let quiet = SpeechFinishWatch()
    _ = try await SpeechStreamRace.recognize(
      AsyncStream { $0.yield(Data(count: 48_000)); $0.finish() }, primary: quiet
    ) { input, _, _ in
      for await _ in input {}
      try await Task.sleep(for: .milliseconds(1650))
      return "原连接"
    }
    #expect(!quiet.backupStarted)
  }

  @Test("录音中积压后备用流从头追赶，继续完整接收最后一个不满包的尾音")
  func catchUp() async throws {
    let watch = SpeechFinishWatch()
    let pipe = AsyncStream<Data>.makeStream()
    pipe.continuation.yield(Self.prefix.prefix(32_000))
    let text = try await SpeechStreamRace.recognize(pipe.stream, primary: watch) { input, _, backup in
      var audio = Data()
      for await chunk in input {
        let first = audio.isEmpty
        audio.append(chunk)
        guard !backup && first else { continue }
        try await Task.sleep(for: .milliseconds(950))
        pipe.continuation.yield(Self.prefix.suffix(16_000))
        try await Task.sleep(for: .milliseconds(100))
        pipe.continuation.yield(Self.tail)
        pipe.continuation.finish()
      }
      // 收尾超时也能启动备用，必须在主流结束时就确认已由上传积压触发。
      if !backup { #expect(watch.backupStarted) }
      #expect(audio == Self.prefix + Self.tail)
      if !backup { try await Task.sleep(for: .seconds(3)) }
      return backup ? "完整结果含尾音" : "主连接"
    }
    #expect(text == "完整结果含尾音")
    #expect(watch.backupStarted)
  }

  @Test("收尾停滞时启动备用，空结果不能抢先覆盖有效结果", arguments: [true, false])
  func slowFinish(emptyBackup: Bool) async throws {
    let watch = SpeechFinishWatch()
    let trace = SpeechDiagnostics()
    let text = try await SpeechDiagnostics.$current.withValue(trace) {
      try await SpeechStreamRace.recognize(
        AsyncStream { $0.yield(Self.tail); $0.finish() }, primary: watch
      ) { input, _, backup in
      var audio = Data()
      for await chunk in input { audio.append(chunk) }
      #expect(audio == Self.tail)
      if backup { return emptyBackup ? "  " : "备用完整终帧" }
      try await Task.sleep(for: .milliseconds(1800))
      return "原完整终帧"
      }
    }
    #expect(trace.metrics.backupStarts == 1)
    #expect(trace.metrics.backupWins == (emptyBackup ? 0 : 1))
    #expect(trace.metrics.backupFailures == (emptyBackup ? 1 : 0))
    #expect(trace.metrics.bothFailed == 0)
    #expect(watch.backupStarted)
    #expect(text == (emptyBackup ? "原完整终帧" : "备用完整终帧"))
  }

  @Test("未结束时的提前结果和取消都不能上屏", arguments: [true, false])
  func abort(cancel: Bool) async {
    let pipe = AsyncStream<Data>.makeStream()
    let task = Task {
      try await SpeechStreamRace.recognize(pipe.stream, primary: SpeechFinishWatch()) { _, _, _ in
        if cancel { try await Task.sleep(for: .seconds(5)) }
        return "截断文字"
      }
    }
    if cancel { task.cancel() }
    defer { pipe.continuation.finish() }
    do {
      _ = try await task.value
      Issue.record("不应返回截断文字")
    } catch {
      if cancel { #expect(error is CancellationError) }
      else { #expect(error is VoxError) }
    }
  }

  @Test("双路失败只发起一次备用请求，不接受临时文字")
  func bothFailed() async {
    let watch = SpeechFinishWatch()
    let trace = SpeechDiagnostics()
    do {
      _ = try await SpeechDiagnostics.$current.withValue(trace) {
        try await SpeechStreamRace.recognize(
        AsyncStream { $0.yield(Self.tail); $0.finish() }, primary: watch
      ) { input, _, backup in
        for await _ in input {}
        if backup { throw VoxError("备用连接中断") }
        try await Task.sleep(for: .milliseconds(1800))
        throw VoxError("原连接中断")
      }
      }
      Issue.record("双路失败必须抛错")
    } catch {
      #expect(trace.metrics.bothFailed == 1 && trace.metrics.backupFailures == 1)
      #expect(watch.backupStarted)
      #expect(error is VoxError)
    }
  }
}

@Suite("实时听写自然切段的短尾音")
struct ShortTailTests {
  @Test("短尾音合回原段，超过窗口则按原切点分段，字节顺序不变",
        arguments: [0, 1600, 16160, 25598, 25600, 48000, 54442, 57598, 57600, 70398, 70400, 80000])
  func tail(size: Int) async throws {
    let body = Data(repeating: 5, count: 34 * 32000)
    let gap = Data(count: 32000)
    let tail = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 / 13) })
    let stream = AsyncStream<Data> { pipe in
      pipe.yield(gap)
      for start in stride(from: 0, to: size, by: 3100) {
        pipe.yield(tail.subdata(in: start..<min(start + 3100, size)))
      }
      pipe.finish()
    }
    var it = stream.makeAsyncIterator()
    let merged = size < 57600
    let result = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: body, iterator: &it, adaptive: true, keepShortTail: true, onPartial: nil
    ) { index, input, _, _ in
      var received = Data()
      for await chunk in input { received.append(chunk) }
      let expected = index == 0 ? body + gap + (merged ? tail : Data()) : tail
      #expect(received == expected)
      return index == 0 ? (merged ? "正文尾字" : "正文") : "尾字"
    }
    #expect(result == "正文尾字")
  }

  @Test("继续说话时保留 52 秒硬切，尾段失败仅补传缺失音频")
  func hardCut() async throws {
    let tail = Data(repeating: 4, count: 16160)
    var it = AsyncStream<Data> { $0.yield(tail); $0.finish() }.makeAsyncIterator()
    do {
      _ = try await DoubaoSpeechProviderAdapter.recognizeStream(
        firstChunk: Data(repeating: 1, count: 52 * 32000), iterator: &it,
        adaptive: true, keepShortTail: true, onPartial: nil
      ) { index, input, _, _ in
        for await _ in input {}
        if index == 1 { throw VoxError("断开") }
        return "正文"
      }
      Issue.record("缺段时不能直接上屏")
    } catch let plan as SpeechSegmentRecovery {
      let result = try await plan.recover { data in
        #expect(data == tail)
        return "尾字"
      }
      #expect(result == "正文尾字")
    }
  }
}

@Suite("听写并行补救预算")
struct RecoveryBudgetTests {
  @Test("最近握手和上传按当前包数折算，单次异常值不污染中位数，五分钟后重置")
  func replayEstimate() {
    let timing = BackupTiming()
    let t = ContinuousClock.now
    #expect(timing.estimate(handshakeMS: 240, uploadMS: 1040, packets: 260, now: t) == 1280)
    #expect(timing.estimate(handshakeMS: 260, uploadMS: 40, packets: 10, now: t) == 290)
    #expect(timing.estimate(handshakeMS: 5000, uploadMS: 500, packets: 10, now: t) == 300)
    #expect(timing.estimate(handshakeMS: 90, uploadMS: 40, packets: 10, now: t + .seconds(301)) == 130)
  }

  @Test("中间段等待正常终帧，尾段优先；无响应与尾包堵塞仍快速补救")
  func rollingBudget() {
    let t = ContinuousClock.now
    let watch = SpeechFinishWatch()
    watch.finish(bytes: 1_666_782, rolling: true)
    defer { watch.stop() }
    #expect(watch.shouldRecover(sealedAt: t, now: t + .milliseconds(1200)))
    watch.responded(now: t)
    #expect(watch.shouldRecover(sealedAt: t, now: t + .milliseconds(1200)))
    watch.sentTail(replayMS: 1500, now: t)
    #expect(watch.recoveryWindow.rolling)
    #expect(!watch.shouldRecover(sealedAt: t, now: t + .milliseconds(3190)))
    #expect(watch.shouldRecover(sealedAt: t, now: t + .milliseconds(4400)))
    watch.responded(confirmed: true, now: t + .milliseconds(4390))
    #expect(!watch.shouldRecover(sealedAt: t, now: t + .milliseconds(4400)))
    #expect(watch.shouldRecover(sealedAt: t, now: t + .milliseconds(4800)))
    watch.prioritizeAtStop()
    #expect(!watch.recoveryWindow.rolling)
    #expect(watch.recoveryWindow.earliestMS == 2200)
    #expect(watch.recoveryWindow.limitMS == 2600)
  }

  @Test("最后一段按回放成本分档，进展与重复字幕都不能无限延后")
  func lastBudget() {
    for (cost, start) in [(200, 1200), (800, 1600), (5500, 2200)] {
      let t = ContinuousClock.now
      let w = SpeechFinishWatch()
      w.responded(now: t)
      w.sentTail(replayMS: cost, now: t)
      #expect(!w.shouldRecover(sealedAt: t, now: t + .milliseconds(start - 1)))
      w.responded(now: t + .milliseconds(start - 1))
      #expect(w.shouldRecover(sealedAt: t, now: t + .milliseconds(start)))
      w.responded(confirmed: true, now: t + .milliseconds(2590))
      #expect(w.shouldRecover(sealedAt: t, now: t + .milliseconds(2600)))
    }
  }

  @Test("中间段正常慢收尾不抢备用，最后一段断开仍可从头恢复")
  func spareForLast() async throws {
    let slot = SpeechBackupSlot()
    let body = Data(repeating: 4, count: 52 * 32000)
    let tail = Data(repeating: 7, count: 10 * 32000)
    var it = AsyncStream<Data> { $0.yield(tail); $0.finish() }.makeAsyncIterator()
    let text = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: body, iterator: &it, adaptive: true, keepShortTail: true, onPartial: nil
    ) { index, input, watch, _ in
      try await SpeechStreamRace.recognize(input, primary: watch, slot: slot, index: index) {
        audio, monitor, backup in
        var data = Data()
        for await packet in audio { data.append(packet) }
        #expect(data == (index == 0 ? body : tail))
        monitor.responded()
        monitor.sentTail(replayMS: 1500)
        if index == 0 {
          #expect(!backup && monitor.recoveryWindow.rolling)
          try await Task.sleep(for: .milliseconds(1900))
          return "正文"
        }
        if !backup {
          try await Task.sleep(for: .milliseconds(1650))
          throw VoxError("最后一段断开")
        }
        return "完整尾句"
      }
    }
    #expect(text == "正文完整尾句")
    #expect(!slot.available)
  }

  @Test("主连接确实停滞时，中间段也有明确的备用上限")
  func rollingTimeout() async throws {
    let w = SpeechFinishWatch()
    w.finish(bytes: 52 * 32000, rolling: true)
    let data = Data(repeating: 8, count: 52 * 32000)
    let value = try await SpeechStreamRace.recognize(
      AsyncStream { $0.yield(data); $0.finish() }, primary: w
    ) { stream, watch, backup in
      var bytes = Data()
      for await chunk in stream { bytes.append(chunk) }
      #expect(bytes == data)
      if backup { return "备用完整" }
      watch.responded()
      watch.sentTail(replayMS: 1250)
      try await Task.sleep(for: .seconds(7))
      return "过慢"
    }
    #expect(value == "备用完整")
  }

  @Test("重复响应不延期，识别进展短暂延期，持续变化也有上限")
  func deadline() {
    let w = SpeechFinishWatch()
    let t = ContinuousClock.now
    w.responded(now: t + .milliseconds(1199))
    #expect(!w.shouldRecover(sealedAt: t, now: t + .milliseconds(1199)))
    #expect(w.shouldRecover(sealedAt: t, now: t + .milliseconds(1200)))
    w.responded(changed: true, now: t + .milliseconds(1199))
    #expect(!w.shouldRecover(sealedAt: t, now: t + .milliseconds(1400)))
    #expect(w.shouldRecover(sealedAt: t, now: t + .milliseconds(1600)))
    w.responded(confirmed: true, now: t + .milliseconds(1599))
    #expect(!w.shouldRecover(sealedAt: t, now: t + .milliseconds(1600)))
    #expect(w.shouldRecover(sealedAt: t, now: t + .milliseconds(1800)))
  }

  @Test("发送耗时抵扣限速等待，停录后加快清空")
  func pacing() {
    #expect(BackupPacing.remaining(sealed: false, elapsed: .milliseconds(2)) == .milliseconds(4))
    #expect(BackupPacing.remaining(sealed: true, elapsed: .milliseconds(2)) == .milliseconds(2))
    #expect(BackupPacing.remaining(sealed: true, elapsed: .milliseconds(12)) == .zero)
  }

  @Test("并发分段只能认领一次备用连接")
  func contention() async {
    let slot = SpeechBackupSlot()
    let count = await withTaskGroup(of: Int.self) { group in
      for _ in 0..<50 { group.addTask { slot.claim() ? 1 : 0 } }
      var count = 0
      for await result in group { count += result }
      return count
    }
    #expect(count == 1)
    #expect(!slot.available)
  }

  @Test("第二段断开立即补齐原段，首段不得重发，后续分段不能再次启动备用")
  func laterSegment() async throws {
    let slot = SpeechBackupSlot()
    let body = Data(repeating: 5, count: 52 * 32000)
    let tail = Data(repeating: 9, count: 34002)
    var it = AsyncStream<Data> { $0.yield(tail); $0.finish() }.makeAsyncIterator()
    let result = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: body, iterator: &it, adaptive: true, keepShortTail: true, onPartial: nil
    ) { index, input, watch, _ in
      try await SpeechStreamRace.recognize(input, primary: watch, slot: slot, index: index) {
        stream, _, backup in
        var data = Data()
        for await chunk in stream { data.append(chunk) }
        #expect(data == (index == 0 ? body : tail))
        if index == 0 {
          #expect(!backup)
          return "正文"
        }
        if !backup { throw VoxError("模拟断开") }
        return "数字 132"
      }
    }
    #expect(result == "正文数字 132")
    #expect(!slot.available)
    await #expect(throws: VoxError.self) {
      try await SpeechStreamRace.recognize(
        AsyncStream { $0.yield(tail); $0.finish() }, primary: SpeechFinishWatch(), slot: slot,
        index: 2
      ) { stream, _, backup in
        #expect(!backup)
        for await _ in stream {}
        throw VoxError("再次断开")
      }
    }
  }
}

@Suite("听写异常恢复决策和计量")
struct RecoveryPolicyTests {
  @Test("内容冲突不重传、检查不递归、网络失败限次、缺失段单独恢复")
  func decisions() {
    typealias Policy = SpeechRecoveryPolicy
    #expect(Policy.action(for: SpeechReview.incomplete, mayReview: true) == .reviewSegment)
    #expect(Policy.action(for: SpeechReview.incomplete) == .stop)
    #expect(Policy.action(for: SpeechReview.conflictingFacts(draft: "未确认"), mayReview: true) == .stop)
    #expect(Policy.action(for: CancellationError()) == .stop)
    #expect(Policy.action(for: VoxError("断开")) == .retryTransport)
    #expect(Policy.action(for: VoxError("断开"), exhausted: true) == .stop)
    #expect(Policy.action(for: VoxError("配置错误", retryable: false)) == .stop)
    var partial = SpeechSegmentRecovery()
    partial.parts = [.final("已确认"), .missing(Data(count: 3200))]
    #expect(Policy.action(for: partial) == .recoverMissing)
  }

  @Test("重放音频不会扣减实时队列，丢弃的提前润色不计入有效重叠")
  func measurements() {
    let trace = SpeechDiagnostics()
    trace.enqueue(6400, bytesPerSecond: 32000)
    trace.uploaded(6400, extra: 3200)
    trace.uploaded(6400, extra: 6400)
    trace.reviewing()
    trace.startedBackup()
    trace.endedBackup(.cancelled, bothFailed: false)
    trace.polishFinished(overlapMS: 500, discarded: true)
    trace.polishFinished(overlapMS: 103, discarded: false)
    let metrics = trace.metrics
    #expect(metrics.reviewRequests == 1 && metrics.backupCancelled == 1 && metrics.backupWins == 0)
    #expect(metrics.uploadedBytes == 12800 && metrics.extraBytes == 9600)
    #expect(metrics.earlyCount == 2 && metrics.discardedCount == 1 && metrics.reusedOverlapMS == 103)
  }
}
