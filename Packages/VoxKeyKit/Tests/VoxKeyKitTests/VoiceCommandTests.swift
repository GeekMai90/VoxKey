import Foundation
import Testing
@testable import VoxKeyKit

@Suite("VoiceCommand Models & Confirmation Policies")
struct VoiceCommandModelsTests {
  @Test("第 1.4 节：八种动作与 URL Scheme 的默认确认策略及六种组合")
  func defaultConfirmationPoliciesAndSixCombinations() {
    #expect(VoiceCommandActionType.openURL.defaultConfirmationPolicy(isURLScheme: false) == .never)
    #expect(VoiceCommandActionType.openURL.defaultConfirmationPolicy(isURLScheme: true) == .aiOnly)
    #expect(VoiceCommandActionType.openApp.defaultConfirmationPolicy() == .never)
    #expect(VoiceCommandActionType.openPath.defaultConfirmationPolicy() == .never)
    #expect(VoiceCommandActionType.insertText.defaultConfirmationPolicy() == .aiOnly)
    #expect(VoiceCommandActionType.simulateKeystroke.defaultConfirmationPolicy() == .aiOnly)
    #expect(VoiceCommandActionType.runShortcut.defaultConfirmationPolicy() == .always)
    #expect(VoiceCommandActionType.runAppleScript.defaultConfirmationPolicy() == .always)
    #expect(VoiceCommandActionType.runShellScript.defaultConfirmationPolicy() == .always)

    // 六种组合：3 档确认策略 × 2 种命中方式（本地/AI）
    #expect(VoiceCommandConfirmationPolicy.never.requiresConfirmation(matchSource: .local) == false)
    #expect(VoiceCommandConfirmationPolicy.never.requiresConfirmation(matchSource: .ai) == false)
    #expect(VoiceCommandConfirmationPolicy.aiOnly.requiresConfirmation(matchSource: .local) == false)
    #expect(VoiceCommandConfirmationPolicy.aiOnly.requiresConfirmation(matchSource: .ai) == true)
    #expect(VoiceCommandConfirmationPolicy.always.requiresConfirmation(matchSource: .local) == true)
    #expect(VoiceCommandConfirmationPolicy.always.requiresConfirmation(matchSource: .ai) == true)
  }

  @Test("所有新建指令默认开启 AI 智能匹配；停用或未知动作类型不可执行且不进入 AI 候选")
  func defaultsAndUnknownActionProtection() throws {
    for action in VoiceCommandActionType.allCases {
      let cmd = VoiceCommand(name: action.title, triggers: ["测试"], actionType: action)
      #expect(cmd.aiMatchingEnabled == true)
      #expect(cmd.isExecutable == true)
      #expect(cmd.isEligibleForAIMatching == true)
    }

    // 模拟未来版本未知动作类型：解码不崩溃、保留原值、阻止执行与 AI 匹配
    let futureJSON = """
      {
        "version": 1,
        "commands": [
          {
            "id": "11111111-1111-1111-1111-111111111111",
            "name": "未来动作",
            "enabled": true,
            "triggers": ["未来"],
            "aiMatchingEnabled": true,
            "actionType": "httpRequestFutureV2",
            "actionConfig": {}
          }
        ]
      }
      """
    let doc = try JSONDecoder().decode(VoiceCommandStoreDocument.self, from: Data(futureJSON.utf8))
    #expect(doc.commands.count == 1)
    let cmd = doc.commands[0]
    #expect(cmd.hasUnknownAction == true)
    #expect(cmd.unknownActionTypeRaw == "httpRequestFutureV2")
    #expect(cmd.isExecutable == false)
    #expect(cmd.isEligibleForAIMatching == false)

    // 重新编码仍保留原未知动作类型名，不被默认值覆盖
    let reencoded = try JSONEncoder().encode(doc)
    let redecoded = try JSONDecoder().decode(VoiceCommandStoreDocument.self, from: reencoded)
    #expect(redecoded.commands[0].unknownActionTypeRaw == "httpRequestFutureV2")
  }

  @Test("复制指令生成新 UUID 并默认停用副本")
  func duplicationDisablesCopy() {
    let original = VoiceCommand(
      name: "谷歌搜索",
      enabled: true,
      triggers: ["谷歌"],
      actionType: .openURL
    )
    let copy = original.duplicated()
    #expect(copy.id != original.id)
    #expect(copy.enabled == false)
    #expect(copy.name.contains("副本"))
  }
}

@Suite("VoiceCommand Local Matcher")
struct VoiceCommandMatcherTests {
  @Test("最长前缀优先、剥离分隔符并保留内部标点与大小写")
  func longestPrefixAndPreservation() {
    let google = VoiceCommand(
      name: "谷歌搜索",
      triggers: ["谷歌", "Google", "谷歌搜索"],
      matchMode: .prefix,
      actionType: .openURL
    )

    let hit = VoiceCommandMatcher.matchLocal(
      transcript: "谷歌搜索，C++ 与 C# 的区别",
      commands: [google]
    )
    guard case .matched(let m) = hit else {
      Issue.record("Expected matched")
      return
    }
    #expect(m.triggerWord == "谷歌搜索")
    #expect(m.content == "C++ 与 C# 的区别")

    let enHit = VoiceCommandMatcher.matchLocal(
      transcript: "google Swift 6 concurrency",
      commands: [google]
    )
    guard case .matched(let m2) = enHit else {
      Issue.record("Expected matched for case-insensitive English prefix")
      return
    }
    #expect(m2.triggerWord == "Google")
    #expect(m2.content == "Swift 6 concurrency")
  }

  @Test("英文单词边界、中文无空格连续输入、整句忽略句末标点与反例")
  func wordBoundaryExactAndCounterExamples() {
    let codeCmd = VoiceCommand(
      name: "搜索代码", triggers: ["code"], matchMode: .prefix, actionType: .openURL)
    let wechatCmd = VoiceCommand(
      name: "打开微信", triggers: ["打开微信"], matchMode: .exact, actionType: .openApp)
    let zhPrefix = VoiceCommand(
      name: "谷歌搜索", triggers: ["谷歌"], matchMode: .prefix, actionType: .openURL)
    let disabledCmd = VoiceCommand(
      name: "已停用", enabled: false, triggers: ["锁屏"], matchMode: .exact, actionType: .runShellScript)

    // 英文单词边界："code" 不能误匹配 "codebase"
    #expect(VoiceCommandMatcher.matchLocal(transcript: "codebase", commands: [codeCmd]) == .noMatch)
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "code search", commands: [codeCmd])
    {
      #expect(hit.content == "search")
    } else {
      Issue.record("Expected match for 'code search'")
    }

