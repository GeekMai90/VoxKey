import Foundation

@main struct SkillsCheck {
  static func main() {
    let domain = "test.VoxKey." + UUID().uuidString
    let prefs = UserDefaults(suiteName: domain)!
    defer { prefs.removePersistentDomain(forName: domain) }
    prefs.set(["*": "默认", "a": "旧提示词"], forKey: "prompts")
    var model = Skills.load(prefs)
    precondition(model.resolve("a")?.prompt == "旧提示词")
    precondition(model.resolve("b")?.prompt == "默认")
    let index = model.scenes.firstIndex { $0.name == "工作汇报" }!
    model.scenes[index].enabled = true
    model.assign(["a", "b"], to: model.scenes[index].id)
    precondition(model.scenes.first?.apps.isEmpty == true)
    model.save(prefs)
    let copy = Skills.load(prefs)
    precondition(
      copy == model && copy.resolve("a")?.name == "工作汇报" && copy.resolve("b")?.name == "工作汇报")
    model.scenes[index].enabled = false
    precondition(model.resolve("a")?.prompt == "默认")
    model.enabled = false
    precondition(model.resolve("a") == nil)
    model.scenes[index].enabled = true
    precondition(model.resolve("a")?.name == "工作汇报" && model.resolve("c") == nil)

    // 验证听写润色 JSON 提取与防跑偏守卫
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

    print("技能迁移、匹配、改绑、保存、开关及听写防跑偏守卫测试通过")
  }
}
