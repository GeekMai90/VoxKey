import Foundation
import Testing
@testable import VoxKeyKit

@Suite("长听写硬切保护")
struct SpeechBoundaryTests {
  private let first = "再根据现有的产品资料进行分类和匹配，最后生成一份比较完整的。"
  private let second = "最后生成一份比较完整的初步方案。但是我认为这件事很重要。"
  private let expected = "再根据现有的产品资料进行分类和匹配，最后生成一份比较完整的初步方案。但是我认为这件事很重要。"

  @Test("连续说话重放两秒，时间与文字一致时无需额外请求，跨词拼接只留一份")
  func continuous() async throws {
    let suffix = String(second.dropFirst(6))
    let audio = Data(repeating: 3, count: 50 * 32000) + Data(repeating: 7, count: 64000)
    let more = Data(repeating: 8, count: 160000)
    var it = AsyncStream<Data> { $0.yield(more); $0.finish() }.makeAsyncIterator()
    let text = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: audio, iterator: &it, adaptive: true, keepShortTail: true,
      verifyBoundary: { _ in Issue.record("不应复核"); throw SpeechReview.incomplete },
      onPartial: { _ in }
    ) { i, stream, monitor, _ in
      var data = Data()
      for await chunk in stream { data.append(chunk) }
      if i == 0 {
        #expect(data == audio)
        monitor.record([.init(text: first, start: 47000, end: 51700, definite: true)])
        return first
      }
      #expect(data == Data(audio.suffix(64000)) + more)
      monitor.record([.init(text: suffix, start: 0, end: 6250, definite: true, words: [
        .init(start: 0, end: 1640, text: "比较完整的")
      ])])
      return suffix
    }
    #expect(text == expected)
    #expect(SpeechBoundary.preview(first, second) == expected)
  }

  @Test("短暂停顿跨采集包，切点两侧原始 PCM 不重不漏，停录时保留短尾", arguments: [true, false])
  func breath(stop: Bool) async throws {
    let audio = Data(repeating: 3, count: 47 * 32000)
    let a = Data(count: 3200)
    let b = Data(count: 3200) + Data(repeating: 4, count: stop ? 6400 : 96000)
    var it = AsyncStream<Data> { $0.yield(a); $0.yield(b); $0.finish() }.makeAsyncIterator()
    let text = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: audio, iterator: &it, adaptive: true, keepShortTail: true,
      verifyBoundary: { _ in throw SpeechReview.incomplete }, onPartial: nil
    ) { i, stream, monitor, _ in
      var data = Data()
      for await chunk in stream { data.append(chunk) }
      #expect(monitor.prefixBytes == 0)
      if stop { #expect(data == audio + a + b) }
      else if i == 0 { #expect(data == audio + a + a) }
      else { #expect(data == Data(b.dropFirst(3200))) }
      return i == 0 ? "前文" : "后文"
    }
    #expect(text == (stop ? "前文" : "前文后文"))
  }

  private var cut: SpeechBoundary {
    SpeechBoundary(before: Data(repeating: 1, count: 160000), after: Data(repeating: 2, count: 160000),
                   leftMS: 52000, left: [], right: [])
  }

  @Test("缺时间戳、重复短语和数字只复核边界，不删除刻意重复")
  func bridge() async throws {
    let pcm = cut.before + cut.after
    let joined = try await cut.merge(first, second) { data in
      #expect(data == pcm)
      return expected
    }
    #expect(joined == expected)
    for (a, b, result) in [
      ("请把这段内容再说一次", "再说一次再说一次以免大家听不清", "请把这段内容再说一次再说一次以免大家听不清"),
      ("请逐笔记录费用128元", "128元还有后续的支出项目", "请逐笔记录费用128元还有后续的支出项目"),
      ("请逐笔记录费用128元", "128元还有后续的支出项目", "请逐笔记录费用128元128元还有后续的支出项目")
    ] {
      let merged = try await cut.merge(a, b) { _ in result }
      #expect(merged == result)
    }
    await #expect(throws: SpeechReview.incomplete) {
      try await cut.merge("请逐笔记录费用128元", "129元还有后续的支出项目") { _ in
        "请逐笔记录费用129元还有后续的支出项目"
      }
    }
  }

  @Test("重放首音被切断，仅独立复核支持的同音首字允许对齐，否定词不可替换")
  func leadingSound() async throws {
    let left = "这次采购并不要求供应商必须是产品制造商，也不允许。"
    let next = "使产品制造商也不允许擅自提高技术参数的要求。"
    let verified = "这次采购并不要求供应商必须是产品制造商，也不允许擅自提高技术参数的要求。"
    let joined = try await cut.merge(left, next) { _ in verified }
    #expect(joined == verified)
    await #expect(throws: SpeechReview.incomplete) {
      try await cut.merge(left, next) { _ in next }
    }
    await #expect(throws: SpeechReview.incomplete) {
      try await cut.merge("这份清单的内容不需要进行修改", "部需要进行修改同时也无需补充任何材料") { _ in
        "这份清单的内容不需要进行修改同时也无需补充任何材料"
      }
    }
  }

  @Test("补传缺段后仍校验重叠，无法核对或复核超时不交付")
  func recover() async throws {
    var plan = SpeechSegmentRecovery()
    plan.boundaries[1] = cut
    plan.parts = [.final(first), .missing(Data(count: 96_000))]
    let value = try await plan.recover { data in
      data.count == 96_000 ? second : expected
    }
    #expect(value == expected)
    await #expect(throws: SpeechReview.incomplete) {
      try await cut.merge(first, second) { _ in throw VoxError("超时") }
    }
    await #expect(throws: SpeechReview.incomplete) {
      try await cut.merge(first, second) { _ in "不同的内容" }
    }
  }

  @Test("迟到的主连接不得覆盖备用终稿的时间戳")
  func evidence() {
    let watch = SpeechFinishWatch()
    let winner = SpeechPhrase(text: second, start: 0, end: 2000, definite: true)
    watch.selectBackup([winner])
    watch.record([])
    #expect(watch.phrases == [winner])
  }
}