    // 中文连续输入无需空格
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "谷歌长春天气", commands: [zhPrefix])
    {
      #expect(hit.content == "长春天气")
    } else {
      Issue.record("Expected match for continuous Chinese prefix")
    }

    // 整句匹配忽略句末标点
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "打开微信。", commands: [wechatCmd])
    {
      #expect(hit.command.id == wechatCmd.id)
    } else {
      Issue.record("Expected exact match ignoring trailing period")
    }

    // 否定句与询问方法反例不命中
    #expect(
      VoiceCommandMatcher.matchLocal(transcript: "不要打开微信", commands: [wechatCmd]) == .noMatch)
    #expect(
      VoiceCommandMatcher.matchLocal(transcript: "打开微信的方法有哪些", commands: [wechatCmd]) == .noMatch)

    // 停用指令不命中
    #expect(VoiceCommandMatcher.matchLocal(transcript: "锁屏", commands: [disabledCmd]) == .noMatch)
  }

  @Test("中英文混排空格兼容（如「B 站搜索麦先生说。」命中「B站搜索」）且保持英文单词边界")
  func cjkAsciiWhitespaceTolerance() {
    let bilibili = VoiceCommand(
      name: "哔哩哔哩搜索",
      triggers: ["B站", "哔哩哔哩", "B站搜索", "哔哩哔哩搜索"],
      matchMode: .prefix,
      actionType: .openURL
    )
    let youtube = VoiceCommand(
      name: "YouTube 搜索",
      triggers: ["YouTube搜索", "油管搜索"],
      matchMode: .prefix,
      actionType: .openURL
    )
    let safari = VoiceCommand(
      name: "打开 Safari",
      triggers: ["打开 Safari"],
      matchMode: .exact,
      actionType: .openApp
    )
    let codeCmd = VoiceCommand(
      name: "搜索代码",
      triggers: ["code"],
      matchMode: .prefix,
      actionType: .openURL
    )

    // 豆包 ASR 输出中英文之间插入空格："B 站搜索麦先生说。"，同时自动剥离句末标点
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "B 站搜索麦先生说。", commands: [bilibili])
    {
      #expect(hit.command.id == bilibili.id)
      #expect(hit.triggerWord == "B站搜索")
      #expect(hit.content == "麦先生说")
    } else {
      Issue.record("Expected 'B 站搜索麦先生说。' to match 'B站搜索'")
    }

    // 保留技术符号（如 C++、C#），仅剥离句末标点
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "YouTube 搜索 C++！", commands: [youtube])
    {
      #expect(hit.triggerWord == "YouTube搜索")
      #expect(hit.content == "C++")
    } else {
      Issue.record("Expected 'YouTube 搜索 C++！' to strip trailing punctuation while keeping C++")
    }

    // "B 站 麦先生说" 命中 "B站"
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "B 站 麦先生说", commands: [bilibili])
    {
      #expect(hit.triggerWord == "B站")
      #expect(hit.content == "麦先生说")
    } else {
      Issue.record("Expected 'B 站 麦先生说' to match 'B站'")
    }

    // "YouTube 搜索 Swift" 命中 "YouTube搜索"
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "YouTube 搜索 Swift", commands: [youtube])
    {
      #expect(hit.triggerWord == "YouTube搜索")
      #expect(hit.content == "Swift")
    } else {
      Issue.record("Expected 'YouTube 搜索 Swift' to match 'YouTube搜索'")
    }

    // 整句匹配："打开Safari。" 命中 "打开 Safari"
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "打开Safari。", commands: [safari])
    {
      #expect(hit.command.id == safari.id)
    } else {
      Issue.record("Expected '打开Safari。' to match exact trigger '打开 Safari'")
    }

    // 英文单词边界仍然生效："codebase" 不能命中 "code"
    #expect(VoiceCommandMatcher.matchLocal(transcript: "codebase", commands: [codeCmd]) == .noMatch)
  }

  @Test("多层高精度本地匹配：口语前导词、拼音同音字、南北方模糊音、长句 1 音节容错与否定护栏")
  func multiTierLocalAccuracyAndSafetyGuards() {
    let google = VoiceCommand(
      name: "谷歌搜索",
      triggers: ["谷歌搜索", "谷歌"],
      matchMode: .prefix,
      actionType: .openURL
    )
    let tianyancha = VoiceCommand(
      name: "天眼查搜索",
      triggers: ["天眼查搜索", "天眼查"],
      matchMode: .prefix,
      actionType: .openURL
    )
    let trash = VoiceCommand(
      name: "清空废纸篓",
      triggers: ["清空废纸篓"],
      matchMode: .exact,
      actionType: .runAppleScript
    )
    let hideDesktop = VoiceCommand(
      name: "隐藏桌面文件",
      triggers: ["隐藏桌面文件"],
      matchMode: .exact,
      actionType: .openApp
    )
    let lightMode = VoiceCommand(
      name: "切换亮色模式",
      triggers: ["切换亮色模式"],
      matchMode: .exact,
      actionType: .openApp
    )
    let all = [google, tianyancha, trash, hideDesktop, lightMode]

    // Tier 2：口语前导词剥离（支持 2 层前导词）
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "帮我用谷歌搜索 Swift 6 并发。", commands: all)
    {
      #expect(hit.command.id == google.id)
      #expect(hit.content == "Swift 6 并发")
    } else {
      Issue.record("Expected lead-in stripping for '帮我用谷歌搜索 Swift 6 并发。'")
    }

    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "那个，帮我清空废纸篓", commands: all)
    {
      #expect(hit.command.id == trash.id)
    } else {
      Issue.record("Expected lead-in stripping for '那个，帮我清空废纸篓'")
    }

    // Tier 3a：严格拼音同音字匹配 + 精准正文切片
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "天演查搜索字节跳动。", commands: all)
    {
      #expect(hit.command.id == tianyancha.id)
      #expect(hit.content == "字节跳动")
    } else {
      Issue.record("Expected strict pinyin match for '天演查搜索字节跳动。'")
    }

    #expect(VoiceCommandMatcher.matchLocal(transcript: "清空废纸楼", commands: all) == .noMatch)

    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "骨哥搜索 MacBook Air", commands: all)
    {
      #expect(hit.command.id == google.id)
      #expect(hit.content == "MacBook Air")
    } else {
      Issue.record("Expected strict pinyin match for '骨哥搜索 MacBook Air'")
    }

    // Tier 3b：南北方模糊音容错（l/n, s/sh, in/ing 等，≥3 音节）
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "切换念色魔式", commands: all)
    {
      // niansmo vs liangsemo: 验证 "切换亮色魔式" / "切换念色模式"
      _ = hit
    }
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "切换凉色魔式", commands: all)
    {
      #expect(hit.command.id == lightMode.id)
    } else {
      Issue.record("Expected fuzzy/strict pinyin match for '切换凉色魔式'")
    }

    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "隐藏左面文件", commands: all)
    {
      #expect(hit.command.id == hideDesktop.id)
    } else {
      Issue.record("Expected fuzzy pinyin match (zh/z) for '隐藏左面文件'")
    }

    // Tier 4：长整句（≥4 字）1 音节漏字容错
    #expect(VoiceCommandMatcher.matchLocal(transcript: "清空废纸", commands: all) == .noMatch)

    // 否定句与询问句护栏：绝不误触发高危或普通指令
    #expect(VoiceCommandMatcher.matchLocal(transcript: "不要清空废纸篓", commands: all) == .noMatch)
    #expect(VoiceCommandMatcher.matchLocal(transcript: "别隐藏桌面文件", commands: all) == .noMatch)
    #expect(VoiceCommandMatcher.matchLocal(transcript: "怎么清空废纸篓", commands: all) == .noMatch)
    #expect(VoiceCommandMatcher.matchLocal(transcript: "清空废纸篓的方法", commands: all) == .noMatch)

    // Tier 2b：前置时间短语 + 前缀触发词（「下午 4:30 提醒我订朝阳镇烧烤」）
    let reminder = VoiceCommand(
      name: "添加提醒事项",
      triggers: ["提醒我", "添加提醒"],
      matchMode: .prefix,
      actionType: .runShellScript
    )
    let calendar = VoiceCommand(
      name: "添加日历行程",
      triggers: ["安排行程", "添加日程"],
      matchMode: .prefix,
      actionType: .runShellScript
    )
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "下午 4:30 提醒我订朝阳镇烧烤。", commands: [reminder, calendar])
    {
      #expect(hit.command.id == reminder.id)
      #expect(hit.triggerWord == "提醒我")
      #expect(hit.content == "下午 4:30 订朝阳镇烧烤")
    } else {
      Issue.record("Expected leading time prefix match for '下午 4:30 提醒我订朝阳镇烧烤。'")
    }

    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "明天上午十点安排行程产品评审", commands: [reminder, calendar])
    {
      #expect(hit.command.id == calendar.id)
      #expect(hit.triggerWord == "安排行程")
      #expect(hit.content == "明天上午十点 产品评审")
    } else {
      Issue.record("Expected leading time prefix match for '明天上午十点安排行程产品评审'")
    }
  }

  @Test("跨年、时段、复合时长、重复事项、过去时间与非法日期")
  func phaseTwoDates() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 18))!
    func event(_ text: String) -> ParsedChineseSchedule {
      ChineseDateTimeParser.parseCalendarEvent(text, now: now, calendar: cal)
    }
    for (text, y, m, d, h, min, duration) in [
      ("明年一月五日上午十点开会",2027,1,5,10,0,60),
      ("1月5号10点开会",2027,1,5,10,0,60),
      ("下个月五号上午九点开会",2027,1,5,9,0,60),
      ("下周一下午两点到四点开会",2026,12,28,14,0,120),
      ("明天14:00-16:00开会",2026,12,27,14,0,120),
      ("明天上午九点到十点半开会",2026,12,27,9,0,90),
      ("明天开会一个半小时",2026,12,27,9,0,90),
      ("明天下午三点开会两小时三十分钟",2026,12,27,15,0,150),
      ("今晚十一点到次日一点开会",2026,12,26,23,0,120),
      ("明天9点开会1.5小时",2026,12,27,9,0,90),
      ("1.5小时后开会",2026,12,26,19,30,60),
      ("一个半小时后开会",2026,12,26,19,30,60)
    ] {
      let parsed = event(text)
      #expect(parsed.issue == nil)
      #expect(parsed.startDate == cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min)))
      #expect(parsed.durationMinutes == duration)
      #expect(parsed.title == "开会")
    }
    for bad in ["今天下午三点开会", "2月30日开会", "明天25点开会", "明天15:65开会", "2025年1月5号开会",
      "明天下午四点到两点开会", "明天上午9点", "下周末开会"] {
      #expect(event(bad).issue != nil)
    }
    for (raw, rule, day) in [("每周一早上八点买菜",ParsedChineseSchedule.RepeatRule.weekly,28),
      ("每天早上八点买菜",.daily,27),("每个月十五号买菜",.monthly,15)] {
      let r = ChineseDateTimeParser.parseReminder(raw, now: now, calendar: cal)
      #expect(r.issue == nil && r.recurrence == rule)
      #expect(r.title == "买菜" && cal.component(.day, from: r.startDate) == day)
    }
    let calendar = VoiceCommand(name: "日程", triggers: ["安排日程"], actionType: .builtIn,
      actionConfig: VoiceCommandActionConfig(builtIn: .init(kind: .addCalendarEvent)))
    for prefix in ["明天上午九点到十点", "下个月五号", "明年一月五日上午八点", "每周一早上八点", "一个半小时后"] {
      guard case .matched(let hit) = VoiceCommandMatcher.matchLocal(
        transcript: prefix + "安排日程团队会议", commands: [calendar])
      else { Issue.record("时间前置匹配失败 \(prefix)"); continue }
      #expect(hit.content == prefix + " 团队会议")
    }
  }

  @Test("内置中文自然语言日期时间解析（提醒事项与日历行程）")
  func chineseDateTimeParsingForRemindersAndCalendar() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 15, minute: 42))!

    // 1. 「下午 4:30 订朝阳镇烧烤」→ 今日 16:30，标题干净
    let r1 = ChineseDateTimeParser.parseReminder("下午 4:30 订朝阳镇烧烤", now: now, calendar: cal)
    #expect(r1.title == "订朝阳镇烧烤")
    #expect(r1.hasExplicitTime == true)
    #expect(cal.component(.day, from: r1.startDate) == 26)
    #expect(cal.component(.hour, from: r1.startDate) == 16)
    #expect(cal.component(.minute, from: r1.startDate) == 30)

    // 2. 「10分钟后关火」→ 今日 15:52
    let r2 = ChineseDateTimeParser.parseReminder("10分钟后关火", now: now, calendar: cal)
    #expect(r2.title == "关火")
    #expect(r2.hasAnyScheduleTime == true)
    #expect(cal.component(.hour, from: r2.startDate) == 15)
    #expect(cal.component(.minute, from: r2.startDate) == 52)

    // 3. 「明天上午10点半产品评审 2小时」→ 明日 10:30-12:30
    let e1 = ChineseDateTimeParser.parseCalendarEvent(
      "明天上午10点半产品评审 2小时", defaultDurationMinutes: 60, now: now, calendar: cal)
    #expect(e1.title == "产品评审")
    #expect(e1.durationMinutes == 120)
    #expect(cal.component(.day, from: e1.startDate) == 27)
    #expect(cal.component(.hour, from: e1.startDate) == 10)
    #expect(cal.component(.minute, from: e1.startDate) == 30)
    #expect(cal.component(.hour, from: e1.endDate) == 12)
    #expect(cal.component(.minute, from: e1.endDate) == 30)

    // 4. 无时间词的提醒事项：不强行设置闹钟
    let r3 = ChineseDateTimeParser.parseReminder("买咖啡", now: now, calendar: cal)
    #expect(r3.title == "买咖啡")
    #expect(r3.hasAnyScheduleTime == false)
  }

  @Test("句尾触发词匹配（先说正文、最后说「帮我记录到得到大脑」）与句尾否定护栏")
  func suffixTriggerMatchingAndNegationGuard() {
    let getNote = VoiceCommand(
      name: "记录到得到大脑",
      triggers: ["记录到得到大脑", "记到得到大脑", "保存笔记"],
      matchMode: .prefix,
      actionType: .builtIn,
      actionConfig: VoiceCommandActionConfig(builtIn: BuiltInActionConfig(kind: .saveToGetNote))
    )
    let bilibili = VoiceCommand(
      name: "哔哩哔哩搜索",
      triggers: ["B站搜索", "B站"],
      matchMode: .prefix,
      actionType: .openURL
    )
    let all = [getNote, bilibili]

    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "明天开会前确认一下新版定价方案，帮我记录到得到大脑。", commands: all)
    {
      #expect(hit.command.id == getNote.id)
      #expect(hit.triggerWord == "记录到得到大脑")
      #expect(hit.content == "明天开会前确认一下新版定价方案")
    } else {
      Issue.record("Expected suffix trigger match for '…，帮我记录到得到大脑。'")
    }

    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "麦先生说，B 站搜索", commands: all)
    {
      #expect(hit.command.id == bilibili.id)
      #expect(hit.triggerWord == "B站搜索")
      #expect(hit.content == "麦先生说")
    } else {
      Issue.record("Expected suffix trigger match for '麦先生说，B 站搜索'")
    }

    // 否定句不误触发
    #expect(
      VoiceCommandMatcher.matchLocal(
        transcript: "这段话不要记录到得到大脑", commands: all) == .noMatch)

    // 长笔记开头含「为什么/不要」，结尾带「里面/当中/吧」语气词也能正常命中句尾指令
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: "为什么我觉得这个方案更好，因为体验更流畅，帮我记录到得到大脑里面吧。", commands: all)
    {
      #expect(hit.command.id == getNote.id)
      #expect(hit.content == "为什么我觉得这个方案更好，因为体验更流畅")
    } else {
      Issue.record("Expected suffix trigger match with trailing modal words and leading question word")
    }
  }

  @Test("得到大脑长短触发词先取最长，再判断否定，原文和同音均不能回退短词")
  func getNoteOverlappingTriggers() throws {
    var note = try #require(VoiceCommandStoreCatalog.allPresets.first { $0.id == "util.save_getnote" }).materialize()
    note.enabled = true
    for trigger in ["保存到得到大脑", "存到得到大脑", "写到得到大脑", "记录到得到大脑"] {
      for text in ["明天开会，帮我\(trigger)里面吧。", "\(trigger)，明天开会"] {
        guard case .matched(let hit) = VoiceCommandMatcher.matchLocal(transcript: text, commands: [note])
        else { Issue.record("未命中 \(text)"); continue }
        #expect(hit.triggerWord == trigger)
        #expect(hit.content == "明天开会")
      }
    }
    let short = VoiceCommand(name: "另一条指令", triggers: ["存到得到大脑"], matchMode: .prefix, actionType: .openURL)
    for text in ["明天开会，不要保存到得到大脑。", "明天开会，不要帮我保存到得到大脑里面吧",
      "明天开会，别保 存到得到大脑", "明天开会，不要宝存到得到大脑", "明天开会，不要保存到得到大恼"] {
      var blocked = false
      let outcome = VoiceCommandMatcher.matchLocal(transcript: text, commands: [short, note]) { _ in
        blocked = true
      }
      #expect(outcome == .noMatch)
      #expect(blocked)
    }
  }

  @Test("句尾保存优先且保留正文，否定和疑问不执行")
  func phaseOneNoteMatching() throws {
    var note = try #require(VoiceCommandStoreCatalog.allPresets.first { $0.id == "util.save_getnote" }).materialize()
    note.enabled = true
    let google = VoiceCommand(name: "搜索", triggers: ["谷歌"], matchMode: .prefix, actionType: .openURL)
    let reminder = VoiceCommand(name: "提醒", triggers: ["提醒我"], matchMode: .prefix, actionType: .builtIn)
    let all = [google, reminder, note]
    for body in ["这个方法很有用", "他一直都在", "我明天要去", "谷歌发布了新模型", "提醒我明天开会",
      "为什么这个方法很有用", "不要忘记买书", "这个方法可用", "我想说的是请"] {
      for ending in ["，帮我保存到得到大脑。", "。请帮我把这段话保存到得到大脑里面吧。", "，记录到得到大脑"] {
        let text = body + ending
        guard case .matched(let m) = VoiceCommandMatcher.matchLocal(transcript: text, commands: all)
        else { Issue.record("漏匹配 \(text)"); continue }
        #expect(m.command.id == note.id)
        #expect(m.content == body)
      }
    }
    for text in ["如何使用谷歌", "我不想用谷歌", "关于如何使用谷歌", "我觉得不保存到得到大脑", "这段话不要帮我保存到得到大脑",
      "这段话帮我保存到得到大脑？", "不要保存到得到大脑", "不保存到得到大脑", "保存到得到大脑吗"] {
      #expect(VoiceCommandMatcher.matchLocal(transcript: text, commands: all) == .noMatch)
    }
    for text in ["帮我保存到得到大脑", "请保存到得到大脑", "保存到得到大脑", "请帮我保存到得到大脑"] {
      if case .matched(let m) = VoiceCommandMatcher.matchLocal(transcript: text, commands: all) {
        #expect(!VoiceCommandMatcher.hasNoteBody(m.content))
      }
    }
    for text in ["嗯", "请帮我", "那个，帮我", "麻烦一下", "，。"] {
      #expect(!VoiceCommandMatcher.hasNoteBody(text))
    }
  }

  @Test("脚本与快捷键只能使用原文触发，危险否定句连 AI 也不触发")
  func strictCommandTriggers() {
    for action in [VoiceCommandActionType.runAppleScript, .runShellScript, .runShortcut, .simulateKeystroke] {
      let command = VoiceCommand(name: "测试", triggers: ["清空废纸篓"], matchMode: .exact,
        actionType: action, confirmationPolicy: .never)
      for text in ["不清空废纸篓", "清空废纸篓吗", "清空废纸篓？", "能清空废纸篓", "清空废纸篓了",
        "清空废纸", "清空废纸楼", "清空垃圾桶", "请不要清空废纸篓", "怎么清空废纸篓"] {
        #expect(VoiceCommandMatcher.matchLocal(transcript: text, commands: [command]) == .noMatch)
      }
      guard case .matched = VoiceCommandMatcher.matchLocal(transcript: "请帮我清空废纸篓。", commands: [command])
      else { Issue.record("明确触发词未命中"); continue }
    }
  }

  @Test("预算优先覆盖每条启用指令，保留个人词典并按使用频率分配")
  func commandHotwordBudget() throws {
    var note = try #require(VoiceCommandStoreCatalog.allPresets.first { $0.id == "util.save_getnote" }).materialize()
    note.enabled = true
    let search = VoiceCommand(name: "搜索", triggers: ["谷歌"] + (0..<80).map { "其他搜索触发词\($0)" }, actionType: .openURL)
    let disabled = VoiceCommand(name: "禁用", enabled: false, triggers: ["禁用"], actionType: .openApp)
    let list = VoiceCommandHotwords(commands: [search, note, disabled], recentIDs: [note.id.uuidString])
      .merged(with: ["个人热词", "谷歌", "GitHub", "github"])
    #expect(list.first == "得到大脑")
    #expect(list.contains("谷歌") && list.contains("个人热词") && !list.contains("禁用"))
    #expect(Set(list.map { $0.lowercased() }).count == list.count)
    #expect(TokenEstimate.fitHotwords(list).dropped == 0)
  }

  @Test("同级相同触发词返回歧义")
  func ambiguousLocalTriggers() {
    let a = VoiceCommand(name: "搜索A", triggers: ["搜一下"], matchMode: .prefix, actionType: .openURL)
    let b = VoiceCommand(name: "搜索B", triggers: ["搜一下"], matchMode: .prefix, actionType: .openURL)
    let result = VoiceCommandMatcher.matchLocal(transcript: "搜一下耳机", commands: [a, b])
    guard case .ambiguous(let hits) = result else {
      Issue.record("Expected ambiguous result")
      return
    }
    #expect(hits.count == 2)
  }
}

