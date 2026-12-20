import SwiftUI
import UniformTypeIdentifiers

struct SkillsView: View {
  @State private var model = Skills.load()
  @State private var selected: UUID?
  @State private var pending: [String] = []
  @State private var conflict = ""
  @State private var deleting = false
  @State private var moving = false
  @State private var pickingIcon = false

  private let availableSymbols: [String] = [
    "sparkles", "wand.and.stars", "brain", "lightbulb", "bolt", "magnifyingglass",
    "bubble.left", "envelope", "doc.text", "pencil.line", "note.text", "quote.bubble",
    "chevron.left.forwardslash.chevron.right", "terminal", "cpu", "wrench.and.screwdriver",
    "hammer", "curlybraces",
    "briefcase", "calendar", "checklist", "chart.bar", "folder", "tray.full",
    "globe", "book", "mic", "music.note", "star", "app",
  ]

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        SettingsCard {
          HStack(spacing: 5) {
            Text("全局技能")
            InfoPopoverButton(
              "未命中场景时使用全局技能。关闭全局技能后，未匹配的听写直接输出识别原文。",
              title: "全局技能"
            )
          }
        } content: {
          VStack(alignment: .leading, spacing: 12) {
            HStack {
              Text("启用全局技能")
                .font(.system(size: 13, weight: .medium))
              Spacer()
              Toggle("全局技能", isOn: $model.enabled)
                .labelsHidden()
                .toggleStyle(.switch)
            }
            editor($model.prompt, label: "全局提示词", height: 92)
          }
          .padding(16)
        }

