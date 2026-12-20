import AVFoundation
import AppKit
import SwiftUI

struct SettingsView: View {
  var body: some View {
    Form {
      ShortcutsSettingsSections()
    }
    .formStyle(.grouped)
    .padding(.horizontal, 24)
    .padding(.top, 12)
    .navigationTitle("设置")
  }
}

struct SpeechSettingsView: View {
  @AppStorage(ShortDictation.key) private var polishThreshold = ShortDictation.defaultThreshold
  @AppStorage(DoubaoSpeechProviderAdapter.accuracyKey) private var accuracyFirst = false
  @AppStorage("mic") private var selectedMicrophone = ""
  @AppStorage("indicator") private var showRecordingIndicator = true
  @State private var selectedServiceName = "未配置"

  var body: some View {
    Form {
      Section {
        LabeledContent("当前识别服务", value: selectedServiceName)
        Picker("豆包识别模式", selection: $accuracyFirst) {
          Text("速度优先（中英文）").tag(false)
          Text("准确率优先（多语种）").tag(true)
        }
        Picker("麦克风", selection: $selectedMicrophone) {
          Text("系统默认").tag("")
          ForEach(Capture.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
        }
        Toggle("显示录音状态提示", isOn: $showRecordingIndicator)
      } header: {
        Text("语音输入")
      } footer: {
        Text("录音会发送给模型服务中选定的语音识别服务。单次最长 3 分钟。")
      }
      Section {
        Stepper(value: $polishThreshold, in: ShortDictation.range) {
          LabeledContent(
            "短句跳过润色", value: polishThreshold == 0 ? "关闭" : "少于 \(polishThreshold) 字")
        }
      } header: {
        Text("听写润色")
      } footer: {
        Text("字数不含标点和空格。短句直接输入转写原文，设为 0 可关闭。翻译和快速问答不受影响。")
      }
      RecordingSettings()
    }
    .formStyle(.grouped)
    .padding(.horizontal, 24)
    .padding(.top, 12)
    .navigationTitle("语音输入")
    .onAppear(perform: refreshService)
  }

  private func refreshService() {
    selectedServiceName = (try? AIServiceStore.load())?.activeSpeechService?.name ?? "未配置"
  }
}

struct AISettingsView: View {
  @State private var settings: AIServiceSettings
  @State private var storageMessage: String?
  @State private var speechMessage: String?
  @State private var textMessage: String?
  @State private var validatingSpeechID: UUID?
  @State private var validatingTextID: UUID?
  @State private var showingFailureLog = false

  init() {
    do {
      _settings = State(initialValue: try AIServiceStore.load())
      _storageMessage = State(initialValue: AIServiceStore.migrationWarning)
    } catch {
      _settings = State(initialValue: .defaults)
      _storageMessage = State(initialValue: "无法读取本地模型服务配置：\(error.localizedDescription)")
    }
  }

  private var activeSpeechIndex: Int? {
    guard let id = settings.selectedSpeechServiceID else { return nil }
    return settings.speechServices.firstIndex { $0.id == id }
  }

  private var activeTextIndex: Int? {
    guard let id = settings.selectedTextServiceID else { return nil }
    return settings.textServices.firstIndex { $0.id == id }
  }

