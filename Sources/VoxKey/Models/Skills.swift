import Foundation

struct SceneSkill: Codable, Equatable, Identifiable {
  var id = UUID()
  var name: String
  var prompt: String
  var symbol = "sparkles"
  var enabled = true
  var apps: [String] = []
}

struct Skills: Codable, Equatable {
  var enabled = true
  var prompt = VoiceAction.standard
  var scenes: [SceneSkill] = []
  static func load(_ store: UserDefaults = .standard) -> Self {
    if let data = store.data(forKey: "skills.v1"),
      var saved = try? JSONDecoder().decode(Self.self, from: data)
    {
      if saved.prompt == VoiceAction.legacyStandard {
        saved.prompt = VoiceAction.standard
        saved.save(store)
      }
      return saved
    }
    let old = store.dictionary(forKey: "prompts") as? [String: String] ?? VoiceAction.defaults
    var model = Self(prompt: old["*"] ?? VoiceAction.standard)
    for app in old.keys.sorted() where app != "*" {
      let (title, icon) =
        switch app {
        case "com.openai.codex": ("编程开发", "chevron.left.forwardslash.chevron.right")
        case "com.tencent.xinWeChat": ("微信聊天", "bubble.left")
        default: (app, "app")
        }
      model.scenes.append(SceneSkill(name: title, prompt: old[app]!, symbol: icon, apps: [app]))
    }
    model.scenes += [
      SceneSkill(
        name: "工作汇报", prompt: "按已完成事项、当前进展、风险和下一步整理汇报。只列出提到的内容，保留负责人、日期和具体数据，不编造结论。",
        symbol: "briefcase", enabled: false),
      SceneSkill(
        name: "商务邮件", prompt: "将口述整理成简洁、礼貌的邮件正文，突出目的和需要对方确认的事项，不虚构称呼、署名或承诺。", symbol: "envelope",
        enabled: false),
      SceneSkill(name: "AI 提示词", prompt: "把口述整理成清晰的 AI 提示词，保留目标、背景、约束和输出格式，不执行任务。", enabled: false),
    ]
    return model
  }
  func save(_ store: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) { store.set(data, forKey: "skills.v1") }
  }
  func resolve(_ app: String) -> (name: String, prompt: String)? {
    if let scene = scenes.first(where: {
      $0.enabled && $0.apps.contains(app)
        && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) {
      return (scene.name, scene.prompt)
    }
    return enabled && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? ("全局技能", prompt) : nil
  }
  mutating func assign(_ apps: [String], to id: UUID) {
    guard let target = scenes.firstIndex(where: { $0.id == id }) else { return }
    for i in scenes.indices { scenes[i].apps.removeAll { apps.contains($0) } }
    scenes[target].apps += apps
  }
}
