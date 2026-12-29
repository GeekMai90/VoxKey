import AppKit
import Foundation
import VoxKeyKit

// MARK: - Test Doubles (Recording Mock AI Router & Executor)

final class MockVoiceCommandAIRouter: VoiceCommandAIRouting, @unchecked Sendable {
  private let lock = NSLock()
  private(set) var lastAllowAnswer = false
  private(set) var routeCalls = 0
  private(set) var extractCalls = 0
  private(set) var streamCalls = 0
  private(set) var lastCandidates: [VoiceCommandAICandidate] = []
  var nextRouteDecision: VoiceCommandAIDecision = .noMatch
  var nextExtractResult: ([String: String], [String]) = ([:], [])

  func routeOrAnswer(
    transcript: String,
    candidates: [VoiceCommandAICandidate],
    model: ResolvedVoiceCommandModel,
    allowDirectAnswerStream: Bool,
    onAnswerDelta: (@Sendable (String) -> Void)?
  ) async throws -> VoiceCommandAIDecision {
    lock.withLock {
      routeCalls += 1
      lastAllowAnswer = allowDirectAnswerStream
      lastCandidates = candidates
    }
    return nextRouteDecision
  }

  func extractParameters(
    transcript: String,
    command: VoiceCommand,
    model: ResolvedVoiceCommandModel
  ) async throws -> (parameters: [String: String], missingFields: [String]) {
    lock.withLock { extractCalls += 1 }
    return nextExtractResult
  }

  func streamDirectAnswer(
    messages: [QuickAskMessage],
    model: ResolvedVoiceCommandModel,
    onDelta: (@Sendable (String) -> Void)?
  ) async throws -> String {
    lock.withLock { streamCalls += 1 }
    onDelta?("模拟回答")
    return "模拟回答"
  }
}

final class MockVoiceCommandExecutor: VoiceCommandExecuting, @unchecked Sendable {
  private let lock = NSLock()
  private(set) var executedActions: [PreparedVoiceCommandAction] = []

  var count: Int {
    lock.withLock { executedActions.count }
  }

  func execute(_ prepared: PreparedVoiceCommandAction) async -> VoiceCommandExecutionResult {
    lock.withLock { executedActions.append(prepared) }
    return VoiceCommandExecutionResult(
      status: .completed(message: "模拟执行完成", outputText: nil),
      duration: 0.01,
      outputBehavior: prepared.outputBehavior,
      didCopyOutput: false,
      didInsertOutput: false
    )
  }
}

