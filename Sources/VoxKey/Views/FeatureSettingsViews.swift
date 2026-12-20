import AVFoundation
import AppKit
import SwiftUI

struct InfoPopoverButton: View {
  let title: String?
  let message: String
  @State private var isPresented = false

  init(_ message: String, title: String? = nil) {
    self.title = title
    self.message = message
  }

  var body: some View {
    Button {
      isPresented.toggle()
    } label: {
      Image(systemName: "info.circle")
        .foregroundStyle(.secondary)
    }
    .buttonStyle(.plain)
    .popover(isPresented: $isPresented, arrowEdge: .trailing) {
      VStack(alignment: .leading, spacing: 6) {
        if let title {
          Text(title)
            .font(.headline)
        }
        Text(message)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(12)
      .frame(width: 260, alignment: .leading)
    }
  }
}

struct SettingsCard<Header: View, Content: View>: View {
  let header: Header
  let content: Content

  init(
    @ViewBuilder header: () -> Header,
    @ViewBuilder content: () -> Content
  ) {
    self.header = header()
    self.content = content()
  }

  init(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) where Header == Text {
    self.header = Text(title)
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      header
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)

      VStack(spacing: 0) {
        content
      }
      .background(
        Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
      )
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .shadow(color: .black.opacity(0.03), radius: 3, y: 1)
    }
  }
}

struct SettingsRow<Label: View, Control: View>: View {
  let label: Label
  let control: Control

  init(
    @ViewBuilder label: () -> Label,
    @ViewBuilder control: () -> Control
  ) {
    self.label = label()
    self.control = control()
  }

  init(
    _ title: String,
    @ViewBuilder control: () -> Control
  ) where Label == Text {
    self.label = Text(title)
    self.control = control()
  }

  var body: some View {
    HStack(spacing: 12) {
      label
        .font(.system(size: 13))
        .foregroundStyle(.primary)
      Spacer(minLength: 12)
      control
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 11)
  }
}

struct SettingsView: View {
  @AppStorage(ShortDictation.key) private var polishThreshold = ShortDictation.defaultThreshold
  @AppStorage(DoubaoSpeechProviderAdapter.accuracyKey) private var accuracyFirst = false
  @AppStorage("mic") private var selectedMicrophone = ""
  @AppStorage("indicator") private var showRecordingIndicator = true
  @State private var showingFailureLog = false