@Suite("断流接管与停顿保护")
struct SpeechStallRegressionTests {
  @Test("备用追平后继续显示，较短的回放和结束后的迟到字幕不可覆盖")
  func preview() async {
    let relay = SpeechPreviewRelay()
    let updates = AsyncStream<String>.makeStream()
    for (text, backup) in [("完整的前文", false), ("完整", true), ("完整的前文与后文", true),
                           ("原连接迟到", false), ("完整的前文与后文。", true)] {
      relay.deliver(.init(interim: text), backup: backup) { updates.continuation.yield($0.fullText) }
    }
    relay.close()
    relay.deliver(.init(confirmed: "无效迟到字幕"), backup: true) { _ in Issue.record("不应显示") }
    updates.continuation.finish()
    var actual = [String]()
    for await text in updates.stream { actual.append(text) }
    #expect(actual == ["完整的前文", "完整的前文与后文", "完整的前文与后文。"])
  }

  @Test("前一段备用获胜后，后段真实上传积压保留一次从头补救机会")
  func stalledTail() async throws {
    let slot = SpeechBackupSlot()
    #expect(slot.claim())
    #expect(!slot.claimTransport(index: 1))
    let pipe = AsyncStream<Data>.makeStream()
    let a = Data(repeating: 5, count: 32_000), b = Data(repeating: 6, count: 32_000)
    pipe.continuation.yield(a)
    let result = try await SpeechStreamRace.recognize(pipe.stream, primary: SpeechFinishWatch(),
                                                       slot: slot, index: 1) { stream, _, backup in
      var data = Data()
      for await packet in stream {
        let first = data.isEmpty
        data.append(packet)
        guard !backup && first else { continue }
        // 主连接实际收到首包后才模拟阻塞，排除任务排队消耗的时间。
        try await Task.sleep(for: .milliseconds(950))
        slot.won(index: 0)
        pipe.continuation.yield(b)
        pipe.continuation.finish()
      }
      #expect(data == a + b)
      if !backup { try await Task.sleep(for: .seconds(2)) }
      return backup ? "完整后文" : "阻塞"
    }
    #expect(result == "完整后文")
    #expect(!slot.available && !slot.claimTransport(index: 2))
  }