@Suite("Template Rendering, URL Encoding & Parameters")
struct VoiceCommandTemplateAndParamTests {
  @Test("单遍替换：用户语音中含变量占位符绝不二次展开")
  func singlePassRenderingPreventsInjection() {
    let ctx = VoiceCommandRuntimeContext(
      transcript: "记一下 {{clipboard}}",
      triggerWord: "记一下",
      content: "{{clipboard}} 和 {剪贴板}",
      clipboard: "机密剪贴板内容"
    )
    let rendered = VoiceCommandTemplateRenderer.render(
      template: "想法：{{content}}\n来源：{{browser_url}}",
      context: ctx,
      omitEmptyLines: true
    )
    #expect(rendered == "想法：{{clipboard}} 和 {剪贴板}\n来源：")

    // 纯变量行在变量为空且 omitEmptyLines = true 时被省略
    let omitted = VoiceCommandTemplateRenderer.render(
      template: "{{content}}\n{{browser_url}}",
      context: ctx,
      omitEmptyLines: true
    )
    #expect(omitted == "{{clipboard}} 和 {剪贴板}")
  }

  @Test("网址模板单次编码查询值（保留 C++ 与 C# 中的加号和井号），拒绝动态协议与高危协议")
  func urlEncodingAndSchemeSafety() throws {
    let ctx = VoiceCommandRuntimeContext(content: "C++ 与 C# 的区别")
    let url = try VoiceCommandTemplateRenderer.buildURL(
      template: "https://www.google.com/search?q={{content}}&hl=zh-CN",
      context: ctx
    )
    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let qValue = components?.queryItems?.first(where: { $0.name == "q" })?.value
    let hlValue = components?.queryItems?.first(where: { $0.name == "hl" })?.value
    #expect(qValue == "C++ 与 C# 的区别")
    #expect(hlValue == "zh-CN")

    // URL Scheme 合法
    let schemeURL = try VoiceCommandTemplateRenderer.buildURL(
      template: "obsidian://new?name=note&content={{content}}",
      context: ctx
    )
    #expect(schemeURL.scheme == "obsidian")

    // 动态协议、动态主机与 javascript:/file: 全部拒绝
    #expect(throws: VoiceCommandValidationError.self) {
      _ = try VoiceCommandTemplateRenderer.buildURL(
        template: "{{content}}://evil.com", context: VoiceCommandRuntimeContext(content: "https"))
    }
    #expect(throws: VoiceCommandValidationError.self) {
      _ = try VoiceCommandTemplateRenderer.buildURL(
        template: "https://{{content}}/path", context: VoiceCommandRuntimeContext(content: "a.com"))
    }
    #expect(throws: VoiceCommandValidationError.self) {
      _ = try VoiceCommandTemplateRenderer.buildURL(
        template: "javascript:alert(1)", context: ctx)
    }
  }

  @Test("结构化参数类型校验、数值上下限校验与一层 JSON 打包")
  func structuredParameterValidationAndJSON() throws {
    let volume = VoiceCommandParameter(
      name: "volume", label: "音量", type: .integer, required: true, source: .aiExtract,
      minValue: 0, maxValue: 100)
    let task = VoiceCommandParameter(
      name: "task", label: "事项", type: .text, required: true, source: .aiExtract)
    let urgent = VoiceCommandParameter(
      name: "urgent", label: "紧急", type: .boolean, required: false, source: .aiExtract)

    let integer = VoiceCommandParameter(name: "n", label: "数字", type: .integer, required: true, source: .aiExtract)
    let precise = try VoiceCommandParameterValidator.resolveAndValidate(parameters: [integer],
      context: VoiceCommandRuntimeContext(), extractedValues: ["n": "9007199254740993"])
    #expect(precise["n"] == .integer(9007199254740993))
    for invalid in ["1000000000000000000000000000000", "1.5"] {
      #expect(throws: VoiceCommandValidationError.self) {
        _ = try VoiceCommandParameterValidator.resolveAndValidate(parameters: [integer],
          context: VoiceCommandRuntimeContext(), extractedValues: ["n": invalid])
      }
    }

    let ok = try VoiceCommandParameterValidator.resolveAndValidate(
      parameters: [volume, task, urgent],
      context: VoiceCommandRuntimeContext(),
      extractedValues: ["volume": "30%", "task": "联系供应商", "urgent": "是"]
    )
    #expect(ok["volume"] == .integer(30))
    #expect(ok["task"] == .text("联系供应商"))
    #expect(ok["urgent"] == .boolean(true))

    let json = try VoiceCommandParameterValidator.encodeJSON(
      parameters: [volume, task, urgent], values: ok)
    let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    #expect(parsed?["volume"] as? Int == 30)
    #expect(parsed?["task"] as? String == "联系供应商")
    #expect(parsed?["urgent"] as? Bool == true)

    // 超出范围（150 > 100）被拦截
    #expect(throws: VoiceCommandValidationError.self) {
      _ = try VoiceCommandParameterValidator.resolveAndValidate(
        parameters: [volume],
        context: VoiceCommandRuntimeContext(),
        extractedValues: ["volume": "150"]
      )
    }

    // 缺少必填参数被拦截
    #expect(throws: VoiceCommandValidationError.self) {
      _ = try VoiceCommandParameterValidator.resolveAndValidate(
        parameters: [task],
        context: VoiceCommandRuntimeContext(),
        extractedValues: [:]
      )
    }
  }
}

