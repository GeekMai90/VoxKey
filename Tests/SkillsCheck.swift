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
    print("技能迁移、匹配、改绑、保存与开关测试通过")
  }
}
