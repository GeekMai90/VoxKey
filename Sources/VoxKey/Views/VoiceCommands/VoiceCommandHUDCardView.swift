import AppKit
import SwiftUI
import VoxKeyKit

/// 语音指令专用悬浮卡片：执行前确认、多候选歧义选择、脚本/快捷指令结果展示。
struct VoiceCommandCardView: View {
  let voice: Voice
  let coordinator: VoiceCommandCoordinator

  var body: some View {
    switch coordinator.hudState {
    case .awaitingConfirmation(let prepared, let remainingSeconds):
      confirmationCard(prepared: prepared, remainingSeconds: remainingSeconds)

    case .awaitingDisambiguation(let transcript, let reason, let candidates):
      disambiguationCard(transcript: transcript, reason: reason, candidates: candidates)

    case .outputCard(let title, let symbol, let outputText, let isWarning):
      outputCard(title: title, symbol: symbol, outputText: outputText, isWarning: isWarning)

    default:
      EmptyView()
    }
  }

  private func confirmationCard(
    prepared: PreparedVoiceCommandAction,
    remainingSeconds: Int
  ) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        ZStack {
          Circle()
            .fill(Color.orange.opacity(0.22))
            .frame(width: 28, height: 28)
          Image(systemName: prepared.commandSymbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.orange)
        }

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(prepared.commandName)
              .font(.system(size: 14, weight: .bold))
              .foregroundStyle(.white)
              .lineLimit(1)

            Text(prepared.matchSource == .local ? "本地匹配" : "AI 匹配")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(prepared.matchSource == .local ? Color.green : Color.cyan)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                (prepared.matchSource == .local ? Color.green : Color.cyan).opacity(0.16),
                in: Capsule()
              )
          }

          Text(prepared.actionType.title)
            .font(.system(size: 11))
            .foregroundStyle(Color.white.opacity(0.56))
        }

        Spacer(minLength: 8)

        Text("\(remainingSeconds)s")
          .font(.system(size: 11, weight: .semibold))
          .monospacedDigit()
          .foregroundStyle(Color.white.opacity(0.56))
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(Color.white.opacity(0.08), in: Capsule())
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .top, spacing: 10) {
          Text("目标")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.5))
            .frame(width: 82, alignment: .leading)
          Text(prepared.targetSummary)
            .font(.system(size: 12.5))
            .foregroundStyle(Color.white.opacity(0.92))
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        ForEach(prepared.previewItems.prefix(4)) { item in
          HStack(alignment: .top, spacing: 10) {
            Text(item.label)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.5))
              .frame(width: 82, alignment: .leading)
              .lineLimit(1)
            Text(item.value)
              .font(.system(size: 12.5))
              .foregroundStyle(Color.white.opacity(0.92))
              .lineLimit(3)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
      .padding(10)
      .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
      )

      HStack(spacing: 8) {
        Button {
          voice.cancel()
        } label: {
          Text("取消 (Esc)")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.85))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)

        Spacer(minLength: 0)

        Button {
          coordinator.confirmPendingExecution()
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "play.fill")
              .font(.system(size: 10, weight: .bold))
            Text("确认执行 (↩)")
              .font(.system(size: 12, weight: .semibold))
          }
          .foregroundStyle(.black)
          .padding(.horizontal, 14)
          .padding(.vertical, 6)
          .background(Color.white, in: Capsule())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(14)
  }

  private func disambiguationCard(
    transcript: String,
    reason: String,
    candidates: [VoiceCommand]
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "questionmark.circle.fill")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(.orange)
        Text("请选择要执行的指令")
          .font(.system(size: 13.5, weight: .bold))
          .foregroundStyle(.white)
        Spacer(minLength: 8)
        Button {
          voice.cancel()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(Color.white.opacity(0.16), in: Circle())
        }
        .buttonStyle(.plain)
      }

      Text(reason)
        .font(.system(size: 12))
        .foregroundStyle(Color.white.opacity(0.68))
        .lineLimit(2)

      VStack(spacing: 6) {
        ForEach(candidates.prefix(4)) { cmd in
          Button {
            coordinator.selectDisambiguationCandidate(cmd)
          } label: {
            HStack(spacing: 10) {
              Image(systemName: cmd.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 24, height: 24)
                .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))

              VStack(alignment: .leading, spacing: 1) {
                Text(cmd.name.isEmpty ? cmd.actionType.title : cmd.name)
                  .font(.system(size: 13, weight: .semibold))
                  .foregroundStyle(.white)
                Text(cmd.actionType.title)
                  .font(.system(size: 11))
                  .foregroundStyle(Color.white.opacity(0.55))
              }
              Spacer(minLength: 0)
              Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.45))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
              Color.white.opacity(0.08),
              in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
          }
          .buttonStyle(.plain)
        }
      }

      HStack(spacing: 8) {
        Button {
          voice.cancel()
        } label: {
          Text("取消 (Esc)")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.75))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)

        Spacer(minLength: 0)

        Button {
          coordinator.fallbackToQuickAskFromDisambiguation()
        } label: {
          Label("转为快速问答", systemImage: "sparkles")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(Color.blue.opacity(0.38), in: Capsule())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(14)
  }

  private func outputCard(
    title: String,
    symbol: String,
    outputText: String,
    isWarning: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        ZStack {
          Circle()
            .fill((isWarning ? Color.orange : Color.green).opacity(0.22))
            .frame(width: 26, height: 26)
          Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(isWarning ? Color.orange : Color.green)
        }

        Text(title)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.white)
          .lineLimit(2)

        Spacer(minLength: 8)

        Button {
          voice.cancel()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(Color.white.opacity(0.16), in: Circle())
        }
        .buttonStyle(.plain)
      }

      ScrollView {
        Text(outputText)
          .font(.system(size: 13))
          .foregroundStyle(Color.white.opacity(0.94))
          .lineSpacing(3.5)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxHeight: 180)
      .fixedSize(horizontal: false, vertical: outputText.count < 180)
      .padding(10)
      .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

      HStack {
        Spacer(minLength: 0)
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(outputText, forType: .string)
          voice.cancel()
        } label: {
          Label("复制结果", systemImage: "doc.on.doc")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.white, in: Capsule())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(14)
  }
}