@main
struct VoiceCommandAppTests {
  static func main() async {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("voxkey-cmd-tests-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    await testDictationPolishOverlap()
    await testStorePersistenceAndCorruptRecovery(tmpDir: tmpDir)
    await testGetNoteMigrationAndDiagnostics(tmpDir: tmpDir)
    await testGetNoteQueue(tmpDir: tmpDir)
    testStoreDrafts()
    await testPhaseTwo(tmpDir)
    await testActivityAndLivePreview(tmpDir)
    testVoiceCommandModelSelection()
    testShortcutsLineParsing()
    await testRealAppleScriptAndShellIsolation()
    await testRealErrorAndTimeoutCases(tmpDir: tmpDir)
    await testPreparerSafetyAndMockCoordinator()

    print("VoiceCommandAppTests passed")
  }

  static func testStoreDrafts() {
    let draft = try! VoiceCommandDraftBuilder(
      json: #"{"preset":"search.tianyancha","name":"查询企业","triggers":["查企业"],"sample":"示例公司","target":"https://example.com/"}"#,
      request: "我说查企业就用天眼查搜索", apps: [])
    precondition(draft.command.actionConfig.openURL.urlTemplate.contains("tianyancha.com"))
    precondition(draft.example == "查企业 示例公司" && draft.command.confirmationPolicy == .always)
    precondition(!draft.command.aiMatchingEnabled && draft.command.matchMode == .prefix)
    let apps = VoiceCommandStoreCatalog.installedAppPresets([("demo", "样例", "/Applications/Demo.app")])
    let app = try! VoiceCommandDraftBuilder(json: #"{"preset":"app","name":"启动样例","triggers":["去样例"],"target":"样例"}"#,
      request: "去样例时打开样例", apps: apps)
    precondition(app.command.actionConfig.openApp.bundleID == "demo")
    let web = #"{"preset":"web","name":"打开","triggers":["打开"],"target":"https://example.com"}"#
    precondition((try? VoiceCommandDraftBuilder(json: web, request: "打开https://example.com。", apps: [])) != nil)
    for address in ["https://example.com.cn", "https://example.com/page", "https://host.test/?q=https://example.com"] {
      precondition((try? VoiceCommandDraftBuilder(json: web, request: address, apps: [])) == nil)
    }
    let moved = VoiceCommandStoreCatalog.installedAppPresets([("com.tencent.xinWeChat", "微信", "/Demo/WeChat.app")])
    let wechat = try! VoiceCommandDraftBuilder(json: #"{"preset":"app.wechat","name":"微信","triggers":["打开微信"]}"#,
      request: "打开微信", apps: moved)
    precondition(wechat.command.actionConfig.openApp.appPath == "/Demo/WeChat.app")
    for bad in [
      #"{"preset":"system.empty_trash","name":"清空","triggers":["清空"]}"#,
      #"{"preset":"text","name":"输入","triggers":["输入"],"target":"{{clipboard}}"}"#,
      #"{"preset":"web","name":"打开","triggers":["打开"],"target":"https://example.com"}"#,
      #"{"preset":"app","name":"打开","triggers":["打开"],"target":"不存在"}"#,
      #"{"preset":"search.google","name":"查询","triggers":[""]}"#,
      "invalid"] {
      precondition((try? VoiceCommandDraftBuilder(json: bad, request: "测试", apps: [])) == nil)
    }
    print("AI draft validation, local targets and confirmation defaults passed")
  }

  @MainActor
  static func testActivityAndLivePreview(_ dir: URL) async {
    let file = dir.appending(path: "activity.json")
    let activity = VoiceCommandActivity(file: file)
    let example = VoiceCommand(name: "打开备忘录", triggers: ["打开备忘录"], matchMode: .exact,
      actionType: .openApp, actionConfig: .init(openApp: .init(bundleID: "com.apple.Notes")))
    let executor = MockVoiceCommandExecutor()
    var calls = 0
    let coordinator = VoiceCommandCoordinator(activity: activity, executor: executor,
      commandsProvider: { calls += 1; return [example] })
    let long = String(repeating: "长语音实时字幕测试", count: 500)
    for i in 0..<100 { coordinator.updateLiveCandidatePreview(transcript: long + String(i)) }
    coordinator.updateLiveCandidatePreview(transcript: "打开备忘录")
    for _ in 0..<100 where coordinator.liveCandidateName == nil {
      try? await Task.sleep(for: .milliseconds(10))
    }
    precondition(calls == 1 && coordinator.liveCandidateName == example.name)
    coordinator.updateLiveCandidatePreview(transcript: "打开备忘录")
    coordinator.cancelSession()
    try? await Task.sleep(for: .milliseconds(210))
    precondition(coordinator.liveCandidateName == nil && calls == 1)
    let report = await coordinator.previewMatch(transcript: "帮我打开备忘录", commands: [example], useAI: false)
    guard case .matched(let prepared) = report.kind else { preconditionFailure() }
    precondition(report.explanation.contains("前导词") && activity.entries.isEmpty && executor.count == 0)
    _ = await coordinator.trialRun(prepared)
    precondition(activity.entries.first?.source == "试运行" && executor.count == 1)
    for i in 0..<101 { activity.record(name: String(i), source: "测试", status: "已完成") }
    let reload = VoiceCommandActivity(file: file)
    precondition(reload.entries.count == 100 && reload.entries.first?.name == "100")
    reload.clear()
    precondition(!FileManager.default.fileExists(atPath: file.path) && reload.entries.isEmpty)
    print("Activity, match explanation, coalescing 101 previews and cancellation passed")
  }

  @MainActor
  static func testPhaseTwo(_ tmpDir: URL) async {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("notifyOnly", forKey: "voiceCommand.unmatchedBehavior")
    precondition(VoiceCommandRouting.current(in: defaults) == .init(matching: false, answer: false))
    defaults.set(true, forKey: VoiceCommandRouting.matchingKey)
    precondition(VoiceCommandRouting.current(in: defaults) == .init(matching: true, answer: false))
    let snapshot = VoiceCommandTargetSnapshot(pid: 0, bundleID: "", appName: "", windowTitle: "", isSecure: false)
    let fake = ResolvedVoiceCommandModel.text(TextModelService(name: "Mock", provider: .deepSeek, apiKey: "mock", model: "mock"))
    let example = VoiceCommand(name: "打开备忘录", triggers: ["打开备忘录"], matchMode: .exact,
      aiMatchingEnabled: true, actionType: .openApp, actionConfig: .init(openApp: .init(bundleID: "com.apple.Notes")),
      confirmationPolicy: .always, confirmationPolicyCustomized: true)
    let url = tmpDir.appendingPathComponent("transaction.json")
    let store = VoiceCommandStore(fileURL: url)
    precondition(store.upsert(example))
    try! FileManager.default.moveItem(at: url, to: url.appendingPathExtension("backup"))
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    precondition(!store.setEnabled(false, for: example.id))
    precondition(!store.remove(id: example.id) && store.duplicate(id: example.id) == nil)
    precondition(store.commands == [example] && store.storageWarning != nil)
    try! FileManager.default.removeItem(at: url)
    precondition(store.upsert(example))
    precondition(store.storageWarning == nil)

    for matching in [true, false] {
      for answer in [true, false] {
        let ai = MockVoiceCommandAIRouter()
        let executor = MockVoiceCommandExecutor()
        let coordinator = VoiceCommandCoordinator(routing: { .init(matching: matching, answer: answer) },
          aiRouter: ai, executor: executor, commandsProvider: { [example] }, modelProvider: { fake })
        let id = UUID()
        var answered = false
        var notice = false
        coordinator.beginRecording(sessionID: id, targetSnapshot: snapshot)
        await coordinator.processFinalTranscript("一段未命中的测试文本", sessionID: id, targetSnapshot: snapshot,
          onStreamingQuickAskDelta: { _, _ in preconditionFailure() },
          onFinishWithQuickAsk: { _, _, _ in answered = true },
          onFinishWithNotice: { _, _, _ in notice = true }, onShowHUD: {})
        precondition(answered == answer && notice != answer && executor.count == 0)
        precondition(ai.routeCalls == (matching ? 1 : 0))
        if matching { precondition(ai.lastAllowAnswer == answer) }
      }
    }
    let ai = MockVoiceCommandAIRouter()
    let executor = MockVoiceCommandExecutor()
    let coordinator = VoiceCommandCoordinator(aiRouter: ai, executor: executor,
      commandsProvider: { store.commands }, modelProvider: { fake })
    let session = UUID()
    coordinator.beginRecording(sessionID: session, targetSnapshot: snapshot)
    await coordinator.processFinalTranscript("打开备忘录", sessionID: session, targetSnapshot: snapshot,
      onStreamingQuickAskDelta: { _, _ in }, onFinishWithQuickAsk: { _, _, _ in preconditionFailure() },
      onFinishWithNotice: { _, _, _ in }, onShowHUD: {})
    guard case .awaitingConfirmation = coordinator.hudState else { preconditionFailure() }
    let original = await coordinator.previewMatch(transcript: "打开备忘录", commands: [example], useAI: false)
    guard case .matched(let draft) = original.kind else { preconditionFailure() }
    var changed = example
    changed.actionConfig.openApp.bundleID = "com.apple.TextEdit"
    precondition(store.upsert(changed))
    var blocked = false
    coordinator.confirmPendingExecution(onFinishWithNotice: { _, failed, _ in blocked = failed }, onShowHUD: {})
    let staleTrial = await coordinator.trialRun(draft)
    guard case .failed = staleTrial.status else { preconditionFailure("stale trial executed") }
    precondition(blocked && executor.count == 0)

    var event = VoiceCommand(name: "日程", triggers: ["添加日程"], actionType: .builtIn,
      actionConfig: .init(builtIn: .init(kind: .addCalendarEvent)))
    let query = "添加日程下个月最后一个工作日下午两点复盘"
    _ = await coordinator.previewMatch(transcript: query, commands: [event], useAI: true)
    precondition(ai.extractCalls == 0)
    event.actionConfig.builtIn.assistSchedule = true
    ai.nextExtractResult = (["title":"复盘", "start":"2099-01-30 14:00", "minutes":"90"], [])
    let report = await coordinator.previewMatch(transcript: query, commands: [event], useAI: true)
    guard case .matched(let planned) = report.kind else { preconditionFailure("AI schedule failed") }
    precondition(planned.schedule?.durationMinutes == 90 && planned.requiresConfirmation && report.usedAI)
    ai.nextExtractResult = (["title":"复盘", "start":"2099-02-30 14:00"], [])
    let bad = await coordinator.previewMatch(transcript: query, commands: [event], useAI: true)
    if case .matched = bad.kind { preconditionFailure("invalid time accepted") }
    _ = await coordinator.previewMatch(transcript: "添加日程明天下午三点开会", commands: [event], useAI: true)
    precondition(ai.extractCalls == 2 && executor.count == 0)

    let start = ContinuousClock.now
    let outcome = await SubprocessRunner.run(executablePath: "/bin/sh",
      arguments: ["-c", "sleep 4 & echo started"], timeoutSeconds: 1)
    let elapsed = start.duration(to: .now)
    guard case .timedOut(let output, _) = outcome else { preconditionFailure("inherited pipe timeout") }
    precondition(output.contains("started") && elapsed < .seconds(2))
    let data = String(repeating: "x", count: 400000)
    let echo = await SubprocessRunner.run(executablePath: "/bin/cat", arguments: [], stdinText: data, timeoutSeconds: 5)
    guard case .exited(0, let result, _, true) = echo else { preconditionFailure("pipe transfer") }
    precondition(result.count == SubprocessRunner.maxCapturedBytes)
    let child = Task { await SubprocessRunner.run(executablePath: "/bin/sleep", arguments: ["3"]) }
    try? await Task.sleep(for: .milliseconds(60))
    child.cancel()
    let cancelled = await child.value
    precondition(cancelled == .cancelled)
    print("Phase 2 routing, stale action, AI time validation, failed write, pipes passed. Background timeout", elapsed)
  }

  @MainActor
  static func testGetNoteQueue(tmpDir: URL) async {
    func receipt(_ json: String, status: Int = 200) -> String? {
      try? GetNoteService.validatedNoteID(status: status, data: Data(json.utf8))
    }
    for bad in ["{}", "invalid", #"{"code":400,"message":"failed"}"#,
      #"{"success":false,"data":{"note_id":"19"}}"#, #"{"success":true,"data":{}}"#,
      #"{"success":true,"data":{"note_id":"0"}}"#, #"{"success":1,"data":{"note_id":"23"}}"#] {
      precondition(receipt(bad) == nil)
    }
    let good = #"{"success":true,"data":{"note_id":"1907975006118548200"}}"#
    precondition(receipt(good) == "1907975006118548200")
    precondition(receipt(good, status: 503) == nil)
    precondition(receipt(#"{"success":true,"data":{"note_id":19}}"#) == "19")
    let logFile = tmpDir.appending(path: "note-activity.json")
    let log = VoiceCommandActivity(file: logFile)
    let file = tmpDir.appendingPathComponent("queue.json")
    let auth = GetNoteQueue.Credentials(key: "dummy-secret", client: "dummy-client")
    let command = UUID()
    let text = "这是一条仅在隔离测试环境中存在的笔记"
    func enqueue(_ queue: GetNoteQueue) throws {
      try queue.enqueue(commandID: command, content: text, tags: ["测试"], topic: "123", credentials: auth, commandName: "记录到得到大脑")
    }
    func waitUntil(_ condition: () -> Bool) async {
      for _ in 0..<300 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
      }
      preconditionFailure("等待队列超时")
    }
    var sends = 0
    var titles = 0
    let waiting = tmpDir.appendingPathComponent("waiting.json")
    let interrupted = tmpDir.appendingPathComponent("interrupted.json")
    let queue = GetNoteQueue(file: file, resolve: { _ in auth }, title: { _ in
      titles += 1
      return "测试标题"
    }, send: { item, _ in
      precondition(item.content == text && item.title == "测试标题" && item.tags == ["测试"] && item.topic == "123")
      sends += 1
      if sends == 1 {
        try FileManager.default.copyItem(at: file, to: interrupted)
        throw URLError(.notConnectedToInternet)
      }
    }, retryDelays: [0.01], activity: log)
    try! enqueue(queue)
    precondition(log.entries.first?.status == "等待保存")
    try! FileManager.default.copyItem(at: file, to: waiting)
    let raw = try! String(contentsOf: file, encoding: .utf8)
    precondition(!raw.contains("dummy-secret") && !raw.contains("dummy-client") && raw.contains(text))
    let attrs = try! FileManager.default.attributesOfItem(atPath: file.path)
    precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    await waitUntil { queue.items.isEmpty }
    precondition(sends == 2 && titles == 1)
    precondition(log.entries.count == 1 && log.entries.first?.status == "已保存")
    let metadata = try! String(contentsOf: logFile, encoding: .utf8)
    precondition(!metadata.contains(text) && !metadata.contains("dummy-secret"))
    let cleared = try! String(contentsOf: file, encoding: .utf8)
    precondition(!cleared.contains(text))

    var resumed = 0
    let resume = GetNoteQueue(file: waiting, resolve: { _ in auth }, title: { _ in "恢复" },
      send: { _, _ in resumed += 1 })
    resume.start()
    await waitUntil { resume.items.isEmpty }
    precondition(resumed == 1)
    let uncertain = GetNoteQueue(file: interrupted, resolve: { _ in auth }, title: { _ in "恢复" },
      send: { _, _ in resumed += 1 })
    uncertain.start()
    try? await Task.sleep(for: .milliseconds(30))
    precondition(uncertain.items.first?.state == .uncertain && resumed == 1)
    try! uncertain.retry(uncertain.items[0].id)
    await waitUntil { uncertain.items.isEmpty }
    precondition(resumed == 2)

    var attempts = 0
    let timeout = GetNoteQueue(file: file, resolve: { _ in auth }, title: { _ in "测试" },
      send: { _, _ in attempts += 1; throw URLError(.timedOut) }, retryDelays: [0])
    try! enqueue(timeout)
    await waitUntil { timeout.items.first?.state == .uncertain }
    precondition(attempts == 1 && timeout.items[0].content == text)
    try! timeout.remove(timeout.items[0].id)
    let offline = GetNoteQueue(file: file, resolve: { _ in auth }, title: { _ in "测试" },
      send: { _, _ in attempts += 1; throw URLError(.cannotConnectToHost) }, retryDelays: [0, 0])
    try! enqueue(offline)
    await waitUntil { offline.items.first?.state == .failed }
    precondition(attempts == 4 && offline.items.first?.content == text)
    try! offline.remove(offline.items[0].id)
    var changed = false
    let account = GetNoteQueue(file: file, resolve: { _ in changed ? nil : auth },
      title: { _ in changed = true; return "测试" }, send: { _, _ in preconditionFailure() })
    try! enqueue(account)
    await waitUntil { account.items.first?.state == .failed }
    try! account.remove(account.items[0].id)
    // 凭据在入队前已失效时，正式执行不能使用旧凭据，显式草稿试运行仍可使用。
    var draftSends = 0
    let stale = GetNoteQueue(file: file, resolve: { _ in nil }, title: { _ in "测试" },
      send: { _, _ in draftSends += 1 })
    try! enqueue(stale)
    await waitUntil { stale.items.first?.state == .failed }
    precondition(draftSends == 0)
    try! stale.remove(stale.items[0].id)
    try! stale.enqueue(commandID: command, content: text, tags: [], topic: "", credentials: auth, isDraftTrial: true)
    await waitUntil { stale.items.isEmpty }
    precondition(draftSends == 1)
    try! Data("broken".utf8).write(to: file)
    let broken = GetNoteQueue(file: file, resolve: { _ in auth }, title: { _ in "" },
      send: { _, _ in preconditionFailure() })
    do { try enqueue(broken); preconditionFailure() } catch {}
    let original = try! String(contentsOf: file, encoding: .utf8)
    precondition(original == "broken" && broken.warning != nil)
    print("GetNoteQueue receipt, retry, restart, uncertainty and persistence tests passed")
  }

  @MainActor
  static func testGetNoteMigrationAndDiagnostics(tmpDir: URL) async {
    let url = tmpDir.appendingPathComponent("old-commands.json")
    let preset = VoiceCommandStoreCatalog.allPresets.first { $0.id == "util.save_getnote" }!
    var old = preset.materialize()
    old.enabled = true
    old.triggers = ["记录到得到大脑", "记到得到大脑", "得到大脑记录", "记一条笔记", "保存笔记"]
    old.actionConfig.builtIn.apiKey = "test-key"
    old.actionConfig.builtIn.clientID = "test-client"
    old.actionConfig.builtIn.defaultTags = ["自定义标签"]
    var custom = preset.materialize()
    custom.triggers = ["自定义"]
    let doc = VoiceCommandStoreDocument(version: 1, commands: [old, custom])
    try! JSONEncoder().encode(doc).write(to: url)
    let store = VoiceCommandStore(fileURL: url)
    var expected = old
    expected.triggers = preset.triggers
    precondition(store.commands == [expected, custom])
    precondition(VoiceCommandStore(fileURL: url).commands == store.commands)
    precondition(store.upsert(old))
    precondition(VoiceCommandStore(fileURL: url).commands == [old, custom])

    let log = VoiceCommandMissLog(url: tmpDir.appendingPathComponent("misses.json"))
    let ai = MockVoiceCommandAIRouter()
    let executor = MockVoiceCommandExecutor()
    let coordinator = VoiceCommandCoordinator(missLog: log, aiRouter: ai, executor: executor,
      commandsProvider: { [expected] })
    let snapshot = VoiceCommandTargetSnapshot(pid: 0, bundleID: "", appName: "", windowTitle: "", isSecure: false)
    let suffix = await coordinator.previewMatch(transcript: "明天开会，帮我保存到得到大脑",
      commands: [expected], useAI: false)
    guard case .matched(let note) = suffix.kind else { preconditionFailure() }
    precondition(suffix.explanation == "句尾触发词" && note.content == "明天开会")
    let denial = await coordinator.previewMatch(transcript: "不要保存到得到大脑",
      commands: [expected], useAI: false)
    guard case .blocked = denial.kind else { preconditionFailure() }
    precondition(executor.count == 0)
    let speech = await ContextCapture.capture(frontmostApp: nil, hotwords: ["个人热词"],
      commandWords: VoiceCommandHotwords(commands: [expected]), includeWindowContext: false)
    precondition(speech.hotwords.contains("得到大脑"))
    let script = VoiceCommand(name: "隔离测试", triggers: ["清空废纸篓"], matchMode: .exact,
      actionType: .runAppleScript,
      actionConfig: VoiceCommandActionConfig(runAppleScript: RunAppleScriptConfig(scriptBody: "return 1")),
      confirmationPolicy: .never, confirmationPolicyCustomized: true)
    let selected = try! VoiceCommandPreparer.prepare(command: script, matchSource: .ai,
      triggerWord: "", context: VoiceCommandRuntimeContext(), extractedParameters: [:], targetSnapshot: snapshot)
    precondition(selected.requiresConfirmation)
    for text in ["帮我保存到得到大脑", "请保存到得到大脑", "保存到得到大脑，嗯"] {
      let session = UUID()
      coordinator.beginRecording(sessionID: session, targetSnapshot: snapshot)
      var missing = false
      await coordinator.processFinalTranscript(text, sessionID: session, targetSnapshot: snapshot,
        onStreamingQuickAskDelta: { _, _ in }, onFinishWithQuickAsk: { _, _, _ in preconditionFailure() },
        onFinishWithNotice: { message, _, _ in missing = message.contains("笔记内容") }, onShowHUD: {})
      precondition(missing && executor.count == 0 && ai.routeCalls == 0)
    }
    let positive = UUID()
    coordinator.beginRecording(sessionID: positive, targetSnapshot: snapshot)
    await coordinator.processFinalTranscript("明天开会，帮我保存到得到大脑。", sessionID: positive,
      targetSnapshot: snapshot, onStreamingQuickAskDelta: { _, _ in },
      onFinishWithQuickAsk: { _, _, _ in preconditionFailure() },
      onFinishWithNotice: { _, _, _ in }, onShowHUD: {})
    precondition(executor.count == 1 && ai.routeCalls == 0)
    guard case .builtIn(.saveToGetNote, let body, _, _, _, let key, let client, let tags)
      = executor.executedActions[0].payload else { preconditionFailure() }
    precondition(body == "明天开会" && key == "test-key" && client == "test-client" && tags == ["自定义标签"])
    precondition(!FileManager.default.fileExists(atPath: log.url.path))

    let id = UUID()
    coordinator.beginRecording(sessionID: id, targetSnapshot: snapshot)
    let text = "明天开会，不要保存到得到大脑。"
    await coordinator.processFinalTranscript(text, sessionID: id, targetSnapshot: snapshot,
      onStreamingQuickAskDelta: { _, _ in }, onFinishWithQuickAsk: { _, _, _ in preconditionFailure() },
      onFinishWithNotice: { _, _, _ in }, onShowHUD: {})
    precondition(ai.routeCalls == 0 && executor.count == 1)
    precondition(log.read().contains(text) && log.read().contains("否定词"))
    precondition(!log.read().contains("test-key"))
    let attrs = try! FileManager.default.attributesOfItem(atPath: log.url.path)
    precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    for index in 1...20 { log.record("测试-\(index)", reason: "未命中") }
    precondition(!log.read().contains(text) && log.read().contains("测试-20"))
    try! log.clear()
    precondition(!FileManager.default.fileExists(atPath: log.url.path))
  }

  @MainActor
  static func testStorePersistenceAndCorruptRecovery(tmpDir: URL) async {
    let fileURL = tmpDir.appendingPathComponent("voice-commands.json")
    let store = VoiceCommandStore(fileURL: fileURL)
    precondition(store.commands.isEmpty)
    precondition(store.storageWarning == nil)

    // 保存全部动作类型并模拟重启后恢复
    let allActions: [VoiceCommand] = VoiceCommandActionType.allCases.map { type in
      var cfg = VoiceCommandActionConfig()
      switch type {
      case .builtIn:
        cfg.builtIn = BuiltInActionConfig(kind: .addReminder, targetName: "测试列表")
      case .openURL:
        cfg.openURL = OpenURLConfig(urlTemplate: "https://example.com/?q={{content}}", requireContent: true)
      case .openApp:
        cfg.openApp = OpenAppConfig(bundleID: "com.apple.TextEdit", appName: "文本编辑", appPath: "/System/Applications/TextEdit.app")
      case .openPath:
        cfg.openPath = OpenPathConfig(path: tmpDir.path, displayName: "tmp", isDirectory: true)
      case .runShortcut:
        cfg.runShortcut = RunShortcutConfig(shortcutIdentifier: "UUID-1234", shortcutName: "测试快捷指令")
      case .runAppleScript:
        cfg.runAppleScript = RunAppleScriptConfig(scriptBody: "return \"ok\"")
      case .runShellScript:
        cfg.runShellScript = RunShellScriptConfig(scriptBody: "echo ok")
      case .simulateKeystroke:
        cfg.simulateKeystroke = SimulateKeystrokeConfig(keyDisplay: "⌘A", keyCode: 0, modifiers: [.command])
      case .insertText:
        cfg.insertText = InsertTextConfig(textTemplate: "你好 {{content}}")
      }
      return VoiceCommand(name: "指令-\(type.rawValue)", triggers: ["触发\(type.rawValue)"], actionType: type, actionConfig: cfg)
    }

    for cmd in allActions {
      precondition(store.upsert(cmd))
    }
    precondition(store.commands.count == VoiceCommandActionType.allCases.count)

    // 模拟重启重新加载
    let reloaded = VoiceCommandStore(fileURL: fileURL)
    precondition(reloaded.commands.count == VoiceCommandActionType.allCases.count)
    for (orig, loaded) in zip(allActions, reloaded.commands) {
      precondition(orig == loaded)
    }

    // 复制指令：生成新 ID 且默认停用
    let copy = reloaded.duplicate(id: allActions[0].id)
    precondition(copy != nil)
    precondition(copy!.id != allActions[0].id)
    precondition(copy!.enabled == false)
    precondition(!reloaded.setEnabled(true, for: copy!.id))
    precondition(reloaded.command(id: copy!.id)?.enabled == false)
    precondition(reloaded.setEnabled(false, for: allActions[0].id))
    precondition(reloaded.setEnabled(true, for: copy!.id))

    // 损坏 JSON 保护：不覆盖原文件且给出告警
    let corruptURL = tmpDir.appendingPathComponent("corrupt-commands.json")
    let duplicate = VoiceCommandStoreDocument(version: 2, commands: [allActions[0], allActions[0]])
    let duplicateData = try! JSONEncoder().encode(duplicate)
    try! duplicateData.write(to: corruptURL)
    let blocked = VoiceCommandStore(fileURL: corruptURL)
    precondition(blocked.commands.isEmpty && blocked.storageWarning != nil && !blocked.upsert(allActions[0]))
    precondition((try? Data(contentsOf: corruptURL)) == duplicateData)
    let rawCorrupt = Data("{ not valid json !!!".utf8)
    try! rawCorrupt.write(to: corruptURL)
    let corruptStore = VoiceCommandStore(fileURL: corruptURL)
    precondition(corruptStore.storageWarning != nil)
    precondition(corruptStore.upsert(allActions[0]) == false)
    let afterBytes = try! Data(contentsOf: corruptURL)
    precondition(afterBytes == rawCorrupt)
  }

  static func testVoiceCommandModelSelection() {
    var askA = QuickAskService(name: "DeepSeek 问答 A", provider: .deepSeek, apiKey: "sk-a", model: "deepseek-v4-pro")
    askA.id = UUID()
    var askB = QuickAskService(name: "DeepSeek 问答 B", provider: .deepSeek, apiKey: "sk-b", model: "deepseek-flash")
    askB.id = UUID()
    var textC = TextModelService(name: "方舟文本 C", provider: .doubaoArk, apiKey: "ark-c", model: "doubao-lite")
    textC.id = UUID()

    var settings = AIServiceSettings(
      speechServices: [SpeechService()],
      textServices: [textC],
      quickAskServices: [askA, askB],
      selectedSpeechServiceID: nil,
      selectedTextServiceID: textC.id,
      selectedQuickAskServiceID: askA.id,
      voiceCommandModelSelection: .followQuickAsk
    )

    // 默认跟随快速问答模型 A
    precondition(settings.resolvedVoiceCommandModel() == .quickAsk(askA))

    // 切换快速问答模型到 B，语音指令自动跟随 B
    settings.selectedQuickAskServiceID = askB.id
    precondition(settings.resolvedVoiceCommandModel() == .quickAsk(askB))

    // 单独指定文本模型 C：不改变快速问答模型 B
    settings.voiceCommandModelSelection = .text(textC.id)
    precondition(settings.resolvedVoiceCommandModel() == .text(textC))
    precondition(settings.activeQuickAskService?.id == askB.id)

    // 切回跟随：立即回到当前快速问答模型 B
    settings.voiceCommandModelSelection = .followQuickAsk
    precondition(settings.resolvedVoiceCommandModel() == .quickAsk(askB))

    // 单独指定的服务被删除后，返回 .unavailable 绝不静默切换
    let deletedID = UUID()
    settings.voiceCommandModelSelection = .text(deletedID)
    if case .unavailable = settings.resolvedVoiceCommandModel() {
    } else {
      preconditionFailure("Deleted voice command model must return unavailable")
    }
  }

  static func testShortcutsLineParsing() {
    let normal = ShortcutsBridge.parseShortcutLine("保存到闪念贝壳 (12345678-ABCD-1234-ABCD-1234567890AB)")
    precondition(normal?.name == "保存到闪念贝壳")
    precondition(normal?.id == "12345678-ABCD-1234-ABCD-1234567890AB")

    let withParens = ShortcutsBridge.parseShortcutLine("快速记录 (个人) (AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE)", folder: "效率")
    precondition(withParens?.name == "快速记录 (个人)")
    precondition(withParens?.id == "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
    precondition(withParens?.folder == "效率")

    precondition(ShortcutsBridge.parseShortcutLine("") == nil)
  }

  static func testRealAppleScriptAndShellIsolation() async {
    let executor = SystemVoiceCommandExecutor()

    // A5 AppleScript：原样返回两个独立参数（含中文、双引号、单引号与换行），验证源码与数据严格隔离
    let asCmd = VoiceCommand(
      name: "AppleScript 回显",
      triggers: ["脚本"],
      actionType: .runAppleScript,
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            on run argv
              return (item 1 of argv) & "|" & (item 2 of argv)
            end run
            """,
          arguments: [
            VoiceCommandArgumentItem(label: "参数1", kind: .content),
            VoiceCommandArgumentItem(label: "参数2", kind: .fixed, value: "第二行\"引号'\n换行测试"),
          ],
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .showInHUD
        )
      )
    )
    let asPrepared = try! VoiceCommandPreparer.prepare(
      command: asCmd,
      matchSource: .local,
      triggerWord: "脚本",
      context: VoiceCommandRuntimeContext(content: "你好 \"世界\" '测试'"),
      extractedParameters: [:],
      targetSnapshot: nil
    )
    let asResult = await executor.execute(asPrepared)
    guard case .completed(_, let asOut) = asResult.status else {
      preconditionFailure("AppleScript execution failed: \(asResult.status)")
    }
    precondition(asOut == "你好 \"世界\" '测试'|第二行\"引号'\n换行测试")

    // A6 Shell (zsh & bash)：验证多行中文、参数顺序以及防命令注入（$(whoami) 与 `id` 必须原样输出不被执行！）
    for interpreter in [ShellInterpreter.zsh, ShellInterpreter.bash] {
      let shCmd = VoiceCommand(
        name: "Shell 回显",
        triggers: ["终端"],
        actionType: .runShellScript,
        actionConfig: VoiceCommandActionConfig(
          runShellScript: RunShellScriptConfig(
            sourceMode: .inline,
            interpreter: interpreter,
            scriptBody: """
              printf '%s::%s::%s' "$1" "$2" "$(cat)"
              """,
            arguments: [
              VoiceCommandArgumentItem(label: "首参", kind: .content),
              VoiceCommandArgumentItem(label: "次参", kind: .fixed, value: "中文\n多行"),
            ],
            stdinTemplate: "标准输入-{{content}}",
            timeoutSeconds: 10,
            waitForOutput: true,
            outputBehavior: .showInHUD
          )
        )
      )
      let dangerousInput = #"$(echo INJECTED) `id` "引号" '单引号'"#
      let shPrepared = try! VoiceCommandPreparer.prepare(
        command: shCmd,
        matchSource: .local,
        triggerWord: "终端",
        context: VoiceCommandRuntimeContext(content: dangerousInput),
        extractedParameters: [:],
        targetSnapshot: nil
      )
      let shResult = await executor.execute(shPrepared)
      guard case .completed(_, let shOut) = shResult.status else {
        preconditionFailure("Shell (\(interpreter.rawValue)) execution failed: \(shResult.status)")
      }
      precondition(shOut == "\(dangerousInput)::中文\n多行::标准输入-\(dangerousInput)")
    }
  }

  static func testRealErrorAndTimeoutCases(tmpDir: URL) async {
    let executor = SystemVoiceCommandExecutor()

    // Shell 非零退出返回可读错误
    let failSh = VoiceCommand(
      name: "非零退出",
      triggers: ["失败"],
      actionType: .runShellScript,
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: "echo 'boom-error' >&2; exit 42",
          timeoutSeconds: 5,
          waitForOutput: true,
          outputBehavior: .showInHUD
        )
      )
    )
    let failPrep = try! VoiceCommandPreparer.prepare(
      command: failSh, matchSource: .local, triggerWord: "失败",
      context: VoiceCommandRuntimeContext(), extractedParameters: [:], targetSnapshot: nil
    )
    let failRes = await executor.execute(failPrep)
    guard case .failed(let failMsg) = failRes.status else {
      preconditionFailure("Expected failed status for exit 42")
    }
    precondition(failMsg.contains("42") && failMsg.contains("boom-error"))

    // Shell 超时返回 .unknown（结果未知，不误报成功）
    let timeoutSh = VoiceCommand(
      name: "超时测试",
      triggers: ["超时"],
      actionType: .runShellScript,
      actionConfig: VoiceCommandActionConfig(
        runShellScript: RunShellScriptConfig(
          sourceMode: .inline,
          interpreter: .zsh,
          scriptBody: "sleep 5",
          timeoutSeconds: 1,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      )
    )
    let timeoutPrep = try! VoiceCommandPreparer.prepare(
      command: timeoutSh, matchSource: .local, triggerWord: "超时",
      context: VoiceCommandRuntimeContext(), extractedParameters: [:], targetSnapshot: nil
    )
    let timeoutRes = await executor.execute(timeoutPrep)
    guard case .unknown = timeoutRes.status else {
      preconditionFailure("Expected unknown status for timed-out shell script")
    }

    // AppleScript 语法错误返回可读失败
    let badAS = VoiceCommand(
      name: "语法错误",
      triggers: ["坏脚本"],
      actionType: .runAppleScript,
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: "this is not valid applescript {{{{",
          timeoutSeconds: 5
        )
      )
    )
    let badASPrep = try! VoiceCommandPreparer.prepare(
      command: badAS, matchSource: .local, triggerWord: "坏脚本",
      context: VoiceCommandRuntimeContext(), extractedParameters: [:], targetSnapshot: nil
    )
    let badASRes = await executor.execute(badASPrep)
    guard case .failed = badASRes.status else {
      preconditionFailure("Expected failed status for syntax error AppleScript")
    }

    // A3 文件不存在：返回失败且绝不误开其他同名文件
    let missingPathCmd = VoiceCommand(
      name: "缺失文件",
      triggers: ["打开缺失"],
      actionType: .openPath,
      actionConfig: VoiceCommandActionConfig(
        openPath: OpenPathConfig(
          path: tmpDir.appendingPathComponent("does-not-exist-12345.txt").path,
          displayName: "does-not-exist-12345.txt",
          isDirectory: false
        )
      )
    )
    let missingPrep = try! VoiceCommandPreparer.prepare(
      command: missingPathCmd, matchSource: .local, triggerWord: "打开缺失",
      context: VoiceCommandRuntimeContext(), extractedParameters: [:], targetSnapshot: nil
    )
    let missingRes = await executor.execute(missingPrep)
    guard case .failed(let msg) = missingRes.status, msg.contains("找不到") else {
      preconditionFailure("Expected missing path failure")
    }

    // A1 指定缺失浏览器返回明确失败
    let missingBrowserCmd = VoiceCommand(
      name: "缺失浏览器",
      triggers: ["搜"],
      actionType: .openURL,
      actionConfig: VoiceCommandActionConfig(
        openURL: OpenURLConfig(
          urlTemplate: "https://example.com/?q={{content}}",
          browserBundleID: "com.nonexistent.fakebrowser.xyz",
          browserName: "假浏览器"
        )
      )
    )
    let mbPrep = try! VoiceCommandPreparer.prepare(
      command: missingBrowserCmd, matchSource: .local, triggerWord: "搜",
      context: VoiceCommandRuntimeContext(content: "hello"), extractedParameters: [:], targetSnapshot: nil
    )
    let mbRes = await executor.execute(mbPrep)
    guard case .failed(let mbMsg) = mbRes.status, mbMsg.contains("假浏览器") else {
      preconditionFailure("Expected missing browser failure")
    }
  }

  @MainActor
  static func testPreparerSafetyAndMockCoordinator() async {
    let mockAI = MockVoiceCommandAIRouter()
    let mockExec = MockVoiceCommandExecutor()
    let coordinator = VoiceCommandCoordinator(routing: { .init(matching: true, answer: true) },
      aiRouter: mockAI, executor: mockExec, commandsProvider: { [] },
      modelProvider: { .unavailable("测试模型不可用") })

    let google = VoiceCommand(
      name: "谷歌搜索",
      triggers: ["谷歌", "谷歌搜索"],
      matchMode: .prefix,
      aiMatchingEnabled: true,
      actionType: .openURL,
      actionConfig: VoiceCommandActionConfig(
        openURL: OpenURLConfig(
          urlTemplate: "https://www.google.com/search?q={{content}}",
          requireContent: true,
          missingContentHint: "还缺少搜索内容"
        )
      )
    )

    // 1. 预览匹配绝不执行外部动作，纯本地匹配绝不调用文本模型
    let preview = await coordinator.previewMatch(
      transcript: "谷歌搜索，C++ 与 C# 的区别",
      commands: [google],
      useAI: false
    )
    guard case .matched(let prep) = preview.kind else {
      preconditionFailure("Expected local preview match")
    }
    precondition(prep.matchSource == .local)
    precondition(prep.requiresConfirmation == false)
    precondition(mockAI.routeCalls == 0)
    precondition(mockAI.extractCalls == 0)
    precondition(mockExec.count == 0)

    let unavailable = await coordinator.previewMatch(transcript: "帮我查资料", commands: [google], useAI: true)
    guard case .modelError("测试模型不可用") = unavailable.kind else {
      preconditionFailure("预览应使用与执行相同的模型配置")
    }

    // 2. 只说触发词缺少搜索内容 -> 提示缺失，不执行外部动作
    let missingPreview = await coordinator.previewMatch(
      transcript: "谷歌",
      commands: [google],
      useAI: false
    )
    guard case .missingParameter(_, let msg) = missingPreview.kind, msg == "还缺少搜索内容" else {
      preconditionFailure("Expected missingParameter for empty Google search")
    }
    precondition(mockExec.count == 0)

    // 3. 真实试运行调用一次执行器
    let trialRes = await coordinator.trialRun(prep)
    guard case .completed = trialRes.status else {
      preconditionFailure("Expected trial completion")
    }
    precondition(mockExec.count == 1)

    // 4. 关闭 AI 智能匹配的指令，在 AI 匹配测试中绝不发送给模型
    let localOnly = VoiceCommand(
      name: "本地专属",
      triggers: ["本地口令"],
      matchMode: .exact,
      aiMatchingEnabled: false,
      actionType: .openApp,
      actionConfig: VoiceCommandActionConfig(
        openApp: OpenAppConfig(bundleID: "com.apple.TextEdit", appName: "文本编辑")
      )
    )
    let aiOnlyReport = await coordinator.previewMatch(
      transcript: "帮我打开一下本地专属",
      commands: [localOnly],
      useAI: true
    )
    guard case .fallbackToQuickAsk = aiOnlyReport.kind else {
      preconditionFailure("Expected fallbackToQuickAsk when no AI-eligible commands exist")
    }
    precondition(mockAI.routeCalls == 0)
    precondition(mockExec.count == 1)

    // 5. 端到端模拟状态机：本地触发 + AI 提参仍属于本地命中（.aiOnly 不弹窗确认）、单次消费守卫、取消后不执行、无匹配进快速问答
    let volumeParam = VoiceCommandParameter(
      name: "volume", label: "音量", type: .integer, required: true, source: .aiExtract,
      minValue: 0, maxValue: 100
    )
    let volumeCmd = VoiceCommand(
      name: "调整音量",
      triggers: ["把音量调到"],
      matchMode: .prefix,
      aiMatchingEnabled: true,
      parameters: [volumeParam],
      actionType: .runAppleScript,
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: "on run argv\nreturn item 1 of argv\nend run",
          arguments: [VoiceCommandArgumentItem(kind: .parameter, value: "volume")]
        )
      ),
      confirmationPolicy: .aiOnly,
      confirmationPolicyCustomized: true
    )
    let aiConfirmedCmd = VoiceCommand(
      name: "打开备忘录",
      triggers: ["打开备忘录"],
      matchMode: .exact,
      aiMatchingEnabled: true,
      actionType: .openApp,
      actionConfig: VoiceCommandActionConfig(
        openApp: OpenAppConfig(bundleID: "com.apple.Notes", appName: "备忘录")
      ),
      confirmationPolicy: .aiOnly,
      confirmationPolicyCustomized: true
    )

    let flowAI = MockVoiceCommandAIRouter()
    let flowExec = MockVoiceCommandExecutor()
    let fakeModel = ResolvedVoiceCommandModel.text(
      TextModelService(name: "Mock", provider: .deepSeek, apiKey: "mock", model: "mock"))
    let flowCoord = VoiceCommandCoordinator(
      routing: { .init(matching: true, answer: true) },
      aiRouter: flowAI,
      executor: flowExec,
      commandsProvider: { [google, volumeCmd, aiConfirmedCmd] },
      modelProvider: { fakeModel }
    )
    let dummySnap = VoiceCommandTargetSnapshot(
      pid: 0, bundleID: "", appName: "", windowTitle: "", isSecure: false)

    // 5a. 纯本地搜索：0 次模型调用，1 次直接执行
    let s1 = UUID()
    flowCoord.beginRecording(sessionID: s1, targetSnapshot: dummySnap)
    await flowCoord.processFinalTranscript(
      "谷歌搜索 Swift",
      sessionID: s1,
      targetSnapshot: dummySnap,
      onStreamingQuickAskDelta: { _, _ in },
      onFinishWithQuickAsk: { _, _, _ in preconditionFailure("Should not fallback to Quick Ask") },
      onFinishWithNotice: { _, _, _ in },
      onShowHUD: {}
    )
    precondition(flowAI.routeCalls == 0 && flowAI.extractCalls == 0)
    precondition(flowExec.count == 1)

    // 5b. 本地命中 + AI 提取参数 + confirmationPolicy == .aiOnly：仍属本地命中，不弹窗直接执行，且只调 extractParameters 不调 routeOrAnswer
    flowAI.nextExtractResult = (["volume": "30"], [])
    let s2 = UUID()
    flowCoord.beginRecording(sessionID: s2, targetSnapshot: dummySnap)
    await flowCoord.processFinalTranscript(
      "把音量调到百分之三十",
      sessionID: s2,
      targetSnapshot: dummySnap,
      onStreamingQuickAskDelta: { _, _ in },
      onFinishWithQuickAsk: { _, _, _ in preconditionFailure("Should not fallback") },
      onFinishWithNotice: { _, _, _ in },
      onShowHUD: {}
    )
    precondition(flowAI.routeCalls == 0 && flowAI.extractCalls == 1)
    precondition(flowExec.count == 2)

    // 5c. AI 命中 + confirmationPolicy == .aiOnly：进入确认态（0 执行），连续两次点击确认只执行一次（单次消费守卫）
    flowAI.nextRouteDecision = .selectCommand(
      commandID: aiConfirmedCmd.id, content: "", parameters: [:])
    let s3 = UUID()
    flowCoord.beginRecording(sessionID: s3, targetSnapshot: dummySnap)
    await flowCoord.processFinalTranscript(
      "帮我把笔记软件开一下",
      sessionID: s3,
      targetSnapshot: dummySnap,
      onStreamingQuickAskDelta: { _, _ in },
      onFinishWithQuickAsk: { _, _, _ in preconditionFailure("Should not fallback") },
      onFinishWithNotice: { _, _, _ in },
      onShowHUD: {}
    )
    precondition(flowAI.routeCalls == 1)
    precondition(flowExec.count == 2)
    if case .awaitingConfirmation = flowCoord.hudState {
    } else {
      preconditionFailure("Expected awaitingConfirmation state")
    }
    flowCoord.confirmPendingExecution(onFinishWithNotice: { _, _, _ in }, onShowHUD: {})
    flowCoord.confirmPendingExecution(onFinishWithNotice: { _, _, _ in }, onShowHUD: {})
    try? await Task.sleep(for: .milliseconds(80))
    precondition(flowExec.count == 3)

    // 5d. 等待确认时取消 -> 0 新增执行，再调确认也不触发
    let s4 = UUID()
    flowCoord.beginRecording(sessionID: s4, targetSnapshot: dummySnap)
    await flowCoord.processFinalTranscript(
      "再开一下笔记软件",
      sessionID: s4,
      targetSnapshot: dummySnap,
      onStreamingQuickAskDelta: { _, _ in },
      onFinishWithQuickAsk: { _, _, _ in },
      onFinishWithNotice: { _, _, _ in },
      onShowHUD: {}
    )
    flowCoord.cancelSession()
    flowCoord.confirmPendingExecution(onFinishWithNotice: { _, _, _ in }, onShowHUD: {})
    try? await Task.sleep(for: .milliseconds(50))
    precondition(flowExec.count == 3)

    // 5e. 无匹配 -> 自动进入快速问答，0 新增执行
    flowAI.nextRouteDecision = .noMatch
    var enteredQuickAsk = false
    let s5 = UUID()
    flowCoord.beginRecording(sessionID: s5, targetSnapshot: dummySnap)
    await flowCoord.processFinalTranscript(
      "什么是费曼学习法",
      sessionID: s5,
      targetSnapshot: dummySnap,
      onStreamingQuickAskDelta: { _, _ in },
      onFinishWithQuickAsk: { q, _, _ in
        enteredQuickAsk = (q == "什么是费曼学习法")
      },
      onFinishWithNotice: { _, _, _ in },
      onShowHUD: {}
    )
    precondition(enteredQuickAsk)
    precondition(flowExec.count == 3)
  }
}