  var body: some View {
    Form {
      Section {
        Picker("当前服务", selection: $settings.selectedSpeechServiceID) {
          ForEach(settings.speechServices) { service in
            Text(service.name).tag(Optional(service.id))
          }
        }

        if let index = activeSpeechIndex {
          TextField("服务名称", text: $settings.speechServices[index].name)
          Text("服务商 · \(settings.speechServices[index].provider.title)")
            .font(.callout).foregroundStyle(.secondary)
          SecureField("API Key", text: $settings.speechServices[index].apiKey)
            .textContentType(.password)
            .textFieldStyle(.roundedBorder)
          TextField("模型资源 ID", text: $settings.speechServices[index].resourceID)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()

          HStack {
            Button {
              Task { await validateSpeechService(settings.speechServices[index].id) }
            } label: {
              if validatingSpeechID == settings.speechServices[index].id {
                ProgressView().controlSize(.small).padding(.horizontal, 5)
              } else {
                Text("验证连接")
              }
            }
            .disabled(
              validatingSpeechID != nil
                || settings.speechServices[index].apiKey.trimmingCharacters(
                  in: .whitespacesAndNewlines
                ).isEmpty
                || settings.speechServices[index].resourceID.trimmingCharacters(
                  in: .whitespacesAndNewlines
                ).isEmpty)

            if settings.speechServices.count > 1 {
              Button("移除服务", role: .destructive) {
                settings.removeSpeechService(id: settings.speechServices[index].id)
                speechMessage = nil
              }
            }
          }
        }
        Menu("添加转写服务") {
          ForEach(SpeechServiceProvider.allCases) { provider in
            Button(provider.title) { settings.addSpeechService(provider) }
          }
        }
        if let speechMessage {
          Label(
            speechMessage,
            systemImage: speechMessage.hasPrefix("识别成功")
              ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(speechMessage.hasPrefix("识别成功") ? .green : .orange)
          .font(.callout)
        }
      } header: {
        Text("语音转写")
      } footer: {
        Text(
          "豆包 API Key 使用火山引擎账号凭证，资源 ID 可在火山引擎控制台查看。验证会发送约 2 秒的内置中文样音并消耗少量识别额度。密钥保存在 VoxKey 的本地配置文件中；识别时会发送给所选服务商。"
        )
      }

      Section {
        Picker("当前服务", selection: $settings.selectedTextServiceID) {
          ForEach(settings.textServices) { service in
            Text(service.name).tag(Optional(service.id))
          }
        }

        if let index = activeTextIndex {
          TextField("服务名称", text: $settings.textServices[index].name)
          Text("服务商 · \(settings.textServices[index].provider.title)")
            .font(.callout).foregroundStyle(.secondary)
          SecureField("API Key", text: $settings.textServices[index].apiKey)
            .textContentType(.password)
            .textFieldStyle(.roundedBorder)
          TextField("模型名称", text: $settings.textServices[index].model)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()

          HStack {
            Button {
              Task { await validateTextService(settings.textServices[index].id) }
            } label: {
              if validatingTextID == settings.textServices[index].id {
                ProgressView().controlSize(.small).padding(.horizontal, 5)
              } else {
                Text("验证连接")
              }
            }
            .disabled(
              validatingTextID != nil
                || settings.textServices[index].apiKey.trimmingCharacters(
                  in: .whitespacesAndNewlines
                ).isEmpty
                || settings.textServices[index].model.trimmingCharacters(
                  in: .whitespacesAndNewlines
                ).isEmpty)

            if settings.textServices.count > 1 {
              Button("移除服务", role: .destructive) {
                settings.removeTextService(id: settings.textServices[index].id)
                textMessage = nil
              }
            }
          }
        }
        Menu("添加文本服务") {
          ForEach(TextModelProvider.allCases) { provider in
            Button(provider.title) { settings.addTextService(provider) }
          }
        }
        if let textMessage {
          Label(
            textMessage,
            systemImage: textMessage.hasPrefix("连接成功")
              ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(textMessage.hasPrefix("连接成功") ? .green : .orange)
          .font(.callout)
        }
      } header: {
        Text("文本处理 · DeepSeek")
      } footer: {
        Text("听写技能、快速问答和翻译使用这里选定的服务。模型默认为 deepseek-flash，可按服务商提供的模型名称修改。连接验证会发送一条简短请求并消耗少量额度。")
      }

      if let storageMessage {
        Section {
          Label(
            storageMessage,
            systemImage: storageMessage.hasPrefix("已保存")
              ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(storageMessage.hasPrefix("已保存") ? .green : .orange)
          .font(.callout)
        }
      }
      Section("故障日志") {
        Button("查看错误日志") { showingFailureLog = true }
      }
    }
    .formStyle(.grouped)
    .padding(.horizontal, 24)
    .padding(.top, 12)
    .navigationTitle("模型服务")
    .onChange(of: settings) { saveSettings() }
    .sheet(isPresented: $showingFailureLog) { FailureLogView() }
  }

  private func saveSettings() {
    do {
      try AIServiceStore.save(settings)
      storageMessage = "已保存到 VoxKey 本地配置"
    } catch {
      storageMessage = "本地配置保存失败：\(error.localizedDescription)"
    }
  }

  @MainActor
  private func validateSpeechService(_ id: UUID) async {
    guard let service = settings.speechServices.first(where: { $0.id == id }) else { return }
    validatingSpeechID = id
    speechMessage = nil
    defer { validatingSpeechID = nil }
    do {
      speechMessage =
        "识别成功 · " + (try await service.provider.makeAdapter().validate(service: service))
    } catch {
      speechMessage = error.localizedDescription
    }
  }

  @MainActor
  private func validateTextService(_ id: UUID) async {
    guard let service = settings.textServices.first(where: { $0.id == id }) else { return }
    validatingTextID = id
    textMessage = nil
    defer { validatingTextID = nil }
    do {
      textMessage = try await service.provider.makeAdapter().validate(service: service)
    } catch {
      textMessage = error.localizedDescription
    }
  }
}

private struct FailureLogView: View {
  @State private var contents = FailureLog.read()
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("错误日志").font(.title2)
      TextEditor(text: .constant(contents)).font(.system(.body, design: .monospaced)).frame(minWidth: 620, minHeight: 360)
      HStack {
        Button("刷新") { contents = FailureLog.read() }
        Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(contents, forType: .string) }
        Spacer()
        Button("关闭") { NSApp.keyWindow?.close() }
      }
    }.padding(20)
  }
}