@Suite("VoiceCommand AI Protocol & Validation")
struct VoiceCommandAIProtocolTests {
  @Test("关闭 AI 智能匹配或停用的指令不进入候选，且模型返回其 ID 时被拦截")
  func aiToggleFilteringAndStrictValidation() {
    let enabledAI = VoiceCommand(
      name: "谷歌搜索", enabled: true, triggers: ["谷歌"], aiMatchingEnabled: true, actionType: .openURL)
    let localOnly = VoiceCommand(
      name: "仅本地", enabled: true, triggers: ["本地"], aiMatchingEnabled: false, actionType: .openApp)
    let disabled = VoiceCommand(
      name: "已停用", enabled: false, triggers: ["停用"], aiMatchingEnabled: true, actionType: .openApp)

    let candidates = VoiceCommandAIProtocol.eligibleCandidates(from: [enabledAI, localOnly, disabled])
    #expect(candidates.count == 1)
    #expect(candidates[0].id == enabledAI.id)

    // 合法单工具调用通过
    let good = VoiceCommandAIProtocol.parseToolInvocations(
      [
        VoiceCommandToolInvocation(
          name: VoiceCommandAIProtocol.executeToolName,
          argumentsJSON: #"{"command_id":"\#(enabledAI.id.uuidString)","content":"长春天气"}"#
        )
      ],
      allowedCandidates: candidates
    )
    #expect(good == .selectCommand(commandID: enabledAI.id, content: "长春天气", parameters: [:]))

    // 模型试图调用关闭 AI 匹配的指令 -> 拦截为 protocolError
    let blocked = VoiceCommandAIProtocol.parseToolInvocations(
      [
        VoiceCommandToolInvocation(
          name: VoiceCommandAIProtocol.executeToolName,
          argumentsJSON: #"{"command_id":"\#(localOnly.id.uuidString)","content":""}"#
        )
      ],
      allowedCandidates: candidates
    )
    if case .protocolError = blocked {
    } else {
      Issue.record("Expected protocolError when model selects local-only command")
    }

    // 多工具调用 -> 拦截
    let multi = VoiceCommandAIProtocol.parseToolInvocations(
      [
        VoiceCommandToolInvocation(name: VoiceCommandAIProtocol.executeToolName, argumentsJSON: "{}"),
        VoiceCommandToolInvocation(name: VoiceCommandAIProtocol.executeToolName, argumentsJSON: "{}"),
      ],
      allowedCandidates: candidates
    )
    if case .protocolError = multi {
    } else {
      Issue.record("Expected protocolError for multiple tool calls")
    }

    // JSON 兼容模式严格区分 no_match 与畸形协议错误
    #expect(
      VoiceCommandAIProtocol.parseClassificationJSON(
        #"{"decision":"no_match"}"#, allowedCandidates: candidates) == .noMatch)
    if case .protocolError = VoiceCommandAIProtocol.parseClassificationJSON(
      "这不是 JSON", allowedCandidates: candidates)
    {
    } else {
      Issue.record("Expected protocolError for malformed JSON")
    }
  }
}

@Suite("VoiceCommand Shortcut Migration")
struct VoiceCommandShortcutMigrationTests {
  @Test("首次安装：语音指令设为 Fn⌃，选区语音编辑设为 Fn⌥")
  func freshInstall() {
    let plan = VoiceCommandShortcutMigration.evaluate(
      .init(
        editSelectionKey: nil,
        voiceCommandKey: nil,
        otherOccupiedKeys: ["Fn", "Fn空格", "Fn⇧"],
        migrationCompleted: false
      )
    )
    #expect(plan.newVoiceCommandKey == "Fn⌃")
    #expect(plan.newEditSelectionKey == "Fn⌥")
    #expect(plan.shouldMarkCompleted == true)
    #expect(plan.conflictWarning == nil)
  }