  private var polishThresholdOptions: [Int] {
    let presets = [0, 5, 10, 15, 20, 30]
    if presets.contains(polishThreshold) { return presets }
    return (presets + [polishThreshold]).sorted()
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        ShortcutsSettingsSections()

        SettingsCard {
          HStack(spacing: 5) {
            Text("语音输入")
            InfoPopoverButton(
              "录音会发送给模型服务中选定的语音转写服务。单次最长 5 分钟。",
              title: "语音输入"
            )
          }
        } content: {
          SettingsRow("麦克风") {
            Picker("", selection: $selectedMicrophone) {
              Text("系统默认").tag("")
              ForEach(Capture.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
          }
          Divider().padding(.leading, 16)
          SettingsRow("豆包识别模式") {
            Picker("", selection: $accuracyFirst) {
              Text("速度优先（中英文）").tag(false)
              Text("准确率优先（多语种）").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
          }
          Divider().padding(.leading, 16)
          SettingsRow("显示录音状态提示") {
            Toggle("", isOn: $showRecordingIndicator)
              .labelsHidden()
              .toggleStyle(.switch)
          }
        }

        SettingsCard("听写润色") {
          SettingsRow {
            HStack(spacing: 5) {
              Text("短句跳过润色")
              InfoPopoverButton(
                "字数不含标点和空格。短句直接输入转写原文，选“关闭”则全部润色。翻译和快速问答不受影响。",
                title: "短句跳过润色"
              )
            }
          } control: {
            Picker("", selection: $polishThreshold) {
              ForEach(polishThresholdOptions, id: \.self) { count in
                Text(count == 0 ? "关闭" : "少于 \(count) 字").tag(count)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
          }
        }

        RecordingSettings()

        SettingsCard {
          HStack(spacing: 5) {
            Text("故障日志")
            InfoPopoverButton(
              "记录语音转写或文本润色失败时的诊断信息。",
              title: "故障日志"
            )
          }
        } content: {
          SettingsRow("诊断信息") {
            Button("查看错误日志") { showingFailureLog = true }
          }
        }
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 20)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    .largeToolbarTitle("设置")
    .sheet(isPresented: $showingFailureLog) { FailureLogView() }
  }
}

struct AISettingsView: View {
  private enum EditingTarget: Identifiable {
    case speech(UUID)
    case text(UUID)

    var id: UUID {
      switch self {
      case .speech(let id), .text(let id): id
      }
    }
  }

  @State private var settings: AIServiceSettings
  @State private var storageWarning: String?
  @State private var editingTarget: EditingTarget?
  @State private var hoveredID: UUID?

  init() {
    do {
      _settings = State(initialValue: try AIServiceStore.load())
      _storageWarning = State(initialValue: AIServiceStore.migrationWarning)
    } catch {
      _settings = State(initialValue: .defaults)
      _storageWarning = State(initialValue: "无法读取本地模型服务配置：\(error.localizedDescription)")
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 26) {
        if let storageWarning {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text(storageWarning)
              .font(.callout)
              .foregroundStyle(.primary)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          .background(
            Color.orange.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
          )
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.75)
          )
        }

        // 第一块：语音转写
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "语音转写", count: settings.speechServices.count) {
            Menu {
              ForEach(SpeechServiceProvider.allCases) { provider in
                Button {
                  let added = settings.addSpeechService(provider)
                  editingTarget = .speech(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.speechServices.enumerated()), id: \.element.id) { index, service in
              let isSelected = settings.selectedSpeechServiceID == service.id
              let isConfigured =
                !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.name.isEmpty ? service.provider.title : service.name,
                subtitle: speechSubtitle(for: service),
                statusBadge: isConfigured ? nil : "未配置",
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedSpeechServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .speech(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedSpeechServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .speech(service.id)
                }
                if settings.speechServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeSpeechService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.speechServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("单击切换当前使用的转写服务，双击列表项或点击“配置”设置 API Key 与资源 ID。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }

        // 第二块：文本润色
        VStack(alignment: .leading, spacing: 10) {
          sectionHeader(title: "文本润色", count: settings.textServices.count) {
            Menu {
              ForEach(TextModelProvider.allCases) { provider in
                Button {
                  let added = settings.addTextService(provider)
                  editingTarget = .text(added.id)
                } label: {
                  Text(provider.title)
                }
              }
            } label: {
              Label("添加", systemImage: "plus")
                .font(.subheadline.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          }

          serviceListCard {
            ForEach(Array(settings.textServices.enumerated()), id: \.element.id) { index, service in
              let isSelected = settings.selectedTextServiceID == service.id
              let isConfigured =
                !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

              ServiceListRow(
                iconAssetName: service.provider.iconAssetName,
                title: service.name.isEmpty ? service.provider.title : service.name,
                subtitle: textSubtitle(for: service),
                statusBadge: isConfigured ? nil : "未配置",
                isSelected: isSelected,
                isConfigured: isConfigured,
                isHovered: hoveredID == service.id,
                onSelect: {
                  settings.selectedTextServiceID = service.id
                },
                onConfigure: {
                  editingTarget = .text(service.id)
                }
              )
              .onHover { hovering in
                if hovering {
                  hoveredID = service.id
                } else if hoveredID == service.id {
                  hoveredID = nil
                }
              }
              .contextMenu {
                Button("设为当前服务") {
                  settings.selectedTextServiceID = service.id
                }
                Button("配置服务…") {
                  editingTarget = .text(service.id)
                }
                if settings.textServices.count > 1 {
                  Divider()
                  Button("移除服务", role: .destructive) {
                    settings.removeTextService(id: service.id)
                  }
                }
              }

              if index + 1 < settings.textServices.count {
                Divider()
                  .padding(.leading, 64)
              }
            }
          }

          Text("听写技能、快速问答和翻译使用当前启用的文本润色服务。双击列表项可修改 API Key 与模型名称。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
        }
      }
      .padding(.horizontal, PageLayout.horizontalPadding)
      .padding(.top, 20)
      .padding(.bottom, 36)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.background)
    .largeToolbarTitle("模型服务")
    .onChange(of: settings) { saveSettings() }
    .sheet(item: $editingTarget) { target in
      switch target {
      case .speech(let id):
        if let binding = speechServiceBinding(for: id) {
          SpeechServiceConfigSheet(
            service: binding,
            canRemove: settings.speechServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeSpeechService(id: id)
            }
          )
        }
      case .text(let id):
        if let binding = textServiceBinding(for: id) {
          TextServiceConfigSheet(
            service: binding,
            canRemove: settings.textServices.count > 1,
            onRemove: {
              editingTarget = nil
              settings.removeTextService(id: id)
            }
          )
        }
      }
    }
  }

  private func sectionHeader<Accessory: View>(
    title: String,
    count: Int,
    @ViewBuilder accessory: () -> Accessory
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(title)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
      Text("\(count)")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.tertiary)
      Spacer(minLength: 0)
      accessory()
    }
    .padding(.horizontal, 4)
  }

  private func serviceListCard<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(spacing: 0) {
      content()
    }
    .background(
      Color(nsColor: .controlBackgroundColor),
      in: RoundedRectangle(cornerRadius: 12, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .shadow(color: .black.opacity(0.03), radius: 3, y: 1)
  }

  private func speechSubtitle(for service: SpeechService) -> String {
    let resource = service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
    if resource.isEmpty {
      return "\(service.provider.title) · 未填模型资源 ID"
    }
    return "\(service.provider.title) · \(resource)"
  }

  private func textSubtitle(for service: TextModelService) -> String {
    let model = service.model.trimmingCharacters(in: .whitespacesAndNewlines)
    if model.isEmpty {
      return "\(service.provider.title) · 未填模型名称"
    }
    return "\(service.provider.title) · \(model)"
  }

  private func speechServiceBinding(for id: UUID) -> Binding<SpeechService>? {
    guard settings.speechServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.speechServices.first { $0.id == id } ?? SpeechService(id: id)
      },
      set: { updated in
        if let index = settings.speechServices.firstIndex(where: { $0.id == id }) {
          settings.speechServices[index] = updated
        }
      }
    )
  }

  private func textServiceBinding(for id: UUID) -> Binding<TextModelService>? {
    guard settings.textServices.contains(where: { $0.id == id }) else { return nil }
    return Binding(
      get: {
        settings.textServices.first { $0.id == id } ?? TextModelService(id: id)
      },
      set: { updated in
        if let index = settings.textServices.firstIndex(where: { $0.id == id }) {
          settings.textServices[index] = updated
        }
      }
    )
  }

  private func saveSettings() {
    do {
      try AIServiceStore.save(settings)
      storageWarning = nil
    } catch {
      storageWarning = "本地配置保存失败：\(error.localizedDescription)"
    }
  }
}

private struct ProviderIconBadge: View {
  let assetName: String
  var size: CGFloat = 36

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        .fill(Color(nsColor: .textBackgroundColor))
      Image(assetName)
        .resizable()
        .interpolation(.high)
        .scaledToFit()
        .padding(size * 0.17)
    }
    .frame(width: size, height: size)
    .overlay(
      RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
  }
}

private struct ServiceListRow: View {
  let iconAssetName: String
  let title: String
  let subtitle: String
  let statusBadge: String?
  let isSelected: Bool
  let isConfigured: Bool
  let isHovered: Bool
  let onSelect: () -> Void
  let onConfigure: () -> Void

  var body: some View {
    HStack(spacing: 14) {
      ProviderIconBadge(assetName: iconAssetName, size: 36)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if isSelected && isConfigured {
            Text("当前使用")
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(Color.accentColor)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                Color.accentColor.opacity(0.12),
                in: Capsule()
              )
          } else if let statusBadge {
            Text(statusBadge)
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.orange)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                Color.orange.opacity(0.12),
                in: Capsule()
              )
          }
        }

        Text(subtitle)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 12)

