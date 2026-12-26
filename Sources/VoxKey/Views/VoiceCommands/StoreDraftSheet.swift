import SwiftUI
import VoxKeyKit

struct StoreDraftSheet: View {
  let apps: [VoiceCommandPreset]
  let onEdit: (VoiceCommand, String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var request = ""
  @State private var generated: VoiceCommandDraftBuilder?
  @State private var failure: String?
  @State private var job: Task<Void, Never>?
  @State private var session = UUID()
  private let voice = Voice.shared
  private var recording: Bool { voice.commandTestID == session }

  private func microphone() {
    if recording { voice.stop(); return }
    failure = nil
    generated = nil
    if !voice.startCommandTest(id: session, completion: { text, error in
      failure = error
      if let text { request = text }
    }) { failure = "请先结束当前录音或问答。" }
  }

  private func generate() {
    let input = request.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !input.isEmpty, job == nil, !recording else { return }
    failure = nil
    generated = nil
    job = Task {
      defer { job = nil }
      do {
        let model = try AIServiceStore.load().resolvedVoiceCommandModel()
        let json = try await LiveVoiceCommandAIRouter().completeJSON(
          systemPrompt: VoiceCommandDraftBuilder.prompt, userText: input, model: model)
        try Task.checkCancellation()
        generated = try VoiceCommandDraftBuilder(json: json, request: input, apps: apps)
      } catch {
        if !Task.isCancelled { failure = error.localizedDescription }
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label("用 AI 创建指令", systemImage: "sparkles").font(.title2.bold())
      Text("描述触发词、要执行的动作和目标。支持搜索、笔记、日程、打开应用、固定文字和快捷指令等。")
        .foregroundStyle(.secondary)
      TextField("例如：我说查企业，后面跟公司名，就用天眼查搜索。", text: $request, axis: .vertical)
        .lineLimit(3...5).textFieldStyle(.roundedBorder)
        .disabled(job != nil || recording)
        .onChange(of: request) { generated = nil; failure = nil }
      HStack {
        Button(recording ? "结束录音" : "语音描述", systemImage: recording ? "stop.fill" : "mic", action: microphone)
          .disabled(job != nil || (recording && !voice.recording))
        if recording { Text(voice.liveTranscript).lineLimit(1).foregroundStyle(.secondary) }
        Spacer()
        if job != nil {
          ProgressView().controlSize(.small)
          Button("停止生成") { job?.cancel() }
        } else {
          Button("生成草稿", action: generate).buttonStyle(.borderedProminent)
            .disabled(recording || request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || request.count > 2000)
        }
      }
      Text("录音使用当前转写服务。点击生成后，描述会发送给语音指令模型，可能产生费用。请勿填写密钥。")
        .font(.caption).foregroundStyle(.secondary)
      if request.count > 2000 { Text("描述最多 2000 字。").foregroundStyle(.orange) }
      if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
      Divider()
      ScrollView {
        if let draft = generated {
          let cmd = draft.command
          VStack(alignment: .leading, spacing: 10) {
            Text(cmd.name).font(.headline)
            Text(cmd.actionType.title + " · " + cmd.matchMode.shortTitle + " · 每次确认")
            Text("触发词　" + cmd.triggers.joined(separator: "、"))
            Text("目标　" + draft.target)
            Text("示例　" + draft.example)
            ForEach(Array(VoiceCommandConfigValidator.validate(cmd, against: VoiceCommandStore.shared.commands).enumerated()), id: \.offset) { _, issue in
              Text(issue.message).foregroundStyle(.orange)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        } else {
          Text("生成后可核对目标、修改触发词并测试。只有在编辑器中点击保存才会添加指令。")
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      HStack {
        Button("返回商店") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if let generated {
          Button("检查并编辑") { onEdit(generated.command, generated.example) }.buttonStyle(.borderedProminent)
        }
      }
    }
    .frame(width: 530, height: 450).padding(22)
    .onDisappear { job?.cancel(); if recording { voice.cancel() } }
  }
}
