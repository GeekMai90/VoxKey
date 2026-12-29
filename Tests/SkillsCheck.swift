import Foundation

@main struct SkillsCheck {
  static func main() {
    let domain = "test.VoxKey." + UUID().uuidString
    let prefs = UserDefaults(suiteName: domain)!
    defer { prefs.removePersistentDomain(forName: domain) }

    // 1. 验证旧版 prompts 与全局开关无损迁移为「默认模式 + 自定义模式」
    prefs.set(["*": "默认润色", "com.example.a": "旧提示词"], forKey: "prompts")
    prefs.set(false, forKey: CJKSpacing.enabledKey)
    prefs.set(12, forKey: ShortDictation.key)

    var store = ModeStoreModel.load(prefs)
    precondition(store.modes.first?.isDefault == true)
    precondition(store.defaultMode.name == "默认模式")
    precondition(store.defaultMode.prompt == "默认润色")
    precondition(store.defaultMode.cjkSpacingEnabled == false)
    precondition(store.defaultMode.shortDictationThreshold == 12)
    precondition(store.resolveInitial(app: "com.example.a").prompt == "旧提示词")
    precondition(store.resolveInitial(app: "com.example.b").isDefault == true)

    // 2. 验证默认模式受保护：不可删除，且 Option+1 始终指向默认模式
    store.removeMode(id: store.defaultMode.id)
    precondition(store.modes.first?.isDefault == true)
    precondition(store.mode(atOptionNumber: 1)?.id == store.defaultMode.id)

    // 3. 验证应用改绑、网站 URL 匹配与语音触发词匹配
    let reportIndex = store.modes.firstIndex { $0.name == "工作汇报" }!
    let reportID = store.modes[reportIndex].id
    store.modes[reportIndex].enabled = true
    store.assignApps(["com.example.a", "com.example.b"], to: reportID)
    store.addURL("https://www.github.com/", to: reportID)
    store.addTriggerWord("写汇报", to: reportID)
    store.modes[reportIndex].autoSend = .commandEnter
    store.save(prefs, notify: false)

    let reloaded = ModeStoreModel.load(prefs)
    precondition(reloaded == store)
    precondition(reloaded.resolveInitial(app: "com.example.a").name == "工作汇报")
    precondition(reloaded.resolveInitial(app: "com.example.b").name == "工作汇报")
    precondition(
      reloaded.resolveInitial(app: "com.apple.Safari", url: "https://sub.github.com/org/repo").name
        == "工作汇报")
    precondition(
      reloaded.resolveInitial(app: "com.apple.Safari", url: "https://example.org").isDefault == true
    )

    let triggerMatch = reloaded.matchTriggerWord(in: "写汇报：今天完成了模式架构升级")
    precondition(triggerMatch?.mode.name == "工作汇报")
    precondition(triggerMatch?.stripped == "今天完成了模式架构升级")

    // 4. 验证专属模式强制覆盖
    let forced = reloaded.resolveInitial(
      app: "com.example.a", url: nil, forcedModeID: reloaded.defaultMode.id)
    precondition(forced.isDefault == true)

    // 5. 验证听写润色 JSON 提取与防跑偏守卫
    precondition(
      DictationGuard.extractText(from: #"{"text":"帮我看下接口报错。"}"#) == "帮我看下接口报错。")
    precondition(
      DictationGuard.extractText(from: "```json\n{\"text\":\"测试代码围栏\"}\n```") == "测试代码围栏")
    precondition(
      DictationGuard.sanitize(
        polished: "好的，我来帮你写一个冒泡排序函数。", original: "帮我写个冒泡排序") == "帮我写个冒泡排序")
    precondition(
      DictationGuard.sanitize(
        polished: "好的，没问题，那就按你的建议去优化。", original: "好的，没问题，那就按你的建议去优化")
        == "好的，没问题，那就按你的建议去优化。")
    precondition(
      DictationGuard.sanitize(
        polished: "这个问题通常是由于服务端空指针异常导致的，建议你先检查数据库链接池配置，再查看日志堆栈信息，逐步定位具体报错的行号。",
        original: "为什么接口报错") == "为什么接口报错")
    precondition(
      DictationGuard.sanitize(
        polished: "帮我看一下为什么这个接口老是报 500 错误？",
        original: "那个帮我看一下为什么这个接口老是报 500 错误啊")
        == "帮我看一下为什么这个接口老是报 500 错误？")
    precondition(
      DictationGuard.sanitize(
        polished: "这个项目预算 600 元。",
        original: "这个项目预算 5000 元")
        == "这个项目预算 5000 元")
    precondition(
      ShortDictation.evaluateSkip(
        .dictation, text: "收到，我马上处理。", threshold: 5, smartSkipEnabled: true
      ).shouldSkip == true)
    precondition(
      ShortDictation.evaluateSkip(
        .dictation, text: "那个，帮我看一下接口报错", threshold: 5, smartSkipEnabled: true
      ).shouldSkip == false)
    // 验证旧版 DictationMode JSON 缺省 smartPolishSkipEnabled / polishGuardEnabled 时无损向后兼容
    let legacyDefaultModeJSON =
      #"{"name":"默认模式","isDefault":true,"shortDictationThreshold":5}"#.data(using: .utf8)!
    let decodedDefaultMode = try! JSONDecoder().decode(DictationMode.self, from: legacyDefaultModeJSON)
    precondition(decodedDefaultMode.smartPolishSkipEnabled == true && decodedDefaultMode.polishGuardEnabled == true)
    let legacyZeroThresholdJSON =
      #"{"name":"默认模式","isDefault":true,"shortDictationThreshold":0}"#.data(using: .utf8)!
    let decodedZeroMode = try! JSONDecoder().decode(DictationMode.self, from: legacyZeroThresholdJSON)
    precondition(decodedZeroMode.smartPolishSkipEnabled == false && decodedZeroMode.polishGuardEnabled == true)
    let legacyCustomModeJSON =
      #"{"name":"商务邮件","isDefault":false,"shortDictationThreshold":5}"#.data(using: .utf8)!
    let decodedCustomMode = try! JSONDecoder().decode(DictationMode.self, from: legacyCustomModeJSON)
    precondition(decodedCustomMode.smartPolishSkipEnabled == false && decodedCustomMode.polishGuardEnabled == true)

    // 6. 验证 PromptVariable 占位符解析、标签替换与 XML 隔离装盒
    let sampleTemplate = "请整理 {{transcript}}，参考 {{screen_context}} 与 {{vocabulary}}。"
    let vars = PromptVariable.variables(in: sampleTemplate)
    precondition(vars == [.transcript, .screen, .vocabulary])
    let sysText = PromptVariable.referencingTags(in: sampleTemplate)
    precondition(sysText == "请整理 <TRANSCRIPT>，参考 <SCREEN> 与 <VOCABULARY>。")
    let userMsg = PromptVariable.userMessage(
      transcript: "用 Swift 写个 <Tag>",
      referencing: vars,
      context: [.screen: "Xcode — VoxKey", .vocabulary: "VoxKey\nDeepSeek", .clipboard: "不应发送"]
    )
    precondition(userMsg.contains("<VOCABULARY>\nVoxKey\nDeepSeek\n</VOCABULARY>"))
    precondition(userMsg.contains("<SCREEN>\nXcode — VoxKey\n</SCREEN>"))
    precondition(userMsg.contains("<TRANSCRIPT>\n用 Swift 写个 &lt;Tag&gt;\n</TRANSCRIPT>"))
    precondition(!userMsg.contains("<CLIPBOARD>"))

    // 7. 验证提示词库内置默认保护与模式关联
    var library = PromptLibraryModel.load(prefs)
    let defaultPromptID = library.defaultPrompt.id
    library.remove(id: defaultPromptID)
    precondition(library.prompt(id: defaultPromptID) != nil)
    let addedPrompt = library.add(title: "选中改写", content: "改写 {{selected_text}} 按 {{transcript}}")
    precondition(addedPrompt.transformsExternalText == true)
    library.save(prefs, notify: false)
    let reloadedLib = PromptLibraryModel.load(prefs)
    precondition(reloadedLib.prompt(id: addedPrompt.id)?.title == "选中改写")

    // 8. 验证词典替换规则：最长匹配优先、禁用规则跳过、别名与规则去重
    let dictEntries = [
      DictionaryEntry(word: "VoxKey", aliases: ["伏克斯", "vox key"]),
      DictionaryEntry(word: "DeepSeek", aliases: ["深度求索"]),
    ]
    let dictRules = [
      ReplacementRule(from: "伏克斯输入法", to: "VoxKey 输入法", enabled: true),
      ReplacementRule(from: "深度求索", to: "不应覆盖的禁用规则", enabled: false),
    ]
    let replaced = DictionaryStore.applyReplacements(
      to: "我今天用了伏克斯输入法和深度求索，vox key 很好用。",
      entries: dictEntries,
      rules: dictRules
    )
    precondition(replaced == "我今天用了VoxKey 输入法和DeepSeek，VoxKey 很好用。")

    // 8b. 验证词典防止链式二次替换与下划线/连字符 ASCII 词边界
    let chainRules = [
      ReplacementRule(from: "alpha", to: "beta", enabled: true),
      ReplacementRule(from: "beta", to: "gamma", enabled: true),
      ReplacementRule(from: "id", to: "ID", enabled: true),
    ]
    let chainReplaced = DictionaryStore.applyReplacements(
      to: "alpha user_id my-id id",
      entries: [],
      rules: chainRules
    )
    precondition(chainReplaced == "beta user_id my-id ID")

    // 8c. 验证英文触发词边界不误切单词，以及带“已复制”后缀的历史记录仍需要恢复
    var triggerStore = ModeStoreModel()
    var codeMode = DictationMode(name: "编程", triggerWords: ["code"])
    codeMode.enabled = true
    triggerStore.modes.append(codeMode)
    precondition(triggerStore.matchTriggerWord(in: "codebase 排查") == nil)
    let matchedTrigger = triggerStore.matchTriggerWord(in: "code 帮我排查")
    precondition(matchedTrigger?.mode.id == codeMode.id && matchedTrigger?.stripped == "帮我排查")

    var copiedHistory = HistoryEntry(action: .dictation, original: "测试", output: "测试")
    copiedHistory.insertion = "未能确认（已复制）"
    precondition(copiedHistory.needsRecovery == true && copiedHistory.status == "未能确认（已复制）")

    // 8d. 验证词典按模式过滤、置顶/上下文/近期频次衰减与新词保护、旧数据兼容解码
    let codingModeID = UUID()
    let chatModeID = UUID()
    let now = Date()
    let oldDate = now.addingTimeInterval(-90 * 86_400)
    let recentDate = now.addingTimeInterval(-1 * 86_400)
    let scopedEntries = [
      DictionaryEntry(word: "OldUnused", createdAt: oldDate, useCount: 0),
      DictionaryEntry(word: "OldFrequent", createdAt: oldDate, useCount: 10, lastUsedAt: oldDate),
      DictionaryEntry(word: "RecentFrequent", createdAt: oldDate, useCount: 6, lastUsedAt: recentDate),
      DictionaryEntry(word: "FreshWord", createdAt: recentDate, useCount: 0),
      DictionaryEntry(word: "PinnedWord", createdAt: oldDate, pinned: true, useCount: 0),
      DictionaryEntry(word: "SwiftUI", createdAt: oldDate, modeIDs: [codingModeID], useCount: 3, lastUsedAt: recentDate),
      DictionaryEntry(word: "ChatOnly", createdAt: recentDate, modeIDs: [chatModeID], useCount: 5, lastUsedAt: recentDate),
    ]
    let codingRanked = DictionaryStore.prioritizedEntries(
      from: scopedEntries,
      forMode: codingModeID,
      matchingContext: ["正在编辑 OldUnused 文件"],
      now: now
    ).map(\.word)
    precondition(!codingRanked.contains("ChatOnly"))
    precondition(codingRanked.first == "PinnedWord")
    precondition(codingRanked[1] == "OldUnused")
    precondition(codingRanked.firstIndex(of: "RecentFrequent")! < codingRanked.firstIndex(of: "OldFrequent")!)
    precondition(codingRanked.firstIndex(of: "FreshWord")! < codingRanked.firstIndex(of: "OldFrequent")!)

    let legacyEntryJSON = #"{"word":"LegacyTerm"}"#.data(using: .utf8)!
    let decodedLegacy = try! JSONDecoder().decode(DictionaryEntry.self, from: legacyEntryJSON)
    precondition(decodedLegacy.word == "LegacyTerm" && !decodedLegacy.pinned && decodedLegacy.modeIDs.isEmpty && decodedLegacy.useCount == 0)

    // 9. 验证 OverviewStats 统计、跨天连续天数与断档最长连续天数
    let cal = Calendar.current
    let baseToday = cal.startOfDay(for: Date())
    let d1 = cal.date(byAdding: .day, value: -1, to: baseToday)!
    let d2 = cal.date(byAdding: .day, value: -2, to: baseToday)!
    let d5 = cal.date(byAdding: .day, value: -5, to: baseToday)!
    let d6 = cal.date(byAdding: .day, value: -6, to: baseToday)!
    let d7 = cal.date(byAdding: .day, value: -7, to: baseToday)!
    let sampleHistory = [
      HistoryEntry(date: d1, action: .dictation, original: "昨天十个字测试一下吧", output: "昨天十个字测试一下吧", duration: 6.0),
      HistoryEntry(date: d2, action: .dictation, original: "前天五个字", output: "前天五个字", duration: 4.0),
      HistoryEntry(date: d5, action: .dictation, original: "旧记录一", output: "旧记录一", duration: 2.0),
      HistoryEntry(date: d6, action: .dictation, original: "旧记录二", output: "旧记录二", duration: 2.0),
      HistoryEntry(date: d7, action: .dictation, original: "旧记录三", output: "旧记录三", duration: 2.0),
    ]
    let overview = OverviewStats(entries: sampleHistory, today: baseToday)
    precondition(overview.totalChars == 27)
    precondition(overview.activeDays == 5)
    precondition(overview.currentStreak == 2)  // 昨天和前天连续，今天尚未说话仍保持 2 天
    precondition(overview.longestStreak == 3)  // d7-d6-d5 连续 3 天
    precondition(overview.totalDuration == 16.0)
    precondition(overview.averageSpeed > 0)

    // 10. 验证快速问答多轮上下文拼接、窗口裁剪、错误轮次跳过与 ChatGPT Responses 负载格式
    let singleTurn = QuickAskPrompts.conversationMessages(
      history: [], currentQuestion: "Swift 6 怎么处理并发", currentFromVoice: true)
    precondition(singleTurn.count == 1)
    precondition(singleTurn[0].role == .user && singleTurn[0].text.hasPrefix("以下为语音转写内容：\n"))

    let selectionTurn = QuickAskPrompts.conversationMessages(
      history: [],
      currentQuestion: "这段报错什么意思",
      selectedText: "fatal error: index out of range",
      currentFromVoice: true
    )
    precondition(selectionTurn.count == 1)
    precondition(selectionTurn[0].text.contains("<SELECTED_TEXT>\nfatal error: index out of range\n</SELECTED_TEXT>"))
    precondition(selectionTurn[0].text.contains("这段报错什么意思"))

    // 追问时第一轮若附带选区，历史消息中保留该选区上下文
    let followUpAfterSelection = QuickAskPrompts.conversationMessages(
      history: [
        QuickAskTurn(
          question: "这段报错什么意思",
          contextSnippet: "fatal error: index out of range",
          answer: "数组越界。"
        )
      ],
      currentQuestion: "怎么修复",
      currentFromVoice: false
    )
    precondition(followUpAfterSelection.count == 3)
    precondition(followUpAfterSelection[0].text.contains("<SELECTED_TEXT>"))
    precondition(followUpAfterSelection[2].text == "怎么修复")

    let pastTurns: [QuickAskTurn] = [
      QuickAskTurn(question: "Q1", answer: "A1"),
      QuickAskTurn(question: "Q_err", answer: "", error: "超时"),
      QuickAskTurn(question: "Q2", answer: "A2"),
      QuickAskTurn(question: "Q3", answer: "A3"),
      QuickAskTurn(question: "Q4", answer: "A4"),
    ]
    let multiTurn = QuickAskPrompts.conversationMessages(
      history: pastTurns,
      currentQuestion: "继续举个例子",
      currentFromVoice: false,
      maxHistoryTurns: 2
    )
    // 跳过失败轮次，且仅保留最近 2 轮有效历史（Q3/A3, Q4/A4）+ 当前追问
    precondition(multiTurn.count == 5)
    precondition(multiTurn[0] == QuickAskMessage(role: .user, text: "Q3"))
    precondition(multiTurn[1] == QuickAskMessage(role: .assistant, text: "A3"))
    precondition(multiTurn[2] == QuickAskMessage(role: .user, text: "Q4"))
    precondition(multiTurn[3] == QuickAskMessage(role: .assistant, text: "A4"))
    precondition(multiTurn[4] == QuickAskMessage(role: .user, text: "继续举个例子"))

    let encodedResponses = ChatGPTQuickAskProviderAdapter.encodeResponsesInput(multiTurn)
    precondition(encodedResponses.count == 5)
    let userParts = encodedResponses[0]["content"] as? [[String: String]]
    let assistantParts = encodedResponses[1]["content"] as? [[String: String]]
    precondition(userParts?.first?["type"] == "input_text")
    precondition(assistantParts?.first?["type"] == "output_text")

    // 11. 验证选区语音编辑动作编码与历史记录 selectedSource 向后兼容解码
    let editEntry = HistoryEntry(
      action: .editSelection,
      original: "改得更正式一点",
      selectedSource: "明天下午三点开会",
      output: "您好，明天下午三点我们将召开会议。"
    )
    let encodedEdit = try! JSONEncoder().encode(editEntry)
    let decodedEdit = try! JSONDecoder().decode(HistoryEntry.self, from: encodedEdit)
    precondition(decodedEdit.action == .editSelection)
    precondition(decodedEdit.selectedSource == "明天下午三点开会")
    precondition(decodedEdit.output == "您好，明天下午三点我们将召开会议。")
    let legacyHistoryJSON =
      #"{"id":"00000000-0000-0000-0000-000000000001","date":0,"action":"dictation","original":"旧原文","output":"旧结果"}"#
      .data(using: .utf8)!
    let decodedLegacyHistory = try! JSONDecoder().decode(HistoryEntry.self, from: legacyHistoryJSON)
    precondition(decodedLegacyHistory.selectedSource == nil && decodedLegacyHistory.output == "旧结果")
    precondition(decodedLegacyHistory.boundaryDraft == nil)
    precondition(decodedLegacyHistory.attempts == nil)
    var retried = HistoryEntry(action: .dictation, speechTime: 22, total: 22, failure: "首次失败")
    let metrics = SpeechDiagnostics()
    metrics.retrying()
    retried.record(.live, elapsed: 22, succeeded: false, trace: metrics)
    retried.failure = nil
    retried.total = 38
    retried.original = "重试成功"
    retried.output = retried.original
    retried.record(.replay, elapsed: 38, succeeded: true, inserted: true)
    let restored = try! JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(retried))
    let attempts = restored.attempts!
    precondition(attempts.count == 2 && attempts[0].kind == .live && !attempts[0].recognized)
    precondition(attempts[0].metrics?.automaticRetries == 1 && !attempts[0].produced)
    precondition(attempts[1].produced && attempts[1].inserted == true)
    precondition(attempts.map(\.seconds).reduce(0,+) == 60)
    let draft = HistoryEntry(action: .dictation, failure: "分段未确认", boundaryDraft: "前文【待核对】后文")
    let saved = try! JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(draft))
    precondition(saved.boundaryDraft == draft.boundaryDraft && saved.needsRecovery)
    precondition(saved.original.isEmpty && saved.output.isEmpty && saved.status == "分段待核对")

    print("模式迁移、提示词库、变量装盒、路由、防跑偏、词典替换、多轮问答、选区编辑及概览统计测试全部通过")
  }
}