      HStack(spacing: 10) {
        if !isConfigured {
          Button("配置") {
            onConfigure()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .buttonBorderShape(.capsule)
        } else if isHovered {
          Button {
            onConfigure()
          } label: {
            Label("设置", systemImage: "slider.horizontal.3")
              .font(.system(size: 12, weight: .medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .buttonBorderShape(.capsule)
          .transition(.opacity)
        }

        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 18, weight: .medium))
          .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.35))
          .help(isSelected ? "当前已启用" : "单击设为当前服务")
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(isHovered ? Color.primary.opacity(0.04) : Color.clear)
    .contentShape(Rectangle())
    .onTapGesture(count: 2) {
      onConfigure()
    }
    .onTapGesture(count: 1) {
      onSelect()
    }
    .animation(.easeOut(duration: 0.14), value: isHovered)
  }
}

private struct SpeechServiceConfigSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var service: SpeechService
  let canRemove: Bool
  let onRemove: () -> Void

  @State private var isValidating = false
  @State private var validationMessage: String?

  private var canValidate: Bool {
    !isValidating
      && !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !service.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        ProviderIconBadge(assetName: service.provider.iconAssetName, size: 40)
        VStack(alignment: .leading, spacing: 2) {
          Text(service.name.isEmpty ? service.provider.title : service.name)
            .font(.headline)
          Text("语音转写 · \(service.provider.title)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 20)
      .padding(.top, 18)
      .padding(.bottom, 12)

      Divider()

      Form {
        Section {
          TextField("服务名称", text: $service.name)
          LabeledContent("服务商", value: service.provider.title)
          SecureField("API Key", text: $service.apiKey)
            .textContentType(.password)
          TextField("模型资源 ID", text: $service.resourceID)
            .autocorrectionDisabled()
        } footer: {
          Text(
            "豆包 API Key 使用火山引擎账号凭证，资源 ID 可在火山引擎控制台查看。验证会发送约 2 秒的内置中文样音并消耗少量识别额度。密钥保存在 VoxKey 的本地配置文件中；识别时会发送给所选服务商。"
          )
        }

        if let validationMessage {
          Section {
            Label(
              validationMessage,
              systemImage: validationMessage.hasPrefix("识别成功")
                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(validationMessage.hasPrefix("识别成功") ? .green : .orange)
            .font(.callout)
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack(spacing: 10) {
        Button {
          Task { await validate() }
        } label: {
          if isValidating {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text("验证中…")
            }
          } else {
            Text("验证连接")
          }
        }
        .disabled(!canValidate)

        if canRemove {
          Button("移除服务", role: .destructive) {
            onRemove()
          }
        }

        Spacer(minLength: 0)

        Button("完成") {
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
    }
    .frame(width: 480, height: 390)
  }

  @MainActor
  private func validate() async {
    isValidating = true
    validationMessage = nil
    defer { isValidating = false }
    do {
      validationMessage =
        "识别成功 · " + (try await service.provider.makeAdapter().validate(service: service))
    } catch {
      validationMessage = error.localizedDescription
    }
  }
}

private struct TextServiceConfigSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var service: TextModelService
  let canRemove: Bool
  let onRemove: () -> Void

  @State private var isValidating = false
  @State private var validationMessage: String?

  private var canValidate: Bool {
    !isValidating
      && !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        ProviderIconBadge(assetName: service.provider.iconAssetName, size: 40)
        VStack(alignment: .leading, spacing: 2) {
          Text(service.name.isEmpty ? service.provider.title : service.name)
            .font(.headline)
          Text("文本润色 · \(service.provider.title)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 20)
      .padding(.top, 18)
      .padding(.bottom, 12)

      Divider()

      Form {
        Section {
          TextField("服务名称", text: $service.name)
          LabeledContent("服务商", value: service.provider.title)
          SecureField("API Key", text: $service.apiKey)
            .textContentType(.password)
          TextField("模型名称", text: $service.model)
            .autocorrectionDisabled()
        } footer: {
          Text("听写技能、快速问答和翻译使用这里选定的服务。模型默认为 deepseek-flash，可按服务商提供的模型名称修改。连接验证会发送一条简短请求并消耗少量额度。")
        }

        if let validationMessage {
          Section {
            Label(
              validationMessage,
              systemImage: validationMessage.hasPrefix("连接成功")
                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(validationMessage.hasPrefix("连接成功") ? .green : .orange)
            .font(.callout)
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack(spacing: 10) {
        Button {
          Task { await validate() }
        } label: {
          if isValidating {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text("验证中…")
            }
          } else {
            Text("验证连接")
          }
        }
        .disabled(!canValidate)

        if canRemove {
          Button("移除服务", role: .destructive) {
            onRemove()
          }
        }

        Spacer(minLength: 0)

        Button("完成") {
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
    }
    .frame(width: 480, height: 380)
  }

  @MainActor
  private func validate() async {
    isValidating = true
    validationMessage = nil
    defer { isValidating = false }
    do {
      validationMessage = try await service.provider.makeAdapter().validate(service: service)
    } catch {
      validationMessage = error.localizedDescription
    }
  }
}

private struct FailureLogView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var contents = FailureLog.read()

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("错误日志").font(.title2)
      TextEditor(text: .constant(contents))
        .font(.system(.body, design: .monospaced))
        .frame(minWidth: 620, minHeight: 360)
      HStack {
        Button("刷新") { contents = FailureLog.read() }
        Button("复制") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(contents, forType: .string)
        }
        Spacer()
        Button("关闭") { dismiss() }
      }
    }
    .padding(20)
  }
}
