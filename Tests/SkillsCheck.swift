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

    print("模式迁移、提示词库、变量隔离装盒、应用/网站/触发词匹配及防跑偏守卫测试全部通过")
  }
}
