import Foundation
import VoxKeyKit

private actor PolishStub {
  var calls = 0
  func run(_ input: DictationPolishRequest, failFirst: Bool = false) async throws -> String {
    calls += 1
    if failFirst && calls == 1 { throw VoxError("提前请求失败") }
    return input.text.hasSuffix("。") ? input.text : input.text + "。"
  }
}

@MainActor func testDictationPolishOverlap() async {
  for (before, after, location, kind) in [
    ("请完整保留", "请完整保留结尾", "append", "text"),
    ("保留最后一句", "保留最后", "truncate", "text"),
    ("数量为120台", "数量为128台", "middle", "number"),
    ("必须交付", "不必须交付", "head", "negation"),
    ("请确认，交付", "请确认。交付", "middle", "punctuation"),
    ("保持原文", "保持原意", "tail", "text")
  ] {
    let change = DictationPolishRequest.difference(before, after)
    precondition(change.location == location && change.kind == kind)
    precondition(change.removed + change.added > 0)
  }
  let start = ContinuousClock.now
  for (done, recognized, expected) in [(80, 500, 80), (450, 75, 75), (200, -5, 0)] {
    precondition(DictationPolishOverlap.overlapMS(
      start: start, end: start + .milliseconds(done), recognitionEnd: start + .milliseconds(recognized)
    ) == expected)
  }
  let t = Date()
  precondition(PolishHTTPMetrics.ms(t, nil) == -1 && PolishHTTPMetrics.ms(nil, t) == -1)
  precondition(PolishHTTPMetrics.ms(t, t.addingTimeInterval(0.725)) == 725)
  precondition(PolishHTTPMetrics.generationMS(Data(#"{"timings":{"predicted_ms":732.3}}"#.utf8)) == 732)
  for bad in [#"{"timings":{"predicted_ms":-5}}"#, "{}", #"{"usage":{"completion_tokens":120}}"#] {
    precondition(PolishHTTPMetrics.generationMS(Data(bad.utf8)) == -1)
  }
  let mode = DictationMode(name: "测试")
  let prompt = PromptItem.makeBuiltInDefault()
  let service = TextModelService()
  let context = PromptContextSnapshot(screenText: "窗口", vocabulary: ["VoxKey"])
  let text = "请保留金额 102 元"
  func make(_ value: String, _ m: DictationMode, _ p: PromptItem, _ s: TextModelService,
            _ c: PromptContextSnapshot, _ pid: pid_t = 5) -> DictationPolishRequest {
    DictationPolishRequest(text: value, mode: m, prompt: p, service: s, context: c, pid: pid)
  }
  let input = make(text, mode, prompt, service, context)
  var changedMode = mode
  changedMode.polishGuardEnabled.toggle()
  var changedPrompt = prompt
  changedPrompt.content += "新增"
  var changedService = service
  changedService.model += "-new"
  var changedContext = context
  changedContext.vocabulary.append("Swift")
  for other in [
    make("请保留金额 120 元", mode, prompt, service, context),
    make(text, changedMode, prompt, service, context),
    make(text, mode, changedPrompt, service, context),
    make(text, mode, prompt, changedService, context),
    make(text, mode, prompt, service, changedContext),
    make(text, mode, prompt, service, context, 6)
  ] { precondition(!input.matches(other)) }

  for failFirst in [false, true] {
    let stub = PolishStub()
    let trace = SpeechDiagnostics()
    let race = SpeechDiagnostics.$current.withValue(trace) {
      DictationPolishOverlap { try await stub.run($0, failFirst: failFirst) }
    }
    race.configure { _ in input }
    race.observe(SpeechPartialTranscript(confirmed: text))
    await Task.yield()
    let before = await stub.calls
    precondition(before == 0)
    race.captureDrained()
    for _ in 0..<100 {
      if await stub.calls > 0 { break }
      try? await Task.sleep(for: .milliseconds(10))
    }
    race.finishRecognition(text)
    let task = race.take(matching: input)!
    let value = try! await task.value
    let calls = await stub.calls
    precondition(value == text + "。" && calls == (failFirst ? 2 : 1))
    precondition(race.take(matching: input) == nil)
    race.cancel()
    precondition(trace.summary(cancelled: false).contains("earlyCount=1 discardedCount=\(failFirst ? 1 : 0)"))
  }

  let stub = PolishStub()
  let unstable = DictationPolishOverlap { try await stub.run($0) }
  unstable.configure { _ in input }
  unstable.captureDrained()
  unstable.observe(SpeechPartialTranscript(interim: text))
  unstable.finishRecognition(text + "不对")
  try? await Task.sleep(for: .milliseconds(360))
  let count = await stub.calls
  precondition(count == 0 && unstable.take(matching: input) == nil)

  for cancel in [false, true] {
    let trace = SpeechDiagnostics()
    let stale = SpeechDiagnostics.$current.withValue(trace) {
      DictationPolishOverlap { try await stub.run($0) }
    }
    stale.configure { _ in input }
    stale.captureDrained()
    stale.observe(SpeechPartialTranscript(confirmed: text))
    try? await Task.sleep(for: .milliseconds(500))
    if cancel { stale.cancel() } else { stale.finishRecognition(text + "改成 120") }
    precondition(stale.take(matching: input) == nil)
    stale.cancel()
    precondition(trace.summary(cancelled: cancel).contains("earlyCount=1 discardedCount=1"))
  }
  let attempts = await stub.calls
  precondition(attempts == 2)
  func sample(_ text: String) -> DictationPolishRequest {
    make(text, mode, prompt, service, context)
  }
  for (early, final) in [
    ("请不要发送", "请发送。"), ("可以提交", "不可以提交。"),
    ("合同金额1328000元", "合同金额1327000元。"), ("预算132。2万8千元", "预算1322万8千元"),
    ("交货时间", "交货时间在下周。"), ("最后一句不要删", "最后一句"),
    ("接口，先不要改", "接口先不要改。"), ("能发吗？", "能发吗。"),
    ("请保留原文！", "请保留原文。"), ("引号“原文”", "引号原文"),
    ("备注\n换行", "备注换行"), ("两  个空格", "两个空格"), ("不\t可以", "不可以"),
    ("金额1 28元", "金额128元"), ("一 二三", "一二三"),
    ("git push", "gitpush"), ("v1.2.3", "v123"), ("A/B", "AB"),
    ("https://a.b", "https://ab"), ("C++", "C"), ("é", "e\u{301}"),
    ("请保留英文.", "请保留英文"), ("完成。。", "完成。")
  ] {
    precondition(!sample(early).matches(sample(final)), "内容变化时必须重跑")
  }
  var selection = context
  selection.selectedText = "未引用的选中文本"
  precondition(input.matches(make(text, mode, prompt, service, selection)))
  var screen = context
  screen.screenText = "另一窗口"
  precondition(!input.matches(make(text, mode, prompt, service, screen)))
  var external = prompt
  external.content = "改写 \(PromptVariable.selectedText.placeholder)"
  let edit = make(text, mode, external, service, context)
  precondition(!edit.matches(edit))

  for (early, final) in [
    ("采购128台，按时交付", "采购128台，按时交付。"),
    ("一套完整的教 学管理系统", "一套完整的教学管理系统。"),
    ("工作流程更加自然", "工作流程更加自然")
  ] {
    let probe = PolishStub()
    let job = DictationPolishOverlap { try await probe.run($0) }
    job.configure { sample($0) }
    job.captureDrained()
    job.observe(.init(confirmed: early))
    for _ in 0..<100 {
      if await probe.calls > 0 { break }
      try? await Task.sleep(for: .milliseconds(10))
    }
    job.observe(.init(interim: early + "临时字幕变化"))
    job.observe(.init(confirmed: final))
    job.finishRecognition(final)
    let task = job.take(matching: sample(final))!
    let result = try! await task.value
    let requests = await probe.calls
    let expected = final.hasSuffix("。") ? final : final + "。"
    precondition(requests == 1 && result == expected)
    precondition(job.take(matching: sample(final)) == nil)
  }

  let draft = "请不要变更预算1328000元"
  let confirmed = draft + "。"
  for firstResult in [draft, "请不要变更预算1327000元。", "请变更预算1328000元。", ""] {
    let probe = PolishStub()
    let job = DictationPolishOverlap { request in
      if request.text == draft { return firstResult }
      return try await probe.run(request)
    }
    job.configure { sample($0) }
    job.captureDrained()
    job.observe(.init(confirmed: draft))
    try? await Task.sleep(for: .milliseconds(50))
    job.finishRecognition(confirmed)
    let task = job.take(matching: sample(confirmed))!
    let value = try! await task.value
    let retries = await probe.calls
    if firstResult == draft {
      precondition(value == confirmed && retries == 0)
    } else {
      precondition(value == confirmed && retries == 1)
    }
  }

  for final in ["采购数量改成128台", "请保留金额 120 元", "请保留金额 102 元，不能上屏"] {
    let job = DictationPolishOverlap { $0.text }
    job.configure { sample($0) }
    job.captureDrained()
    job.observe(.init(confirmed: text))
    try? await Task.sleep(for: .milliseconds(50))
    job.finishRecognition(final)
    precondition(job.take(matching: sample(final)) == nil)
  }
  let body = String(repeating: "已经确认的长录音正文。", count: 15)
  let shortTail = SpeechPartialTranscript(confirmed: body, interim: "最后的补充")
  let probe = PolishStub()
  let longJob = DictationPolishOverlap { try await probe.run($0) }
  longJob.configure { sample($0) }
  longJob.observe(shortTail)
  longJob.captureDrained()
  try? await Task.sleep(for: .milliseconds(400))
  let beforeFinal = await probe.calls
  precondition(beforeFinal == 0)
  let expanded = shortTail.fullText + "不要忘记最后的日期"
  longJob.observe(.init(confirmed: expanded))
  for _ in 0..<100 {
    if await probe.calls == 1 { break }
    try? await Task.sleep(for: .milliseconds(10))
  }
  longJob.finishRecognition(expanded)
  let completed = try! await longJob.take(matching: sample(expanded))!.value
  let totalCalls = await probe.calls
  precondition(totalCalls == 1 && completed == expanded + "。")
  print("Only confirmed transcripts start polish after capture drained")
  print("Dictation overlap passed: exact, formatting, transient revisions, final guards, cancellation and single retry")
}
