import AppKit
import SwiftUI
import VoxKeyKit

/// 语音指令测试面板：严格区分「预览匹配（永不执行动作）」与「真实试运行（二次确认后调用）」。
struct VoiceCommandTestSheet: View {
  let commands: [VoiceCommand]
  let focusCommand: VoiceCommand?
  var initialExample: String? = nil

  @Environment(\.dismiss) private var dismiss
  private let voice = Voice.shared
  @State private var testID = UUID()
  @State private var micError: String?
  private var testing: Bool { voice.commandTestID == testID }

  private func toggleMicrophone() {
    if testing { voice.stop(); return }
    micError = nil
    previewReport = nil
    trialResult = nil
    let started = voice.startCommandTest(id: testID) { text, error in
      micError = error
      if let text {
        sampleText = text
        runPreview(useAI: false)
      }
    }
    if !started { micError = "请先结束当前录音或问答，再进行测试。" }
  }

  @State private var sampleText = ""
  @State private var isPreviewing = false
  @State private var previewReport: VoiceCommandPreviewReport?
  @State private var isTrialRunning = false
  @State private var trialResult: VoiceCommandExecutionResult?
  @State private var showingTrialConfirm = false

  private var titleText: String {
    if let focusCommand {
      let name = focusCommand.name.isEmpty ? focusCommand.actionType.title : focusCommand.name
      return "测试指令 · \(name)"
    }
    return "测试语音指令匹配"
  }

  private func runPreview(useAI: Bool) {
    let input = sampleText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !input.isEmpty, !isPreviewing, !isTrialRunning else { return }
    previewReport = nil
    isPreviewing = true
    trialResult = nil
    Task {
      let report = await VoiceCommandCoordinator.shared.previewMatch(
        transcript: input,
        commands: commands,
        useAI: useAI,
        focusCommand: focusCommand
      )
      if sampleText.trimmingCharacters(in: .whitespacesAndNewlines) == input { previewReport = report }
      isPreviewing = false
    }
  }

  private func runTrial(_ prepared: PreparedVoiceCommandAction) {
    guard !isTrialRunning, !isPreviewing, !testing else { return }
    isTrialRunning = true
    trialResult = nil
    Task {
      let result = await VoiceCommandCoordinator.shared.trialRun(prepared)
      trialResult = result
      isTrialRunning = false
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(titleText)
            .font(.title3.bold())
          Text("「预览匹配」仅检查触发词、AI 意图与最终参数，绝不执行任何动作；确认无误后再点「试运行」。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("关闭") { dismiss() }
          .keyboardShortcut(.cancelAction)
      }

      VStack(alignment: .leading, spacing: 8) {
        Text("模拟说出一句话")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.secondary)

        TextField(
          "例如：谷歌搜索 Mac 笔记软件、把音量调到 30",
          text: Binding(get: { sampleText }, set: {
            sampleText = $0
            previewReport = nil
            trialResult = nil
            micError = nil
          })
        )
        .textFieldStyle(.roundedBorder)
        .disabled(testing || isTrialRunning)
        .onSubmit { runPreview(useAI: false) }

        if let micError { Text(micError).font(.caption).foregroundStyle(.red) }
        if testing {
          Text(voice.liveTranscript.isEmpty ? "请说出要测试的指令，停录后仅预览本地匹配。" : voice.liveTranscript)
            .lineLimit(2).font(.callout).foregroundStyle(.secondary)
        } else {
          Text("麦克风测试使用当前语音识别服务，可能产生转写费用。")
            .font(.caption).foregroundStyle(.secondary)
        }

        HStack(spacing: 8) {
          Button(action: toggleMicrophone) {
            Label(testing ? (voice.recording ? "停止并预览" : "处理中…") : "麦克风测试",
              systemImage: testing ? "stop.fill" : "mic")
          }
          .disabled(isPreviewing || isTrialRunning || (testing && !voice.recording))
          Button {
            runPreview(useAI: false)
          } label: {
            Label("本地匹配测试", systemImage: "bolt.horizontal")
          }
          .buttonStyle(.borderedProminent)
          .disabled(testing || isTrialRunning || isPreviewing || sampleText.trimmingCharacters(in: .whitespaces).isEmpty)

          Button {
            runPreview(useAI: true)
          } label: {
            Label("AI 智能匹配测试", systemImage: "sparkles")
          }
          .buttonStyle(.bordered)
          .disabled(testing || isTrialRunning || isPreviewing || sampleText.trimmingCharacters(in: .whitespaces).isEmpty)

          if isPreviewing {
            ProgressView().controlSize(.small)
          }

          Spacer(minLength: 0)
        }
      }

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if let previewReport {
            previewResultCard(previewReport)
          } else {
            Text("输入一句测试语句后，点击「本地匹配测试」或「AI 智能匹配测试」查看命中依据与最终参数。")
              .font(.callout)
              .foregroundStyle(.secondary)
              .padding(.vertical, 20)
          }

          if let trialResult {
            trialResultCard(trialResult)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(minHeight: 240, maxHeight: 360)
    }
    .padding(20)
    .frame(width: 560)
    .onDisappear {
      if testing { voice.cancel() }
    }
    .onAppear {
      if let focus = focusCommand, let firstTrigger = focus.cleanedTriggers.first {
        sampleText = initialExample.flatMap { $0.hasPrefix(firstTrigger) ? $0 : nil }
          ?? (focus.matchMode == .prefix ? "\(firstTrigger)，测试内容" : firstTrigger)
      }
    }
  }