  @Test("持续低底噪换气可切段，正常连续说话与整段低音量不能切段", arguments: [true, false])
  func breath(noise: Bool) async throws {
    let lead = Data(repeating: 12, count: 46 * 32000)
    let loud = Data(repeating: 12, count: 32000)
    let floor = noise ? withUnsafeBytes(of: Int16(131)) { Data($0) } : Data([12, 12])
    var pause = Data()
    for _ in 0..<4800 { pause.append(floor) }
    let remaining = loud + pause + loud + loud + loud
    var it = AsyncStream<Data> { stream in
      for offset in stride(from: 0, to: remaining.count, by: 4096) {
        stream.yield(Data(remaining.dropFirst(offset).prefix(4096)))
      }
      stream.finish()
    }.makeAsyncIterator()
    let result = try await DoubaoSpeechProviderAdapter.recognizeStream(
      firstChunk: lead, iterator: &it, adaptive: true, keepShortTail: true,
      verifyBoundary: { _ in throw SpeechReview.incomplete }, onPartial: nil
    ) { i, input, watch, _ in
      var audio = Data()
      for await chunk in input { audio.append(chunk) }
      #expect(watch.prefixBytes == 0)
      if !noise { #expect(audio == lead + remaining) }
      else if i == 0 { #expect(audio == lead + Data(remaining.prefix(41600))) }
      else { #expect(audio == loud + loud + loud) }
      return i == 0 ? "收取。" : "还有一点"
    }
    #expect(result == (noise ? "收取。还有一点" : "收取。"))
    var detector = SpeechBreathDetector()
    for _ in 0..<100 {
      let cut = detector.observe(rms: 0.004, bytes: 640)
      #expect(!cut)
    }
  }

  @Test("终帧缺少时间戳时仅可借用逐字一致的定稿时间轴，有声空洞仍须拒绝")
  func stableEvidence() throws {
    var evidence = TranscriptIntegrity()
    let raw = "保证金按合同金额收取。"
    var frame = DoubaoParsedFrame(isLast: false, text: raw, partial: .init(confirmed: raw),
                                  hasDefiniteBoundary: true)
    frame.phrases = [.init(text: raw, start: 0, end: 3000, definite: true)]
    evidence.ingest(frame)
    evidence.ingest(.init(isLast: true, text: raw, partial: .init(), hasDefiniteBoundary: false))
    #expect(try evidence.checked(pcm: Data(count: 96000), requireTiming: true) == raw)
    #expect(throws: SpeechReview.incomplete) {
      try evidence.checked(pcm: Data(repeating: 8, count: 192000), requireTiming: true)
    }
    evidence.ingest(.init(isLast: true, text: raw + "还有一点", partial: .init(), hasDefiniteBoundary: false))
    #expect(throws: SpeechReview.incomplete) {
      try evidence.checked(pcm: Data(count: 96000), requireTiming: true)
    }
  }
}

@Suite("听写切点局部复核")
struct LocalBoundaryReviewTests {
  private let left = "请看整个画面的这个地，它好像是距离底。"
  private let right = "它好像是距离底部呃有点还有点距离，下面悬空。"
  private let full = "请看整个画面的这个地，它好像是距离底部呃有点还有点距离，下面悬空。"
  private var boundary: SpeechBoundary {
    SpeechBoundary(before: Data(repeating: 1, count: 96_000) + Data(repeating: 2, count: 160_000),
      after: Data(repeating: 3, count: 160_000) + Data(repeating: 4, count: 96_000),
      leftMS: 52087, left: [], right: [])
  }

  @Test("只有切点复核按起发间隔限速，空尾包立即结束，非整包不提前发送")
  func reviewPacing() {
    let mode = SpeechVerification.boundary
    #expect(mode.packetDelay(remainingBytes: 6400, elapsed: .milliseconds(2)) == .milliseconds(10))
    #expect(mode.packetDelay(remainingBytes: 2, elapsed: .milliseconds(4)) == .milliseconds(8))
    #expect(mode.packetDelay(remainingBytes: 0, elapsed: .zero) == .zero)
    #expect(mode.packetDelay(remainingBytes: 6400, elapsed: .milliseconds(50)) == .zero)
    #expect(mode.packetDelay(remainingBytes: 6400, elapsed: .zero) == .milliseconds(12))
    #expect(SpeechVerification.integrity.packetDelay(remainingBytes: 0, elapsed: .milliseconds(5)) == .milliseconds(24))
    #expect(SpeechVerification.none.packetDelay(remainingBytes: 0, elapsed: .milliseconds(5)) == .milliseconds(12))
  }

  @Test("切在底和部之间，只比较语气词与同音差异，不用复核文字改写原文")
  func ordinarySpeech() async throws {
    for (old, new) in [("呃", ""), ("它", "他")] {
      let checked = full.replacingOccurrences(of: old, with: new)
      let merged = try await boundary.merge(left, right) { pcm in
        #expect(pcm.count == 320_000)
        return checked
      }
      #expect(merged == full)
    }
    // 不为单条样本特判字母和汉字，复核有实词分歧时保留草稿。
    await #expect(throws: SpeechReview.incomplete) {
      try await boundary.merge(left, right) { _ in full.replacingOccurrences(of: "这个地", with: "这个D") }
    }
    let replay = right.replacingOccurrences(of: "它", with: "她")
    let merged = try await boundary.merge(left, replay) { _ in full }
    #expect(merged == full)
  }

