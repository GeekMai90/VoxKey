import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

struct SpeechServiceConfigSheet: View {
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

struct TextServiceConfigSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var service: TextModelService
  let canRemove: Bool
  let onRemove: () -> Void

  @State private var isValidating = false
  @State private var validationMessage: String?
  @State private var isFetchingModels = false
  @State private var fetchedModels: [String] = []
  @State private var showingModelPicker = false
  @State private var modelFilter = ""
  @State private var hoveredModelID: String?

  private var canValidate: Bool {
    !isValidating && service.isConfigured
  }

  private var canFetchModels: Bool {
    !isFetchingModels
      && service.resolvedBaseURL != nil
      && (!service.requiresAPIKey
        || !service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  private var filteredModels: [String] {
    let query = modelFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !query.isEmpty else { return fetchedModels }
    return fetchedModels.filter { $0.lowercased().contains(query) }
  }

  private var footerHelpText: String {
    switch service.provider {
    case .deepSeek:
      "听写技能和翻译使用这里选定的服务。模型默认为 deepseek-flash，可点击「获取模型」选择或手动填写。连接验证会发送一条简短请求并消耗少量额度。"
    case .doubaoArk:
      "支持火山方舟托管的所有文本大模型（豆包、DeepSeek、Kimi、GLM 等）。填写火山方舟控制台（API Key 管理）创建的密钥后，点击「获取模型」即可选择，也可手动填写模型 ID 或推理接入点（ep-…）。"
    case .openAICompatible:
      "支持任意 OpenAI 兼容服务（如 Ollama、LM Studio、Groq、硅基流动、通义千问等）。填写 http://127.0.0.1 或 localhost 本地地址时，API Key 可留空。"
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        ProviderIconBadge(assetName: service.provider.iconAssetName, size: 40)
        VStack(alignment: .leading, spacing: 2) {
          Text(service.name.isEmpty ? service.provider.title : service.name)
            .font(.headline)
          HStack(spacing: 5) {
            Text("文本润色 · \(service.provider.title)")
              .font(.caption)
              .foregroundStyle(.secondary)
            InfoPopoverButton(footerHelpText, title: "\(service.provider.title) 配置说明")
          }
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
          if service.provider.showsBaseURLField {
            TextField(
              "接口地址 (Base URL)",
              text: $service.baseURL,
              prompt: Text(
                service.provider == .doubaoArk
                  ? service.provider.defaultBaseURL
                  : "例如 http://127.0.0.1:11434/v1"
              )
            )
            .autocorrectionDisabled()
          }
          SecureField(
            service.requiresAPIKey ? "API Key" : "API Key（本地可留空）",
            text: $service.apiKey
          )
          .textContentType(.password)
          HStack(spacing: 8) {
            TextField(
              "模型名称",
              text: $service.model,
              prompt: Text(
                service.provider == .openAICompatible
                  ? "例如 qwen2.5:7b"
                  : service.provider.defaultModel
              )
            )
            .autocorrectionDisabled()

            Button {
              if fetchedModels.isEmpty {
                Task { await fetchModels(openPopoverOnSuccess: true) }
              } else {
                showingModelPicker.toggle()
              }
            } label: {
              if isFetchingModels {
                ProgressView().controlSize(.small)
              } else if fetchedModels.isEmpty {
                Text("获取模型")
              } else {
                HStack(spacing: 4) {
                  Text("选择")
                  Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                }
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!canFetchModels)
            .popover(isPresented: $showingModelPicker, arrowEdge: .bottom) {
              modelPickerPopover
            }
          }
          if service.provider == .doubaoArk {
            Toggle(isOn: $service.enableFastTier) {
              HStack(spacing: 5) {
                Text("低延迟模式")
                InfoPopoverButton(
                  "请求时附加 service_tier=fast，可明显加快长句润色出字速率。按量单价约为常规模式的 2 倍；不支持该模式的模型或触发限流时会自动降级为常规模式。",
                  title: "低延迟模式（service_tier=fast）"
                )
              }
            }
          }
        }
      }
      .formStyle(.grouped)

      if let validationMessage {
        let isSuccess = validationMessage.hasPrefix("连接成功")
        VStack(alignment: .leading, spacing: 6) {
          Label(
            validationMessage,
            systemImage: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(isSuccess ? .green : .orange)
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)

          if service.provider == .doubaoArk, validationMessage.contains("尚未开通模型"),
            let url = URL(
              string: "https://console.volcengine.com/ark/region:ark+cn-beijing/openManagement")
          {
            Button {
              NSWorkspace.shared.open(url)
            } label: {
              Label("前往火山方舟「开通管理」开通模型", systemImage: "arrow.up.right.square")
                .font(.caption.weight(.medium))
            }
            .buttonStyle(.link)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
          (isSuccess ? Color.green : Color.orange).opacity(0.10),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
      }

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
    .frame(
      width: 520,
      height: (service.provider == .doubaoArk ? 420 : (service.provider.showsBaseURLField ? 380 : 340))
        + (validationMessage == nil ? 0 : 48)
    )
  }

  private var modelPickerPopover: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
        TextField("搜索模型（如 lite / glm / kimi）", text: $modelFilter)
          .textFieldStyle(.plain)
          .font(.system(size: 13))
          .autocorrectionDisabled()
        if !modelFilter.isEmpty {
          Button {
            modelFilter = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 12))
              .foregroundStyle(.tertiary)
          }
          .buttonStyle(.plain)
        }
        Button {
          Task { await fetchModels(openPopoverOnSuccess: true) }
        } label: {
          if isFetchingModels {
            ProgressView().controlSize(.mini)
          } else {
            Image(systemName: "arrow.clockwise")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
          }
        }
        .buttonStyle(.plain)
        .disabled(!canFetchModels)
        .help("重新拉取模型列表")
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)

      Divider()

      if filteredModels.isEmpty {
        VStack(spacing: 6) {
          Text("没有匹配的模型")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(filteredModels, id: \.self) { modelID in
              let isSelected =
                service.model.trimmingCharacters(in: .whitespacesAndNewlines) == modelID
              let isHovered = hoveredModelID == modelID
              Button {
                service.model = modelID
                showingModelPicker = false
              } label: {
                HStack(spacing: 8) {
                  Text(modelID)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer(minLength: 0)
                  if isSelected {
                    Image(systemName: "checkmark")
                      .font(.system(size: 11, weight: .semibold))
                      .foregroundStyle(Color.accentColor)
                  }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                  isSelected
                    ? Color.accentColor.opacity(0.14)
                    : (isHovered ? Color.primary.opacity(0.06) : Color.clear),
                  in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .onHover { hovering in
                if hovering {
                  hoveredModelID = modelID
                } else if hoveredModelID == modelID {
                  hoveredModelID = nil
                }
              }
            }
          }
          .padding(6)
        }
        .frame(height: 240)
      }

      Divider()

      HStack {
        Text("共 \(fetchedModels.count) 个可用文本模型")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer(minLength: 0)
        Text("点选自动填入")
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
    }
    .frame(width: 340)
  }

  @MainActor
  private func fetchModels(openPopoverOnSuccess: Bool) async {
    isFetchingModels = true
    validationMessage = nil
    defer { isFetchingModels = false }
    do {
      fetchedModels = try await service.provider.makeAdapter().listModels(service: service)
      modelFilter = ""
      if openPopoverOnSuccess {
        showingModelPicker = true
      }
    } catch {
      showingModelPicker = false
      validationMessage = error.localizedDescription
    }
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

struct QuickAskServiceConfigSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var service: QuickAskService
  let canRemove: Bool
  let onRemove: () -> Void

  @State private var isValidating = false
  @State private var validationMessage: String?
  @State private var isSigningIn = false
  @State private var authError: String?
  @State private var signInTask: Task<Void, Never>?
  @State private var isLoadingModels = false
  @State private var modelsError: String?

  private var canValidate: Bool {
    !isValidating && !isSigningIn && !isLoadingModels && service.isConfigured
  }

  private var selectedModelDescription: String? {
    service.availableModels.first(where: { $0.slug == service.model })?.description
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        ProviderIconBadge(assetName: service.provider.iconAssetName, size: 40)
        VStack(alignment: .leading, spacing: 2) {
          Text(service.displayTitle)
            .font(.headline)
          Text("快速问答 · \(service.provider.title)")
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
        if service.provider == .chatGPT {
          Section("ChatGPT 订阅账号") {
            if let auth = service.chatGPTAuth, auth.isValid {
              HStack(spacing: 10) {
                Label(auth.accountSummary, systemImage: "checkmark.circle.fill")
                  .foregroundStyle(.green)
                  .font(.callout)
                Spacer(minLength: 8)
                Button("重新登录") {
                  startSignIn()
                }
                .disabled(isSigningIn)
                Button("退出登录", role: .destructive) {
                  service.chatGPTAuth = nil
                  service.availableModels = []
                  service.model = ""
                  validationMessage = nil
                  authError = nil
                  modelsError = nil
                }
                .disabled(isSigningIn)
              }
            } else {
              HStack(spacing: 10) {
                if isSigningIn {
                  ProgressView().controlSize(.small)
                  Text("正在浏览器中等待授权…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                  Spacer(minLength: 8)
                  Button("取消") {
                    signInTask?.cancel()
                    signInTask = nil
                    isSigningIn = false
                  }
                } else {
                  Text("尚未登录 ChatGPT 订阅账号")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                  Spacer(minLength: 8)
                  Button("登录 ChatGPT 订阅") {
                    startSignIn()
                  }
                  .buttonStyle(.borderedProminent)
                }
              }
            }

            if let authError {
              Label(authError, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.callout)
            }
          }
        }

        Section {
          TextField("服务名称", text: $service.name)
          LabeledContent("服务商", value: service.provider.title)

          if service.provider == .chatGPT {
            chatGPTModelRow
            Picker("思考强度", selection: $service.reasoningEffort) {
              ForEach(ChatGPTReasoningEffort.allCases) { effort in
                Text(effort.title).tag(effort)
              }
            }
            .pickerStyle(.menu)
            Toggle(isOn: $service.enableFastMode) {
              HStack(spacing: 5) {
                Text("快速模式（Fast）")
                InfoPopoverButton(
                  "对应 OpenAI Codex 的 Fast 模式（service_tier=priority），可明显加快生成速度而不降低回答质量，但会按更高倍率消耗订阅额度；不支持的模型会自动降级。",
                  title: "快速模式（Fast）"
                )
              }
            }
            Toggle("启用联网搜索", isOn: $service.enableWebSearch)
            if let description = selectedModelDescription, !description.isEmpty {
              Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let modelsError {
              Label(modelsError, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
            }
          } else {
            SecureField("API Key", text: $service.apiKey)
              .textContentType(.password)

            HStack(spacing: 8) {
              TextField("模型名称", text: $service.model)
                .autocorrectionDisabled()
              Menu {
                ForEach(service.provider.presetModels, id: \.self) { preset in
                  Button(preset) {
                    service.model = preset
                  }
                }
              } label: {
                Image(systemName: "chevron.up.chevron.down")
                  .font(.caption)
              }
              .menuStyle(.borderlessButton)
              .fixedSize()
              .help("选择常用模型")
            }

            Toggle("启用联网搜索", isOn: $service.enableWebSearch)
          }
        } footer: {
          if service.provider == .chatGPT {
            Text("模型列表直接从当前登录的 ChatGPT 订阅服务端动态获取，点击右侧刷新按钮可随时拉取最新可用模型。")
          } else {
            Text("DeepSeek 联网问答默认使用 deepseek-v4-pro 并开启服务端联网搜索（deepseek_web_search），与文本润色所用的 deepseek-flash 相互独立。")
          }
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
            signInTask?.cancel()
            onRemove()
          }
        }

        Spacer(minLength: 0)

        Button("完成") {
          signInTask?.cancel()
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
    }
    .frame(width: 520, height: service.provider == .chatGPT ? 490 : 410)
    .task {
      if service.provider == .chatGPT, service.chatGPTAuth?.isValid == true {
        await refreshChatGPTModels()
      }
    }
    .onDisappear {
      signInTask?.cancel()
    }
  }

  @ViewBuilder
  private var chatGPTModelRow: some View {
    if service.chatGPTAuth?.isValid != true {
      LabeledContent("模型") {
        Text("登录后自动获取")
          .foregroundStyle(.secondary)
      }
    } else if isLoadingModels && service.availableModels.isEmpty {
      LabeledContent("模型") {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("正在获取可用模型…")
            .foregroundStyle(.secondary)
        }
      }
    } else if !service.availableModels.isEmpty {
      HStack(spacing: 8) {
        Picker("模型", selection: $service.model) {
          if !service.model.isEmpty
            && !service.availableModels.contains(where: { $0.slug == service.model })
          {
            Text(service.model).tag(service.model)
          }
          ForEach(service.availableModels) { option in
            Text(option.pickerTitle).tag(option.slug)
          }
        }
        .pickerStyle(.menu)

        Button {
          Task { await refreshChatGPTModels() }
        } label: {
          if isLoadingModels {
            ProgressView().controlSize(.small)
          } else {
            Image(systemName: "arrow.clockwise")
          }
        }
        .buttonStyle(.borderless)
        .disabled(isLoadingModels)
        .help("从 ChatGPT 服务端刷新模型列表")
      }
    } else {
      HStack(spacing: 8) {
        LabeledContent("模型") {
          Text("未能获取模型列表")
            .foregroundStyle(.secondary)
        }
        Button("重新获取") {
          Task { await refreshChatGPTModels() }
        }
        .controlSize(.small)
        .disabled(isLoadingModels)
      }
    }
  }

  @MainActor
  private func startSignIn() {
    signInTask?.cancel()
    authError = nil
    validationMessage = nil
    modelsError = nil
    isSigningIn = true
    signInTask = Task {
      defer {
        isSigningIn = false
        signInTask = nil
      }
      do {
        let session = try await ChatGPTAuthService.signIn()
        service.chatGPTAuth = session
        await refreshChatGPTModels()
      } catch is CancellationError {
        // 用户主动取消登录，无需提示错误
      } catch {
        authError = error.localizedDescription
      }
    }
  }

  @MainActor
  private func refreshChatGPTModels() async {
    guard service.provider == .chatGPT, service.chatGPTAuth?.isValid == true else { return }
    isLoadingModels = true
    modelsError = nil
    defer { isLoadingModels = false }
    do {
      let models = try await ChatGPTQuickAskProviderAdapter.fetchModels(service: service)
      service.availableModels = models
      if service.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !models.contains(where: { $0.slug == service.model })
      {
        service.model = models.first?.slug ?? ""
      }
    } catch is CancellationError {
      // ignore
    } catch {
      modelsError = error.localizedDescription
    }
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