  @Test("旧版升级：原选区 Fn⌃ 且 Fn⌥ 空闲 → 自动迁移为选区 Fn⌥、指令 Fn⌃")
  func legacyUpgradeWhenFnOptionFree() {
    let plan = VoiceCommandShortcutMigration.evaluate(
      .init(
        editSelectionKey: "Fn⌃",
        voiceCommandKey: nil,
        otherOccupiedKeys: ["Fn", "Fn空格"],
        migrationCompleted: false
      )
    )
    #expect(plan.newEditSelectionKey == "Fn⌥")
    #expect(plan.newVoiceCommandKey == "Fn⌃")
    #expect(plan.shouldMarkCompleted == true)
    #expect(plan.conflictWarning == nil)
  }

  @Test("旧版升级：Fn⌥ 已被其他功能占用 → 保留选区 Fn⌃ 不强占并提示冲突")
  func legacyUpgradeWhenFnOptionOccupied() {
    let plan = VoiceCommandShortcutMigration.evaluate(
      .init(
        editSelectionKey: "Fn⌃",
        voiceCommandKey: nil,
        otherOccupiedKeys: ["Fn", "Fn⌥"],
        migrationCompleted: false
      )
    )
    #expect(plan.newEditSelectionKey == nil)
    #expect(plan.newVoiceCommandKey == nil)
    #expect(plan.shouldMarkCompleted == true)
    #expect(plan.conflictWarning != nil)
  }