  @Test("首次缺边缘上下文时只额外复核一次原切点前后八秒")
  func expand() async throws {
    let short = String(full.dropFirst(6))
    let windows = AsyncStream<Data>.makeStream()
    let merged = try await boundary.merge(left, right) { pcm in
      windows.continuation.yield(pcm)
      return pcm.count == 320_000 ? short : full
    }
    windows.continuation.finish()
    let actual = await windows.stream.reduce(into: [Data]()) { $0.append($1) }
    #expect(actual == [Data(boundary.before.suffix(160_000)) + boundary.after.prefix(160_000),
                       boundary.before + boundary.after])
    #expect(merged == full)
  }

  @Test("扩窗不能推翻首次复核的否定词、金额、日期、专名及实词冲突")
  func protected() async {
    for (phrase, changed) in [("不需要", "需要"), ("不需要", "部需要"), ("128元", "129元"),
                              ("3月15日", "3月16日"), ("VoxKey", "VoxKit"), ("初步方案", "方案")] {
      let a = "请看这份文件下面已经列明"
      let b = "下面已经列明" + phrase + "后续将进一步核对文字。"
      let value = a + phrase + "后续将进一步核对文字。"
      let wrong = value.replacingOccurrences(of: phrase, with: changed)
      await #expect(throws: SpeechReview.incomplete) {
        try await boundary.merge(a, b) { pcm in pcm.count == 320_000 ? wrong : value }
      }
    }
  }

  @Test("复核失败时保存两侧及后续全部分段，日志不带识别内容")
  func draft() async throws {
    var plan = SpeechSegmentRecovery()
    plan.parts = [.final(left), .final(right), .final("后续分段。")]
    plan.boundaries[1] = boundary
    do {
      _ = try await plan.resolved { _ in "无法匹配的内容" }
      Issue.record("不确定的文字不能交付")
    } catch let issue as SpeechReview {
      let value = try #require(issue.boundaryDraft)
      #expect(value.hasPrefix(left))
      #expect(value.contains("请核对"))
      #expect(value.hasSuffix(right + "后续分段。"))
      #expect(!issue.localizedDescription.contains("画面"))
    }
  }

  @Test("取消、网络失败或金额错误不叠加请求")
  func stop() async {
    await #expect(throws: CancellationError.self) {
      try await boundary.merge(left, right) { pcm in
        #expect(pcm.count == 320_000)
        throw CancellationError()
      }
    }
    await #expect(throws: SpeechReview.amount) {
      try await boundary.merge(left, right) { pcm in
        #expect(pcm.count == 320_000)
        throw SpeechReview.amount
      }
    }
    await #expect(throws: SpeechReview.incomplete) {
      try await boundary.merge(left, right) { pcm in
        #expect(pcm.count == 320_000)
        throw VoxError("超时")
      }
    }
  }
}

@Suite("录音中提前复核")
struct BoundaryAheadTests {
  private actor Probe {
    var windows: [Data] = []
    func add(_ data: Data) { windows.append(data) }
    func count() -> Int { windows.count }
  }