        SettingsCard {
          HStack(spacing: 5) {
            Text("场景技能")
            InfoPopoverButton(
              "按开始听写时的前台应用匹配。每个应用只绑定一个场景，问答和翻译不受技能影响。",
              title: "场景技能"
            )
          }
        } content: {
          HStack(alignment: .top, spacing: 18) {
          VStack(spacing: 10) {
            HStack {
              Text("场景技能").font(.headline)
              Spacer()
              Text("已开启 \(model.scenes.filter(\.enabled).count)")
                .foregroundStyle(.secondary)
                .font(.caption)
            }
            Button {
              let item = SceneSkill(name: "新技能", prompt: model.prompt)
              model.scenes.insert(item, at: 0)
              selected = item.id
            } label: {
              Label("添加技能", systemImage: "plus")
                .frame(maxWidth: .infinity)
            }
            .controlSize(.regular)

            ScrollViewReader { proxy in
              ScrollView {
                VStack(spacing: 6) {
                  ForEach($model.scenes) { $scene in
                    let isSelected = selected == scene.id
                    HStack(spacing: 8) {
                      Button {
                        selected = scene.id
                        pickingIcon = false
                      } label: {
                        HStack(spacing: 10) {
                          ZStack {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                              .fill(
                                isSelected
                                  ? Color.accentColor
                                  : Color.accentColor.opacity(0.12)
                              )
                              .frame(width: 28, height: 28)
                            Image(systemName: scene.symbol)
                              .font(.system(size: 13, weight: .semibold))
                              .foregroundStyle(isSelected ? .white : Color.accentColor)
                          }
                          VStack(alignment: .leading, spacing: 2) {
                            Text(scene.name.isEmpty ? "未命名技能" : scene.name)
                              .font(.callout.weight(.medium))
                            Text(scene.prompt)
                              .font(.caption)
                              .foregroundStyle(.secondary)
                          }
                          .lineLimit(1)
                          Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                      }
                      .buttonStyle(.plain)

                      Toggle("启用" + scene.name, isOn: $scene.enabled)
                        .labelsHidden()
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                      isSelected
                        ? Color.accentColor.opacity(0.12)
                        : Color(nsColor: .controlBackgroundColor),
                      in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                      RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                          isSelected
                            ? Color.accentColor.opacity(0.35)
                            : Color.primary.opacity(0.06),
                          lineWidth: 0.75
                        )
                    )
                    .id(scene.id)
                  }
                }
                .padding(.vertical, 2)
              }
              .frame(height: 340)
              .onChange(of: selected) {
                if let selected { proxy.scrollTo(selected) }
              }
            }
          }
          .frame(minWidth: 196, idealWidth: 224, maxWidth: 248)

          Divider()

          if let index = model.scenes.firstIndex(where: { $0.id == selected }) {
            detail($model.scenes[index]).id(selected)
          } else {
            ContentUnavailableView("请选择或添加技能", systemImage: "square.grid.2x2")
              .frame(maxWidth: .infinity, minHeight: 340)
          }
        }
          .padding(16)
        }
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 20)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    .toggleStyle(.switch)
    .largeToolbarTitle("技能")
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
    TextEditor(text: text)
      .font(.body)
      .scrollContentBackground(.hidden)
      .frame(height: height)
      .padding(10)
      .background(
        Color(nsColor: .textBackgroundColor),
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
      )
      .accessibilityLabel(label)
  }

  func detail(_ binding: Binding<SceneSkill>) -> some View {
    let skill = binding.wrappedValue
    return VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Button {
          pickingIcon.toggle()
        } label: {
          ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
              .fill(Color.accentColor.opacity(0.14))
              .frame(width: 36, height: 36)
            Image(systemName: skill.symbol)
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(Color.accentColor)
          }
          .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
              .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
          )
        }
        .buttonStyle(.plain)
        .help("点击更换图标")
        .popover(isPresented: $pickingIcon, arrowEdge: .bottom) {
          iconPicker(selection: binding.symbol)
        }

        TextField("技能名称", text: binding.name)
          .textFieldStyle(.plain)
          .font(.title3.bold())
          .labelsHidden()

        Spacer(minLength: 0)

        Button(role: .destructive) {
          deleting = true
        } label: {
          Image(systemName: "trash")
        }
        .help("删除技能")
      }

      VStack(alignment: .leading, spacing: 8) {
        Text("场景提示词").font(.headline)
        editor(binding.prompt, label: "场景提示词", height: 142)
        if skill.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Text("提示词为空时跳过此场景")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("指定应用").font(.headline)
          Spacer()
          Button("添加应用…") { choose(skill) }
            .controlSize(.small)
        }

        if skill.apps.isEmpty {
          Text("添加应用后，开启技能即可自动匹配。")
            .foregroundStyle(.secondary)
            .font(.callout)
        } else {
          VStack(spacing: 6) {
            ForEach(skill.apps, id: \.self) { id in
              HStack(spacing: 8) {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                  Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .frame(width: 22, height: 22)
                }
                Text(appName(id))
                  .font(.callout)
                  .lineLimit(1)
                  .help(id)
                Spacer()
                Button {
                  binding.wrappedValue.apps.removeAll { $0 == id }
                } label: {
                  Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("解除绑定")
              }
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
              )
            }
          }
        }
      }
    }
    .frame(minWidth: 240, maxWidth: .infinity, alignment: .leading)
  }

  private func iconPicker(selection: Binding<String>) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("选择图标")
        .font(.headline)
      LazyVGrid(
        columns: Array(repeating: GridItem(.fixed(36), spacing: 8), count: 6),
        spacing: 8
      ) {
        ForEach(availableSymbols, id: \.self) { symbol in
          let isSelected = selection.wrappedValue == symbol
          Button {
            selection.wrappedValue = symbol
            pickingIcon = false
          } label: {
            Image(systemName: symbol)
              .font(.system(size: 15, weight: .semibold))
              .frame(width: 36, height: 36)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
              )
              .foregroundStyle(isSelected ? .white : .primary)
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(14)
  }

  func appName(_ id: String) -> String {
    let name =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension()
      .lastPathComponent ?? id
    if id == "com.openai.codex" { return "Codex" }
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