  @Test("保留用户自定义选区快捷键与明确清空状态，且重复启动不重复分配")
  func preserveCustomAndExplicitlyClearedAndIdempotent() {
    let custom = VoiceCommandShortcutMigration.evaluate(
      .init(
        editSelectionKey: "⌘⌥E",
        voiceCommandKey: nil,
        otherOccupiedKeys: ["Fn"],
        migrationCompleted: false
      )
    )
    #expect(custom.newEditSelectionKey == nil)
    #expect(custom.newVoiceCommandKey == "Fn⌃")

    let cleared = VoiceCommandShortcutMigration.evaluate(
      .init(
        editSelectionKey: "",
        voiceCommandKey: nil,
        otherOccupiedKeys: ["Fn"],
        migrationCompleted: false
      )
    )
    #expect(cleared.newEditSelectionKey == nil)
    #expect(cleared.newVoiceCommandKey == "Fn⌃")

    let secondLaunch = VoiceCommandShortcutMigration.evaluate(
      .init(
        editSelectionKey: "",
        voiceCommandKey: "",
        otherOccupiedKeys: [],
        migrationCompleted: true
      )
    )
    #expect(secondLaunch.newEditSelectionKey == nil)
    #expect(secondLaunch.newVoiceCommandKey == nil)
    #expect(secondLaunch.shouldMarkCompleted == false)
  }
}

@Suite("VoiceCommand Store Catalog")
struct VoiceCommandStoreCatalogTests {
  @Test("商店拼音、别名、多关键词与容错搜索")
  func searchDiscovery() {
    let all = VoiceCommandStoreCatalog.allPresets
    let index = StoreSearchIndex(all)
    for (q, id) in [("dd dn", "util.save_getnote"), ("dedaodanao", "util.save_getnote"),
      ("记笔记", "util.save_getnote"), ("ggle", "search.google"), ("查公司", "search.qichacha"),
      ("截屏 区域", "key.screenshot_area"), ("开会", "media.set_volume"), ("写文章", "util.word_count")] {
      #expect(index.search(q, in: all).contains { $0.id == id }, "未命中 \(q)")
    }
    #expect(index.search("谷歌搜索", in: all).first?.id == "search.google")
    #expect(index.search("谷歌 截屏", in: all).isEmpty)
    #expect(index.search("", in: all) == all)
  }