  @Test("录音尚未结束就启动必要复核，时间可对齐时不抢跑，终稿重验且仅上传一次", arguments: [false, true])
  func streaming(waitForRight: Bool) async throws {
    let left = "接下来请核对项目交付清单以及安装方案。"
    let right = "清单以及安装方案是本次讨论的重点内容。"
    let full = "接下来请核对项目交付清单以及安装方案是本次讨论的重点内容。"
    let lead = Data(repeating: 8, count: 52 * 32_000)
    let middle = Data(repeating: 4, count: 50 * 32_000)
    let end = Data(repeating: 6, count: 8 * 32_000)
    let sound = AsyncStream<Data>.makeStream()
    let updates = AsyncStream<SpeechPartialTranscript>.makeStream()
    let probe = Probe()
    let job = Task {
      var it = sound.stream.makeAsyncIterator()
      return try await DoubaoSpeechProviderAdapter.recognizeStream(
        firstChunk: lead, iterator: &it, adaptive: true, keepShortTail: true,
        verifyBoundary: { data in
          await probe.add(data)
          if data == Data(lead.suffix(160_000)) + middle.prefix(160_000) { return full }
          return "清单以及安装方案是本次讨论的重点内容请完整保留后续这句话"
        }, onPartial: { updates.continuation.yield($0) }
      ) { i, stream, monitor, update in
        for await _ in stream {}
        if i == 0 {
          if waitForRight { monitor.record([.init(text: left, start: 43000, end: 51900, definite: true)]) }
          return left
        }
        if i == 1 {
          monitor.record([.init(text: right, start: 0, end: 4500, definite: true)])
          return right
        }
        let last = "重点内容请完整保留后续这句话"
        monitor.record([.init(text: last, start: 0, end: 4500, definite: true)])
        update(.init(interim: last))
        return last
      }
    }
    sound.continuation.yield(Data(middle.prefix(160_000)))
    if waitForRight {
      try await Task.sleep(for: .milliseconds(70))
      #expect(await probe.count() == 0)
    } else {
      for _ in 0..<100 {
        if await probe.count() > 0 { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      #expect(await probe.count() == 1)
    }
    // 后段在自然停顿封口，第三段尚未停录。无需等第三段送完。
    sound.continuation.yield(Data(middle.dropFirst(160_000).prefix(34 * 32_000)))
    sound.continuation.yield(Data(count: 32_000))
    sound.continuation.yield(end)
    for _ in 0..<100 {
      if await probe.count() > 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await probe.count() == 1)
    sound.continuation.finish()
    let result = try await job.value
    updates.continuation.finish()
    #expect(result == full + "重点内容请完整保留后续这句话")
    #expect(await probe.count() == 1)
    #expect(await probe.windows.first == Data(lead.suffix(160_000)) + middle.prefix(160_000))
  }

  @Test("末段终稿仅生成润色候选，复核失败仍保留草稿且不交付")
  func candidateOnly() async throws {
    let lead = Data(repeating: 5, count: 52 * 32_000)
    var it = AsyncStream<Data> { $0.yield(Data(repeating: 4, count: 4 * 32_000)); $0.finish() }.makeAsyncIterator()
    let updates = AsyncStream<SpeechPartialTranscript>.makeStream()
    do {
      _ = try await DoubaoSpeechProviderAdapter.recognizeStream(
        firstChunk: lead, iterator: &it, adaptive: true, keepShortTail: true,
        verifyBoundary: { _ in "供应商不需要提供其他材料" },
        onPartial: { updates.continuation.yield($0) }
      ) { i, stream, _, _ in
        for await _ in stream {}
        return i == 0 ? "本次采购要求供应商需要提供" : "供应商需要提供其他材料以及完整的资质证明。"
      }
      Issue.record("未确认内容不得交付")
    } catch let issue as SpeechReview {
      #expect(issue.boundaryDraft?.contains("资质证明") == true)
    }
    updates.continuation.finish()
    var values = [SpeechPartialTranscript]()
    for await update in updates.stream { values.append(update) }
    #expect(values.count == 1)
    #expect(values.first?.polishOnly == true)
    #expect(values.first?.polishText == "本次采购要求供应商需要提供其他材料以及完整的资质证明。")
  }

  @Test("相同音频只传一次，音频变化必须重新识别，否定冲突不能复用拼接结论")
  func revalidate() async throws {
    let cache = BoundaryReview(index: 1)
    defer { cache.cancel() }
    let probe = Probe()
    let a = Data(repeating: 2, count: 160000), b = Data(repeating: 3, count: 160000)
    let verify: SpeechSegmentRecovery.Review = { data in
      await probe.add(data)
      return "请认真检查这次采购不需要更换产品的制造商名称"
    }
    _ = try await cache.fetch(a + b, early: true, verify: verify)
    let cut = SpeechBoundary(before: a, after: b, leftMS: 52000, left: [], right: [])
    await #expect(throws: SpeechReview.incomplete) {
      try await cut.merge("请认真检查这次采购需要更换", "这次采购需要更换产品的制造商名称") { window in
        try await cache.fetch(window, early: false, verify: verify)
      }
    }
    #expect(await probe.count() == 1)
    _ = try await cache.fetch(b + a, early: false, verify: verify)
    #expect(await probe.count() == 2)
  }

  @Test("后台失败不终止录音，正式请求仅补一次，取消后禁止重发")
  func retry() async throws {
    let cache = BoundaryReview(index: 1)
    let probe = Probe()
    let verify: SpeechSegmentRecovery.Review = { data in
      await probe.add(data)
      if await probe.count() == 1 { throw VoxError("连接断开") }
      return "完整的复核结果"
    }
    let pcm = Data(count: 320_000)
    _ = try? await cache.fetch(pcm, early: true, verify: verify)
    #expect(try await cache.fetch(pcm, early: false, verify: verify) == "完整的复核结果")
    cache.cancel()
    await #expect(throws: CancellationError.self) {
      try await cache.fetch(pcm, early: false, verify: verify)
    }
    #expect(await probe.count() == 2)
  }
}