  @ViewBuilder
  private func previewResultCard(_ report: VoiceCommandPreviewReport) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(trialResult == nil && !isTrialRunning ? "预览匹配结果（未执行任何动作）" : "匹配结果")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text(report.usedAI ? "含 AI 模型" : "纯本地规则")
          .font(.caption)
          .foregroundStyle(report.usedAI ? .purple : .green)
      }

      switch report.kind {
      case .matched(let prepared):
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 8) {
            Image(systemName: prepared.commandSymbol)
              .foregroundStyle(.orange)
            Text(prepared.commandName)
              .font(.headline)
            Text(prepared.matchSource.title)
              .font(.caption)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.accentColor.opacity(0.12), in: Capsule())
            Spacer()
            Text(prepared.requiresConfirmation ? "执行前会请求确认" : "将直接执行")
              .font(.caption)
              .foregroundStyle(prepared.requiresConfirmation ? .orange : .secondary)
          }

          if !report.explanation.isEmpty { detailRow("匹配依据", report.explanation) }
          detailRow("动作类型", prepared.actionType.title)
          if !prepared.triggerWord.isEmpty {
            detailRow("命中触发词", prepared.triggerWord)
          }
          detailRow("执行目标", prepared.targetSummary)

          ForEach(prepared.previewItems) { item in
            detailRow(item.label, item.value)
          }

          Divider()

          HStack {
            if isTrialRunning {
              ProgressView().controlSize(.small)
              Text("正在真实试运行…")
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
              Button {
                showingTrialConfirm = true
              } label: {
                Label("真实试运行此动作", systemImage: "play.fill")
              }
              .buttonStyle(.borderedProminent)
              .tint(.orange)
            }
            Spacer()
          }
          .alert("确认真实试运行？", isPresented: $showingTrialConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认试运行") { runTrial(prepared) }
          } message: {
            Text("将真实执行「\(prepared.commandName)」（\(prepared.actionType.title)）\n目标：\(prepared.targetSummary)")
          }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )

      case .ambiguous(let reason, let candidates):
        VStack(alignment: .leading, spacing: 6) {
          Label("存在多条候选指令歧义", systemImage: "questionmark.circle.fill")
            .foregroundStyle(.orange)
            .font(.subheadline.bold())
          Text(reason).font(.caption).foregroundStyle(.secondary)
          ForEach(candidates) { cmd in
            Text("• \(cmd.name)（\(cmd.actionType.title)）")
              .font(.callout)
          }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

      case .missingParameter(let commandName, let message):
        VStack(alignment: .leading, spacing: 4) {
          Label("已命中「\(commandName)」，但缺少必要参数", systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .font(.subheadline.bold())
          if !report.explanation.isEmpty { Text(report.explanation).font(.callout) }
          Text(message).font(.callout)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

      case .fallbackToQuickAsk(let reason):
        VStack(alignment: .leading, spacing: 4) {
          Label("未匹配到指令", systemImage: "sparkles")
            .foregroundStyle(.blue)
            .font(.subheadline.bold())
          Text(reason).font(.callout).foregroundStyle(.secondary)
          if let focusCommand {
            Text(focusCommand.enabled ? "可尝试说「" + focusCommand.cleanedTriggers.prefix(3).joined(separator: "」或「") + "」" : "这条指令已停用，请先启用。")
              .font(.callout)
          }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

      case .blocked(let reason):
        Label(reason, systemImage: "shield.checkered")
          .font(.callout.weight(.medium))
          .foregroundStyle(.orange)

      case .modelError(let msg):
        VStack(alignment: .leading, spacing: 4) {
          Label("匹配检查未完成", systemImage: "xmark.octagon.fill")
            .foregroundStyle(.red)
            .font(.subheadline.bold())
          Text(msg).font(.callout)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
      }
    }
  }

  private func trialResultCard(_ result: VoiceCommandExecutionResult) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("试运行结果")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text(String(format: "耗时 %.2f 秒", result.duration))
          .font(.caption)
          .foregroundStyle(.tertiary)
          .monospacedDigit()
      }

      switch result.status {
      case .launched(let msg):
        Label(msg, systemImage: "checkmark.circle.fill")
          .foregroundStyle(.green)
          .font(.callout.weight(.semibold))

      case .completed(let msg, let output):
        Label(msg, systemImage: "checkmark.circle.fill")
          .foregroundStyle(.green)
          .font(.callout.weight(.semibold))
        if let output, !output.isEmpty {
          Text(output)
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        }

      case .failed(let msg):
        Label(msg, systemImage: "xmark.circle.fill")
          .foregroundStyle(.red)
          .font(.callout)

      case .unknown(let msg):
        Label(msg, systemImage: "questionmark.circle.fill")
          .foregroundStyle(.orange)
          .font(.callout)
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
  }

  private func detailRow(_ label: String, _ value: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text(label)
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(width: 82, alignment: .leading)
      Text(value)
        .font(.callout)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}
