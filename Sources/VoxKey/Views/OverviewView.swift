import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct OverviewView: View {
  let voice = Voice.shared
  @State var trusted = AXIsProcessTrusted()
  @State var mic = AVCaptureDevice.authorizationStatus(for: .audio)
  @State var speechStatus = "请在模型服务中配置"
  @State var textStatus = "请在模型服务中配置"
  func refresh() {
    trusted = AXIsProcessTrusted()
    mic = AVCaptureDevice.authorizationStatus(for: .audio)
    if let settings = try? AIServiceStore.load() {
      if let service = settings.activeSpeechService {
        speechStatus =
          service.name + " · "
          + (service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "请配置密钥" : "已配置密钥")
      }
      if let service = settings.activeTextService {
        textStatus =
          service.name + " · "
          + (service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "请配置密钥" : "已配置密钥")
      }
    }
  }
  var body: some View {
    Form {
      Section {
        LabeledContent("语音转写", value: speechStatus)
        LabeledContent("文本处理", value: textStatus)
        LabeledContent("麦克风") {
          if mic == .authorized {
            Text("已允许")
          } else if mic == .notDetermined {
            Button("允许录音") {
              Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                refresh()
              }
            }
          } else {
            Link(
              "打开系统设置",
              destination: URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
              )!)
          }
        }
        LabeledContent("自动输入文字") {
          if trusted {
            Text("已允许")
          } else {
            Link(
              "打开辅助功能设置",
              destination: URL(
                string:
                  "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
          }
        }
      } header: {
        Text("服务与权限")
      } footer: {
        Text("允许辅助功能后，可向支持的输入框写入文字。无法输入时，结果会保留在浮窗中。")
      }
      Section {
        ForEach(VoiceAction.allCases) { action in
          LabeledContent(action.title) {
            Text(HotKeys.shared.keys[action] ?? "未设置快捷键").foregroundStyle(.secondary)
            Button(voice.active == action ? "结束" : "试用") { voice.trigger(action) }
              .disabled(voice.active != nil && (voice.active != action || !voice.recording))
          }
        }
        Button("用内置样音测试听写") { voice.demo() }.disabled(voice.active != nil)
        if !HotKeys.shared.warning.isEmpty { Text(HotKeys.shared.warning).foregroundStyle(.orange) }
      } header: {
        Text("语音操作")
      } footer: {
        Text("样音测试使用当前语音转写和文本处理服务，无需录音。切换到其他应用后，用全局快捷键输入。")
      }
      if !voice.result.isEmpty {
        Section("最近结果") {
          Text(voice.status).foregroundStyle(.secondary)
          Text(voice.result).textSelection(.enabled)
          Button("清除") { voice.cancel() }
        }
      }
    }.formStyle(.grouped).navigationTitle("概览").onAppear { refresh() }
      .onReceive(
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      ) { _ in refresh() }
  }
}

struct DictionaryView: View {
  @State var words = UserDefaults.standard.stringArray(forKey: "words") ?? []
  @State var input = ""
  var term: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
  func add() {
    guard !term.isEmpty, term.count <= 80, !words.contains(term), words.count < 5000 else { return }
    words.insert(term, at: 0)
    input = ""
  }
  var body: some View {
    Form {
      Section {
        HStack {
          TextField("添加人名、产品名或专业术语", text: $input).onSubmit(add)
          Button("添加", action: add).disabled(
            term.isEmpty || words.contains(term) || term.count > 80 || words.count >= 5000)
        }
      } footer: {
        Text("听写时会把这些词作为热词发送给当前语音转写服务。最多 5000 个，每个不超过 80 字。")
      }
      Section("已添加 \(words.count) 个词") {
        ForEach(words, id: \.self) { word in
          LabeledContent(word) { Button("移除") { words.removeAll { $0 == word } } }
        }
      }
    }.formStyle(.grouped).navigationTitle("自定义词典")
      .onChange(of: words) { UserDefaults.standard.set(words, forKey: "words") }
  }
}
