import AVFoundation
import AppKit
import SwiftUI

struct SpeechSettingsView: View {
  @AppStorage("mic") private var selectedMicrophone = ""
  @AppStorage("indicator") private var showRecordingIndicator = true

  var body: some View {
    Form {
      Section {
        LabeledContent("语音识别") {
          Text("豆包 · 火山引擎").foregroundStyle(.secondary)
        }
        LabeledContent("识别模式") {
          Text("准确率优先").foregroundStyle(.secondary)
        }
        Picker("麦克风", selection: $selectedMicrophone) {
          Text("系统默认").tag("")
          ForEach(Capture.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
        }
        Toggle("显示录音状态提示", isOn: $showRecordingIndicator)
      } header: {
        Text("语音输入")
      } footer: {
        Text("录音将发送至火山引擎进行识别。单次最长 3 分钟。")
      }
    }
    .formStyle(.grouped)
    .padding(.horizontal, 24)
    .padding(.top, 12)
    .navigationTitle("语音输入")
  }
}

struct AISettingsView: View {
  @AppStorage("volcengine.asrResourceID") private var asrResourceID = "volc.seedasr.sauc.duration"
  @State private var apiKey = SecretStore.read("volcengine.apiKey") ?? ""
  @State private var saveMessage: String?
  @State private var saveSucceeded = false
  @State private var isValidating = false
  @ObservedObject private var codexAuth = Voice.shared.auth

  var body: some View {
    Form {
      Section {
        LabeledContent("ChatGPT 账号") {
          Button(
            codexAuth.isBusy ? "正在登录…" : (codexAuth.isSignedIn ? "重新登录 ChatGPT" : "使用 ChatGPT 账号登录")
          ) {
            codexAuth.signIn()
          }
          .buttonStyle(.borderedProminent)
          .disabled(codexAuth.isBusy)
        }
        LabeledContent("状态") {
          Text(codexAuth.status)
            .foregroundStyle(codexAuth.isSignedIn ? .green : .secondary)
        }
      } header: {
        Text("账号")
      } footer: {
        Text("使用本机 Codex 的 ChatGPT 订阅。听写时自动应用技能，问答与翻译单独处理。")
      }

      Section {
        SecureField("火山引擎 API Key", text: $apiKey)
          .disabled(isValidating)
          .textContentType(.password)
          .textFieldStyle(.roundedBorder)

        TextField("模型资源 ID", text: $asrResourceID)
          .textFieldStyle(.roundedBorder)
          .autocorrectionDisabled()
          .disabled(isValidating)

        HStack {
          Button("保存豆包设置", action: saveDoubaoSettings)
            .buttonStyle(.borderedProminent)
            .disabled(
              apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || asrResourceID.isEmpty)

          Button {
            Task { await validateDoubaoConnection() }
          } label: {
            if isValidating {
              ProgressView()
                .controlSize(.small)
                .padding(.horizontal, 5)
            } else {
              Text("验证连接")
            }
          }
          .disabled(
            isValidating || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              || asrResourceID.isEmpty)

          if !apiKey.isEmpty && !isValidating {
            Button("移除密钥", role: .destructive, action: removeDoubaoKey)
          }
        }
        if let saveMessage {
          Label(
            saveMessage,
            systemImage: saveSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(saveSucceeded ? .green : .orange)
          .font(.callout)
        }
      } header: {
        Text("火山引擎 · 豆包语音识别")
      } footer: {
        Text(
          "API Key 使用火山引擎账号凭证，在火山引擎控制台创建。密钥保存在此 Mac 的钥匙串中。验证会发送约 2 秒的内置中文样音，消耗少量识别额度。常用资源 ID：volc.seedasr.sauc.duration（按时长计费）或 volc.seedasr.sauc.concurrent（并发版）。"
        )
      }

    }
    .formStyle(.grouped)
    .padding(.horizontal, 24)
    .padding(.top, 12)
    .navigationTitle("AI 服务")
    .onChange(of: apiKey) { saveMessage = nil }
    .onChange(of: asrResourceID) { saveMessage = nil }
    .task { codexAuth.refresh() }
  }

  private func saveDoubaoSettings() {
    do {
      try SecretStore.save(
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "volcengine.apiKey")
      asrResourceID = asrResourceID.trimmingCharacters(in: .whitespacesAndNewlines)
      saveSucceeded = true
      saveMessage = "已保存到钥匙串"
    } catch {
      saveSucceeded = false
      saveMessage = error.localizedDescription
    }
  }

  private func removeDoubaoKey() {
    do {
      try SecretStore.delete("volcengine.apiKey")
      apiKey = ""
      saveSucceeded = true
      saveMessage = "已移除密钥"
    } catch {
      saveSucceeded = false
      saveMessage = error.localizedDescription
    }
  }

  @MainActor
  private func validateDoubaoConnection() async {
    isValidating = true
    saveMessage = nil
    defer { isValidating = false }

    do {
      let transcript = try await SpeechConnectionValidator.validate(
        apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
        resourceID: asrResourceID.trimmingCharacters(in: .whitespacesAndNewlines)
      )
      saveSucceeded = true
      saveMessage = "识别成功 · " + transcript
    } catch {
      saveSucceeded = false
      saveMessage = error.localizedDescription
    }
  }
}