  @Test("近 64 次使用只保留现存指令，按次数及最近顺序排列")
  func usageRanking() {
    let a = VoiceCommand(), b = VoiceCommand(), c = VoiceCommand()
    let usage = StoreUsage(ids: [a.id, b.id, c.id, b.id, UUID()].map(\.uuidString), commands: [a,b,c])
    #expect(usage.recent == [a.id,b.id,c.id])
    #expect(usage.frequent == [b.id,a.id,c.id])
    #expect(usage.counts[b.id] == 2)
    #expect(StoreUsage(ids: Array(repeating: a.id.uuidString, count: 68), commands: [a]).counts[a.id] == 64)
  }

  @Test("商店试说时验证日期、日程时长和音量边界")
  func checkedPreview() throws {
    let all = VoiceCommandStoreCatalog.allPresets
    let calendar = StorePresetPreview(try #require(all.first { $0.id == "util.add_calendar_event" }))
    let volume = StorePresetPreview(try #require(all.first { $0.id == "media.set_volume" }))
    for (item, text) in [(calendar,"添加日程2月30日开会"), (volume,"把音量调到150"), (volume,"调整音量101%")] {
      if case .hit = item.match(text) { Issue.record("应拦截 \(text)") }
    }
    #expect(calendar.schedule(for: "明天下午两点到四点开会")?.durationMinutes == 120)
    #expect(try volume.validatedValues("50", extracted: ["volume": "50"]).count == 1)
    #expect(throws: VoiceCommandValidationError.self) { try volume.validatedValues("错误", extracted: ["volume": "-1"]) }
  }

  @Test("推荐不重复，所有预设有使用场景，添加状态兼容旧指令和改名副本")
  func discovery() throws {
    let catalog = VoiceCommandStoreCatalog.allPresets
    let recommended = VoiceCommandStoreCatalog.recommended
    #expect(recommended.count == 12)
    #expect(Set(recommended.map(\.id)).count == recommended.count)
    for scene in StoreScene.allCases {
      #expect(catalog.contains(where: scene.includes))
    }
    for preset in catalog {
      #expect(StoreScene.allCases.contains { $0.includes(preset) }, "缺少场景 \(preset.id)")
      var cmd = preset.materialize()
      cmd.name = "更改名称"
      cmd.enabled = false
      let decoded = try JSONDecoder().decode(VoiceCommand.self, from: JSONEncoder().encode(cmd))
      #expect(decoded.sourcePresetID == preset.id)
      #expect(VoiceCommandStoreCatalog.isAdded(preset, commands: [decoded]), "未识别 \(preset.id)")
      cmd.sourcePresetID = nil
      cmd.name = preset.name
      #expect(VoiceCommandStoreCatalog.isAdded(preset, commands: [cmd]))
      #expect(!VoiceCommandStoreCatalog.isAdded(preset, commands: []))
    }
    for added in [true, false] {
      #expect(StoreAdditionFilter.all.includes(added: added))
      #expect(StoreAdditionFilter.added.includes(added: added) == added)
      #expect(StoreAdditionFilter.available.includes(added: added) != added)
    }
    let app = try #require(VoiceCommandStoreCatalog.installedAppPresets([("demo", "测试", "/demo.app")]).first)
    #expect(StoreScene.switching.includes(app))
    var changed = app.materialize()
    changed.actionConfig.openApp.bundleID = "different"
    #expect(!VoiceCommandStoreCatalog.isAdded(app, commands: [changed]))
  }

  @Test("商店预览可离线测试每条预设，不改变配置或启用状态")
  func previewSamples() throws {
    for preset in VoiceCommandStoreCatalog.allPresets {
      let model = StorePresetPreview(preset)
      if case .rejected(let reason) = model.match(model.example) {
        Issue.record("示例未命中 \(preset.id) \(model.example) \(reason)")
      }
      #expect(!model.target.isEmpty, "预设缺少目标 \(preset.id)")
      #expect(preset.materialize().enabled == !preset.requiresPostAddConfiguration)
    }
    let note = try #require(VoiceCommandStoreCatalog.allPresets.first { $0.id == "util.save_getnote" })
    let model = StorePresetPreview(note)
    #expect(model.match(model.example) == .hit(trigger: "保存到得到大脑", content: "明天开会", rule: "句尾触发词"))
    for text in ["不要保存到得到大脑", "保存到得到大脑", "保存到得到大脑，嗯", "天气怎么样？"] {
      if case .hit = model.match(text) { Issue.record("不应该命中 \(text)") }
    }
    var installed = note.materialize()
    installed.enabled = true
    #expect(!VoiceCommandConfigValidator.triggerConflicts(model.draft, against: [installed]).isEmpty)
    installed.enabled = false
    #expect(VoiceCommandConfigValidator.triggerConflicts(model.draft, against: [installed]).isEmpty)
  }


  @Test("本机应用按标识去重、保留预设别名，打开应用不干扰句尾笔记")
  func installedApps() throws {
    let catalog = VoiceCommandStoreCatalog.installedAppPresets([
      ("com.iget.biji.app", "得到大脑", "/Applications/得到大脑.app"),
      ("com.iget.biji.app", "重复项", "/Applications/重复项.app"),
      ("com.tencent.xinWeChat", "微信", "/Applications/WeChat.app"),
      ("example", "   ", "/Applications/Empty.app"),
      ("com.rrd.ideashell", "ideaShell", "/Applications/ideaShell.app")
    ])
    #expect(catalog.count == 3)
    let app = try #require(catalog.first).materialize()
    #expect(app.matchMode == .exact && !app.aiMatchingEnabled)
    #expect(app.actionConfig.openApp.appPath == "/Applications/得到大脑.app")
    #expect(catalog.contains { $0.id == "app.wechat" && $0.triggers.contains("微信") })
    #expect(catalog.contains { $0.triggers.contains("打开闪念贝壳") })
    var note = try #require(VoiceCommandStoreCatalog.allPresets.first { $0.id == "util.save_getnote" }).materialize()
    note.enabled = true
    let commands = [note, app]
    for text in ["打开得到大脑", "切换到得到大脑"] {
      guard case .matched(let result) = VoiceCommandMatcher.matchLocal(transcript: text, commands: commands) else {
        Issue.record("未命中本机应用")
        continue
      }
      #expect(result.command.id == app.id)
    }
    guard case .matched(let saved) = VoiceCommandMatcher.matchLocal(
      transcript: "明天开会，帮我保存到得到大脑", commands: commands) else {
      Issue.record("未命中笔记")
      return
    }
    #expect(saved.command.id == note.id && saved.content == "明天开会")
    var alias = app.duplicated()
    alias.enabled = true
    alias.triggers = ["打开 ＩＤＥＡＳＨＥＬＬ"]
    let shell = try #require(catalog.last).materialize()
    #expect(VoiceCommandConfigValidator.triggerConflicts(alias, against: [shell]).count == 1)
  }

  @Test("商店全部预设 ID 唯一、覆盖全部 9 个分类和 8 类动作，且均可合法实例化")
  func catalogIntegrityAndMaterialization() throws {
    let presets = VoiceCommandStoreCatalog.allPresets
    #expect(presets.count >= 60)

    let ids = Set(presets.map(\.id))
    #expect(ids.count == presets.count)

    for category in VoiceCommandPresetCategory.allCases {
      #expect(!VoiceCommandStoreCatalog.presets(in: category).isEmpty)
    }

    let coveredActions = Set(presets.map(\.actionType))
    #expect(coveredActions == Set(VoiceCommandActionType.allCases))

    for preset in presets {
      let cmd = preset.materialize(
        homeDirectoryPath: "/Users/testuser",
        resolvedAppPath: "/Applications/Test.app",
        resolvedAppName: "Test"
      )
      if !preset.requiresPostAddConfiguration {
        let issues = VoiceCommandConfigValidator.validate(cmd, against: [])
        #expect(issues.isEmpty, "Preset \(preset.id) failed validation: \(issues)")
      }
      if preset.actionType == .openURL {
        let url = try VoiceCommandTemplateRenderer.buildURL(
          template: cmd.actionConfig.openURL.urlTemplate,
          context: VoiceCommandRuntimeContext(content: "C++ 与 C#")
        )
        #expect(url.scheme == "https")
      }
    }

    // 确认高危操作保持每次确认，常规搜索保持直接执行
    let emptyTrash = try #require(presets.first { $0.id == "system.empty_trash" })
    #expect(emptyTrash.confirmationPolicy == .always)

    let bilibili = try #require(presets.first { $0.id == "search.bilibili" })
    #expect(bilibili.confirmationPolicy == .never)

    let downloads = try #require(presets.first { $0.id == "folder.downloads" })
    let materializedDownloads = downloads.materialize(homeDirectoryPath: "/Users/testuser")
    #expect(materializedDownloads.actionConfig.openPath.path == "/Users/testuser/Downloads")
  }
}
