import SwiftUI
import UniformTypeIdentifiers

struct SkillsView: View {
  @State private var model = Skills.load()
  @State private var selected: UUID?
  @State private var pending: [String] = []
  @State private var conflict = ""
  @State private var deleting = false
  @State private var moving = false

  var body: some View {
    Form {
      Section {
        Toggle("全局技能", isOn: $model.enabled).font(.headline)
        editor($model.prompt, label: "全局提示词", height: 84)
      } footer: {
        Text("未命中场景时使用全局技能。关闭全局技能后，未匹配的听写直接输出豆包原文。")
      }
      Section {
        HStack(alignment: .top, spacing: 16) {
          VStack(spacing: 10) {
            HStack {
              Text("场景技能").font(.headline)
              Spacer()
              Text("已开启 \(model.scenes.filter(\.enabled).count)").foregroundStyle(.secondary).font(
                .caption)
            }
            Button {
              let item = SceneSkill(name: "新技能", prompt: model.prompt)
              model.scenes.insert(item, at: 0)
              selected = item.id
            } label: {
              Label("添加技能", systemImage: "plus").frame(maxWidth: .infinity)
            }
            ScrollViewReader { proxy in
              ScrollView {
                VStack(spacing: 6) {
                  ForEach($model.scenes) { $scene in
                    HStack(spacing: 6) {
                      Button {
                        selected = scene.id
                      } label: {
                        HStack {
                          Image(systemName: scene.symbol).foregroundStyle(.tint).frame(width: 20)
                          VStack(alignment: .leading, spacing: 4) {
                            Text(scene.name.isEmpty ? "未命名技能" : scene.name).fontWeight(.medium)
                            Text(scene.prompt).font(.caption).foregroundStyle(.secondary)
                          }.lineLimit(1)
                          Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                      }.buttonStyle(.plain)
                      Toggle("启用" + scene.name, isOn: $scene.enabled).labelsHidden().controlSize(
                        .small)
                    }.padding(9).background(
                      selected == scene.id
                        ? Color.accentColor.opacity(0.13) : Color(nsColor: .controlBackgroundColor),
                      in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    ).id(scene.id)
                  }
                }
              }.frame(height: 300).onChange(of: selected) {
                if let selected { proxy.scrollTo(selected) }
              }
            }
          }.frame(minWidth: 166, idealWidth: 200, maxWidth: 224)
          Divider()
          if let index = model.scenes.firstIndex(where: { $0.id == selected }) {
            detail($model.scenes[index]).id(selected)
          } else {
            ContentUnavailableView("请选择或添加技能", systemImage: "square.grid.2x2")
          }
        }
      } footer: {
        Text("按开始听写时的前台应用匹配。每个应用只绑定一个场景，问答和翻译不受技能影响。")
      }
    }.formStyle(.grouped).toggleStyle(.switch).navigationTitle("技能")
      .onAppear { selected = model.scenes.first?.id }
      .onChange(of: model) { model.save() }
      .alert("更改应用绑定？", isPresented: $moving) {
        Button("取消", role: .cancel) {}
        Button("改绑") { if let selected { model.assign(pending, to: selected) } }
      } message: {
        Text(conflict)
      }
      .alert("删除这个技能？", isPresented: $deleting) {
        Button("取消", role: .cancel) {}
        Button("删除", role: .destructive) {
          model.scenes.removeAll { $0.id == selected }
          selected = model.scenes.first?.id
        }
      } message: {
        Text("将同时移除该技能的所有应用绑定。")
      }
  }
  func editor(_ text: Binding<String>, label: String, height: CGFloat) -> some View {
    TextEditor(text: text).font(.body).scrollContentBackground(.hidden).frame(height: height)
      .padding(8)
      .background(
        Color(nsColor: .textBackgroundColor),
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
      ).accessibilityLabel(label)
  }
  func detail(_ binding: Binding<SceneSkill>) -> some View {
    let skill = binding.wrappedValue
    return VStack(alignment: .leading, spacing: 12) {
      HStack {
        Image(systemName: skill.symbol).font(.title2).foregroundStyle(.tint)
        TextField("技能名称", text: binding.name).textFieldStyle(.plain).font(.title3.bold())
          .labelsHidden()
        Button(role: .destructive) {
          deleting = true
        } label: {
          Image(systemName: "trash")
        }.help("删除技能")
      }
      Text("场景提示词").font(.headline)
      editor(binding.prompt, label: "场景提示词", height: 128)
      if skill.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        Text("提示词为空时跳过此场景").foregroundStyle(.secondary)
      }
      HStack {
        Text("指定应用").font(.headline)
        Spacer()
        Button("添加应用…") { choose(skill) }
      }
      if skill.apps.isEmpty { Text("添加应用后，开启技能即可自动匹配。").foregroundStyle(.secondary).font(.callout) }
      ForEach(skill.apps, id: \.self) { id in
        HStack {
          if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(
              width: 24, height: 24)
          }
          Text(appName(id)).lineLimit(1).help(id)
          Spacer()
          Button {
            binding.wrappedValue.apps.removeAll { $0 == id }
          } label: {
            Image(systemName: "minus.circle")
          }.buttonStyle(.borderless).help("解除绑定")
        }
      }
    }.frame(minWidth: 210, maxWidth: .infinity, alignment: .leading)
  }
  func appName(_ id: String) -> String {
    let name =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension()
      .lastPathComponent ?? id
    if id == "com.openai.codex" && name == "ChatGPT" { return "Codex（ChatGPT）" }
    return name
  }
  func choose(_ skill: SceneSkill) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.application]
    panel.allowsMultipleSelection = true
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.prompt = "添加"
    guard panel.runModal() == .OK else { return }
    let ids = Set(panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }).subtracting(
      skill.apps
    ).sorted()
    let overlaps = model.scenes.flatMap { scene in
      scene.apps.filter { ids.contains($0) }.map { appName($0) + "（" + scene.name + "）" }
    }
    if overlaps.isEmpty {
      model.assign(ids, to: skill.id)
    } else {
      pending = ids
      conflict = overlaps.joined(separator: "、") + " 将从原场景移至“" + skill.name + "”。"
      moving = true
    }
  }
}
