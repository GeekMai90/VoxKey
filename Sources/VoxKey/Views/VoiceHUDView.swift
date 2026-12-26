import AppKit
import SwiftUI

@MainActor
private final class ModeMenuHandler: NSObject {
  static let shared = ModeMenuHandler()

  @objc func selectItem(_ sender: NSMenuItem) {
    guard let mode = sender.representedObject as? DictationMode else { return }
    Voice.shared.selectMode(mode)
  }
}

struct VoiceHUD: View {
  let voice: Voice
  let feedback: VoicePanelFeedback
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var noticeHovered = false
  private let capsuleWidth: CGFloat = 144
  private let capsuleHeight: CGFloat = 36
  private let previewWidth: CGFloat = 380

  private var commandCoordinator: VoiceCommandCoordinator { VoiceCommandCoordinator.shared }

  private var isShowingCommandCard: Bool {
    commandCoordinator.isShowingInteractiveCard && !voice.isAskResult && voice.notice == nil
  }

  private var expandedWidth: CGFloat {
    if isShowingCommandCard { return 416 }
    return voice.isAskResult ? 580 : 388
  }

  private var isExpanded: Bool {
    (voice.active == nil || voice.isAskStreaming || isShowingCommandCard) && voice.hudExpanded
  }

  private var isLivePreviewExpanded: Bool {
    !isExpanded && voice.active != nil && voice.phase == .recording
      && !voice.liveTranscript.isEmpty
  }

  private var compactWidth: CGFloat {
    isLivePreviewExpanded ? previewWidth : capsuleWidth
  }

  private var currentWidth: CGFloat? {
    if voice.notice != nil { return nil }
    if isExpanded { return expandedWidth }
    return compactWidth
  }

  private var cornerRadius: CGFloat {
    if isExpanded { return voice.isAskResult ? 22 : 20 }
    if isLivePreviewExpanded { return 18 }
    return capsuleHeight / 2
  }

  private var usesRainbowRim: Bool {
    voice.notice == nil && (!isExpanded || voice.isAskResult)
  }

  private var liveTranscriptAttributed: AttributedString {
    var result = AttributedString()
    if !voice.liveConfirmedTranscript.isEmpty {
      var confirmed = AttributedString(voice.liveConfirmedTranscript)
      confirmed.foregroundColor = Color.white.opacity(0.96)
      result.append(confirmed)
    }
    if !voice.liveInterimTranscript.isEmpty {
      var interim = AttributedString(voice.liveInterimTranscript)
      interim.foregroundColor = Color.white.opacity(0.50)
      result.append(interim)
    }
    return result
  }

  private var rimAccentColor: Color {
    voice.isError ? Color.orange.opacity(0.65) : Color.white.opacity(0.18)
  }

  var body: some View {
    // orderOut 后 HostingView 仍会驱动 TimelineView，隐藏时移除动画内容，保留面板复用。
    if voice.hudPresented {
      panelContent
    }
  }

  private var panelContent: some View {
    VStack(spacing: 8) {
      if (voice.active != nil || (isExpanded && voice.isAskResult)), voice.escapeConfirmToast {
        HStack(spacing: 5) {
          Image(systemName: "escape")
            .font(.system(size: 10, weight: .semibold))
          Text(
            voice.isAskFollowUpRecording || voice.isAskFollowUpTranscribing
              ? "再按一次 Esc 取消追问"
              : (voice.active != nil ? "再按一次 Esc 取消" : "再按一次 Esc 关闭")
          )
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.95))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.88), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
      } else if !isExpanded, voice.active != nil, voice.canUseOriginalDuringPolish {
        Button {
          voice.useOriginalNow()
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "doc.text")
              .font(.system(size: 10, weight: .semibold))
            Text("立即使用原文")
              .font(.system(size: 11, weight: .semibold))
              .lineLimit(1)
          }
          .foregroundStyle(.white.opacity(0.95))
          .padding(.horizontal, 11)
          .padding(.vertical, 5)
          .background(Color.black.opacity(0.88), in: Capsule())
          .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75))
          .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .help("取消当前 AI 润色，直接上屏转写原文")
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
      } else if !isExpanded, voice.active == .voiceCommand,
        let candidate = commandCoordinator.liveCandidateName, !candidate.isEmpty
      {
        HStack(spacing: 5) {
          Image(systemName: "bolt.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.orange)
          Text(candidate)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.95))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.88), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.38), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
      } else if !isExpanded, voice.active != nil, !voice.modeSwitchToast.isEmpty {
        HStack(spacing: 5) {
          Image(
            systemName: voice.active == .voiceCommand
              ? "command"
              : (voice.active == .editSelection
                ? "wand.and.stars"
                : (voice.active == .ask
                  ? "doc.text.magnifyingglass" : (voice.activeMode?.symbol ?? "sparkles")))
          )
            .font(.system(size: 10, weight: .semibold))
          Text(voice.modeSwitchToast)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.86), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
      }

      ZStack {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(isExpanded && !voice.isAskResult ? Color(white: 0.08) : Color.black)
        .shadow(
          color: .black.opacity(isExpanded ? 0.28 : 0.18),
          radius: isExpanded ? 14 : (isLivePreviewExpanded ? 12 : 6),
          y: isExpanded ? 6 : (isLivePreviewExpanded ? 5 : 2)
        )

      if let notice = voice.notice {
        noticeContent(notice)
      } else if isExpanded {
        Group {
          if voice.isAskResult {
            AskExpandedCardView(voice: voice)
          } else if isShowingCommandCard {
            VoiceCommandCardView(voice: voice, coordinator: commandCoordinator)
          } else {
            expandedContent
          }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
      } else if voice.active != nil {
        VStack(spacing: 0) {
          if isLivePreviewExpanded {
            VStack(alignment: .leading, spacing: 0) {
              ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                  Text(liveTranscriptAttributed)
                    .font(.system(size: 14, weight: .regular))
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 66, alignment: .topLeading)
                    .id("live-transcript-bottom")
                }
                .defaultScrollAnchor(.bottom)
                .scrollDisabled(true)
                .frame(height: 66)
                .onChange(of: voice.liveTranscript) {
                  proxy.scrollTo("live-transcript-bottom", anchor: .bottom)
                }
                .onAppear {
                  proxy.scrollTo("live-transcript-bottom", anchor: .bottom)
                }
              }
              .padding(.horizontal, 16)
              .padding(.top, 14)
              .padding(.bottom, 10)

              Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 0.75)
            }
            .transition(.opacity)
          }

          compactContent
            .frame(
              width: compactWidth,
              height: isLivePreviewExpanded ? 46 : capsuleHeight
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
      } else {
        // 展开前首帧保持「正在处理」胶囊态，实现无缝灵动岛原地撑开
        processingTitle(elapsed: 0, animated: false)
          .frame(width: capsuleWidth, height: capsuleHeight)
      }

      if usesRainbowRim {
        RainbowRim(
          started: voice.rimStarted, cornerRadius: cornerRadius, isExpanded: isExpanded,
          isLivePreviewExpanded: isLivePreviewExpanded,
          paused: isExpanded && !voice.isAskStreaming && !voice.isCapturingOrProcessing,
          reduceMotion: reduceMotion
        )
        .id(voice.rimStarted)
        .allowsHitTesting(false)
      } else if voice.notice != nil {
        Capsule(style: .circular)
          .strokeBorder(rimAccentColor, lineWidth: 1)
          .allowsHitTesting(false)
      } else {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
          .strokeBorder(rimAccentColor, lineWidth: 1)
          .allowsHitTesting(false)
      }
    }
    .foregroundStyle(.white)
    .frame(width: currentWidth)
    .frame(minHeight: capsuleHeight)
    .fixedSize(horizontal: true, vertical: true)
    .overlay(alignment: .top) { centerGuide.offset(y: -23) }
    .overlay(alignment: .bottom) { centerGuide.scaleEffect(y: -1).offset(y: 23) }
    }
    .padding(.bottom, voice.panelPlacement.bottomInset)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .animation(
      reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.36, dampingFraction: 0.82),
      value: isExpanded
    )
    .animation(
      reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.84),
      value: isLivePreviewExpanded
    )
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: voice.notice)
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: voice.processingLabel)
    .animation(.easeOut(duration: 0.18), value: voice.modeSwitchToast)
    .animation(.easeOut(duration: 0.16), value: voice.escapeConfirmToast)
    .onExitCommand {
      if voice.active != nil || voice.isAskResult {
        voice.handleEscapePress()
      } else {
        voice.cancel()
      }
    }
  }

  private var centerGuide: some View {
    let blue = Color(red: 0.34, green: 0.53, blue: 1)
    let ice = Color(red: 0.42, green: 0.88, blue: 1)
    return VStack(spacing: 2) {
      Capsule()
        .fill(LinearGradient(colors: [blue.opacity(0), blue.opacity(0.55), ice],
                             startPoint: .top, endPoint: .bottom))
        .frame(width: 1, height: 13)
      Circle()
        .fill(ice)
        .frame(width: 3, height: 3)
        .shadow(color: blue.opacity(0.85), radius: 1.5)
    }
    .shadow(color: .black.opacity(0.32), radius: 1)
    .opacity(feedback.centered ? 1 : 0)
    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: feedback.centered)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  @ViewBuilder
  private var compactContent: some View {
    if voice.phase == .recording {
      HStack(spacing: 0) {
        stopCancelButton
        Spacer(minLength: 0)
        HStack(spacing: isLivePreviewExpanded ? 2.5 : 2) {
          ForEach(voice.levels.indices, id: \.self) { i in
            let level = voice.levels[i]
            Capsule().fill(.white).frame(
              width: isLivePreviewExpanded ? 2.5 : 2,
              height: 3 + (isLivePreviewExpanded ? 24 : 23) * level
            )
          }
        }.frame(height: 28)
          .animation(
            reduceMotion ? nil : .spring(response: 0.105, dampingFraction: 0.84),
            value: voice.levels
          )
          .accessibilityLabel("正在录音")
        Spacer(minLength: 0)
        modeIndicatorButton
      }.padding(.horizontal, isLivePreviewExpanded ? 14 : 8)
    } else {
      TimelineView(
        .animation(minimumInterval: 1.0 / 60, paused: reduceMotion || voice.processingFinished)
      ) { context in
        let elapsed = max(0, context.date.timeIntervalSince(voice.processingStarted))
        processingTitle(
          elapsed: elapsed, animated: !reduceMotion && !voice.processingFinished)
      }
    }
  }

  private func noticeContent(_ notice: HUDNotice) -> some View {
    HStack(spacing: 8) {
      Button {
        voice.showNoticeDetails()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: voice.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
            .foregroundStyle(voice.isError ? .orange : .green)
          Text(notice.title)
            .font(.system(size: 13, weight: .medium))
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("查看详情")
      .accessibilityHint("查看详情")
      if notice.modelSettings {
        noticeButton("前往设置") { voice.modelSettingsRequest = UUID() }
      } else if notice.microphoneSettings {
        noticeButton("前往设置") {
          if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
          }
        }
      }
      if notice.useOriginal {
        noticeButton("使用原文") {
          voice.start(.dictation, replay: true, useOriginal: true)
        }
      }
      if let action = voice.retry {
        noticeButton("重试", icon: "arrow.clockwise") { voice.start(action, replay: true) }
      }
      if notice.copyResult {
        noticeButton("复制") { copyResult() }
      }
      control("xmark", label: "关闭", prominent: false) { voice.cancel() }
    }
    .lineLimit(1)
    .padding(.leading, 12)
    .padding(.trailing, 6)
    .frame(height: capsuleHeight)
    .contentShape(Capsule())
    .onHover { noticeHovered = $0 }
    .onDisappear { noticeHovered = false }
    .task(id: noticeHovered) {
      guard !noticeHovered, let seconds = notice.seconds else { return }
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled else { return }
      voice.dismissNoticeIfSafe(notice)
    }
    .id(notice.title)
  }

  private func noticeButton(_ title: String, icon: String? = nil, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 4) {
        if let icon { Image(systemName: icon) }
        Text(title)
      }
      .font(.system(size: 12, weight: .semibold))
      .padding(.horizontal, 10)
      .frame(height: 24)
      .background(.white.opacity(0.16), in: Capsule())
    }
    .buttonStyle(.plain)
  }

  private func copyResult() {
    NSPasteboard.general.clearContents()
    if NSPasteboard.general.setString(voice.result, forType: .string) { voice.cancel() }
  }

  private var expandedContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .center, spacing: 10) {
        ZStack {
          Circle()
            .fill(
              voice.isError
                ? Color.orange.opacity(0.22)
                : Color(red: 0.42, green: 0.72, blue: 1).opacity(0.22)
            )
            .frame(width: 26, height: 26)
          Image(systemName: voice.isError ? "exclamationmark.triangle.fill" : "sparkles")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(
              voice.isError ? Color.orange : Color(red: 0.56, green: 0.84, blue: 1)
            )
        }

        Text(voice.status.isEmpty ? (voice.isError ? "处理失败" : "处理结果") : voice.status)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.white)
          .lineLimit(5)
          .fixedSize(horizontal: false, vertical: true)

        Spacer(minLength: 8)

        control("xmark", label: "关闭", prominent: false) { voice.cancel() }
      }

      if voice.isAskResult && !voice.original.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          Text("问题")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.48))

          ScrollView {
            Text(voice.original)
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.88))
              .lineSpacing(3)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 62)
          .fixedSize(horizontal: false, vertical: voice.original.count < 70)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
          Color.white.opacity(0.045),
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.75)
        )
      }

      if !voice.result.isEmpty {
        VStack(alignment: .leading, spacing: voice.isAskResult ? 5 : 0) {
          if voice.isAskResult {
            Text("回答")
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.48))
          }

          ScrollView {
            if voice.isAskResult {
              MarkdownContentView(
                markdown: voice.result,
                fontSize: 13.5,
                lineSpacing: 4.5,
                isDarkHUD: true
              )
            } else {
              Text(voice.result)
                .font(.system(size: 13))
                .foregroundStyle(Color.white.opacity(0.94))
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .frame(maxHeight: voice.isAskResult ? 280 : 136)
          .fixedSize(
            horizontal: false,
            vertical: voice.isAskResult ? voice.result.count < 260 : voice.result.count < 140
          )
        }
        .padding(.horizontal, voice.isAskResult ? 14 : 12)
        .padding(.vertical, voice.isAskResult ? 12 : 10)
        .background(
          Color.white.opacity(0.07),
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
      }

      if !voice.result.isEmpty || voice.retry != nil {
        HStack(spacing: 8) {
          if let action = voice.retry {
            Button {
              voice.start(action, replay: true)
            } label: {
              Label("重试", systemImage: "arrow.clockwise")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
          }

          Spacer(minLength: 0)

          if !voice.result.isEmpty {
            Button {
              copyResult()
            } label: {
              Label("复制", systemImage: "doc.on.doc")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
    .padding(14)
  }

  private func processingTitle(elapsed: Double, animated: Bool) -> some View {
    let title = Text(voice.processingLabel)
      .font(.system(size: 12.5, weight: .medium))
      .tracking(0.8)
    // 采用缓入缓出扫光曲线与柔和五段高光，模拟 Apple 风格细腻金属扫光，避免生硬色块与模糊外发光。
    let cycle = 1.45
    let phase = elapsed.truncatingRemainder(dividingBy: cycle) / cycle
    let eased = 0.5 - 0.5 * cos(phase * .pi)
    let center = -0.35 + eased * 1.70
    let beamHalfWidth = 0.42
    return title
      .foregroundStyle(Color.white.opacity(animated ? 0.42 : 0.92))
      .overlay {
        if animated {
          title
            .foregroundStyle(
              LinearGradient(
                stops: [
                  .init(color: .clear, location: 0.0),
                  .init(color: .white.opacity(0.28), location: 0.25),
                  .init(color: .white, location: 0.5),
                  .init(color: .white.opacity(0.28), location: 0.75),
                  .init(color: .clear, location: 1.0),
                ],
                startPoint: UnitPoint(x: center - beamHalfWidth, y: 0.2),
                endPoint: UnitPoint(x: center + beamHalfWidth, y: 0.8)
              )
            )
            .blendMode(.plusLighter)
            .accessibilityHidden(true)
        }
      }
  }

  private var stopCancelButton: some View {
    Button {
      voice.cancel()
    } label: {
      ZStack {
        Circle()
          .fill(Color(red: 0.92, green: 0.24, blue: 0.22))
          .frame(width: 22, height: 22)
        RoundedRectangle(cornerRadius: 2, style: .continuous)
          .fill(.white)
          .frame(width: 7.5, height: 7.5)
      }
      .frame(width: 26, height: 26)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .help("取消录音 (Esc)")
    .accessibilityLabel("取消录音")
  }

  @ViewBuilder
  private var modeIndicatorButton: some View {
    switch voice.active {
    case .dictation:
      let current = voice.activeMode
      let symbol = current?.symbol ?? "waveform"
      let modeName = (current?.name.isEmpty == false ? current?.name : nil) ?? "默认模式"

      Button {
        let modes = ModeStoreModel.load().modes
        let activeID = current?.id ?? modes.first?.id
        presentModeMenu(modes: modes, currentID: activeID)
      } label: {
        modeBadge(symbol: symbol)
      }
      .buttonStyle(.plain)
      .help("\(modeName)（点击切换模式，或按 Option + 1–9）")
      .accessibilityLabel("当前模式：\(modeName)")

    case .voiceCommand:
      modeBadge(symbol: "command", tint: Color(red: 0.96, green: 0.56, blue: 0.16))
        .help("语音指令")
        .accessibilityLabel("语音指令")

    case .ask:
      modeBadge(symbol: "questionmark.bubble")
        .help("快速问答")
        .accessibilityLabel("快速问答")

    case .editSelection:
      modeBadge(symbol: "wand.and.stars", tint: Color(red: 0.52, green: 0.44, blue: 0.96))
        .help("选区语音编辑")
        .accessibilityLabel("选区语音编辑")

    case .translate:
      modeBadge(symbol: "translate")
        .help("翻译为英文")
        .accessibilityLabel("翻译为英文")

    case nil:
      Color.clear.frame(width: 26, height: 26)
    }
  }

  private func modeBadge(
    symbol: String,
    tint: Color = Color(red: 0.18, green: 0.78, blue: 0.44)
  ) -> some View {
    ZStack {
      Circle()
        .fill(tint)
        .frame(width: 22, height: 22)
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.white)
    }
    .frame(width: 26, height: 26)
    .contentShape(Circle())
  }

  private func presentModeMenu(modes: [DictationMode], currentID: UUID?) {
    let menu = NSMenu()
    for (index, item) in modes.enumerated() {
      let name = item.name.isEmpty ? "未命名模式" : item.name
      let suffix = index < 9 ? "  ⌥\(index + 1)" : ""
      let menuItem = NSMenuItem(
        title: name + suffix,
        action: #selector(ModeMenuHandler.selectItem(_:)),
        keyEquivalent: ""
      )
      menuItem.target = ModeMenuHandler.shared
      menuItem.representedObject = item
      menuItem.state = item.id == currentID ? .on : .off
      if let img = NSImage(systemSymbolName: item.symbol, accessibilityDescription: name) {
        img.isTemplate = true
        menuItem.image = img
      }
      menu.addItem(menuItem)
    }
    menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
  }

  private func control(
    _ symbol: String, label: String, prominent: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
        .foregroundStyle(prominent ? .black : .white)
        .frame(width: 23, height: 23)
        .background(prominent ? Color.white : Color(white: 0.22), in: Circle())
        .frame(width: 25, height: 27)
        .contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(label).help(label)
  }
}

private struct RainbowRim: View {
  let started: Date
  let cornerRadius: CGFloat
  let isExpanded: Bool
  let isLivePreviewExpanded: Bool
  let paused: Bool
  let reduceMotion: Bool

  @State private var pausedAt: Date?
  @State private var pausedDuration: TimeInterval = 0

  var body: some View {
    let interval = isExpanded ? (1.0 / 24) : (1.0 / 60)
    TimelineView(.animation(minimumInterval: interval, paused: paused || reduceMotion)) { context in
      let elapsed = max(0, (pausedAt ?? context.date).timeIntervalSince(started) - pausedDuration)
      let speed = isExpanded ? 8.0 : 30.0
      rim(angle: .degrees(reduceMotion ? 0 : elapsed * speed))
        // 只合成边框，为外发光预留空间，避免裁切或改变胶囊尺寸。
        .padding(8)
        .drawingGroup()
        .padding(-8)
    }
    .onChange(of: paused, initial: true) {
      // 阅读期间固定角度，追问时从停下的位置继续，避免按墙钟时间跳色。
      if paused {
        pausedAt = .now
      } else if let pausedAt {
        pausedDuration += Date.now.timeIntervalSince(pausedAt)
        self.pausedAt = nil
      }
    }
  }

  private func rim(angle: Angle) -> some View {
    let ice = Color(red: 0.42, green: 0.88, blue: 1)
    let gradient = AngularGradient(
      stops: [
        .init(color: ice, location: 0),
        .init(color: Color(red: 0.42, green: 0.56, blue: 1), location: 0.10),
        .init(color: Color(red: 0.69, green: 0.52, blue: 1), location: 0.34),
        .init(color: Color(red: 1, green: 0.56, blue: 0.74), location: 0.46),
        .init(color: Color(red: 1, green: 0.77, blue: 0.60), location: 0.54),
        .init(color: Color(red: 0.88, green: 0.67, blue: 1), location: 0.67),
        .init(color: Color(red: 0.57, green: 0.72, blue: 1), location: 0.88),
        .init(color: ice, location: 1),
      ], center: .center, angle: angle)
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let strokeWidth: CGFloat = isExpanded ? 1.25 : (isLivePreviewExpanded ? 1.0 : 1.5)
    let glowWidth: CGFloat = isExpanded ? 2.5 : (isLivePreviewExpanded ? 2.0 : 3.0)
    let glowOpacity: Double = isExpanded ? 0.30 : (isLivePreviewExpanded ? 0.28 : 0.42)
    return shape
      .strokeBorder(gradient, lineWidth: strokeWidth)
      .background(
        shape
          .strokeBorder(gradient, lineWidth: glowWidth)
          .blur(radius: isExpanded ? 2.5 : 2)
          .opacity(glowOpacity)
      )
  }
}

// MARK: - Isolated Quick Ask Subviews (防止波形/实时字幕/输入草稿触发 Markdown 整页重绘)

private struct AskExpandedCardView: View {
  let voice: Voice

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      AskHeaderBarView(voice: voice)
      AskConversationThreadView(voice: voice)
      AskFollowUpBarView(voice: voice)
    }
    .padding(16)
  }
}

private struct AskHeaderBarView: View {
  let voice: Voice
  @State private var pinHover = false
  @State private var freshHover = false
  @State private var closeHover = false

  private var isBusy: Bool {
    voice.isAskStreaming || voice.isAskFollowUpRecording || voice.isAskFollowUpTranscribing
  }

  private var turnCount: Int {
    if !voice.askTurns.isEmpty { return voice.askTurns.count }
    return (!voice.original.isEmpty || !voice.result.isEmpty) ? 1 : 0
  }

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "sparkles")
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(Color(red: 0.56, green: 0.84, blue: 1))
      Text("快速问答")
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(Color.white.opacity(0.92))
      if !voice.askActiveModelLabel.isEmpty {
        Text(voice.askActiveModelLabel)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.48))
          .lineLimit(1)
      }
      if turnCount > 1 {
        Text("\(turnCount) 轮")
          .font(.system(size: 10.5, weight: .semibold))
          .monospacedDigit()
          .foregroundStyle(Color(red: 0.56, green: 0.84, blue: 1))
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(Color.white.opacity(0.08), in: Capsule())
      }
      Spacer(minLength: 0)

      if !isBusy && turnCount > 0 {
        Button {
          voice.startFreshAskConversation()
        } label: {
          Image(systemName: "plus.bubble")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.white.opacity(freshHover ? 0.96 : 0.68))
            .frame(width: 26, height: 26)
            .background(
              Color.white.opacity(freshHover ? 0.16 : 0.08),
              in: Circle()
            )
            .overlay(
              Circle()
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { freshHover = $0 }
        .help("清空当前上下文，开启新语音提问")
        .accessibilityLabel("开启新对话")
      }

      Button {
        voice.toggleAskPinned()
      } label: {
        Image(systemName: voice.isAskPinned ? "pin.fill" : "pin")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(
            voice.isAskPinned
              ? Color(red: 0.48, green: 0.84, blue: 1)
              : Color.white.opacity(pinHover ? 0.96 : 0.68)
          )
          .frame(width: 26, height: 26)
          .background(
            voice.isAskPinned
              ? Color(red: 0.34, green: 0.68, blue: 1).opacity(0.22)
              : Color.white.opacity(pinHover ? 0.16 : 0.08),
            in: Circle()
          )
          .overlay(
            Circle()
              .strokeBorder(
                voice.isAskPinned
                  ? Color(red: 0.48, green: 0.84, blue: 1).opacity(0.42)
                  : Color.white.opacity(0.10),
                lineWidth: 0.75
              )
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { pinHover = $0 }
      .help(voice.isAskPinned ? "已固定浮窗（双击 Esc 不关闭），点击取消固定" : "固定浮窗（切换窗口或按 Esc 不关闭）")
      .accessibilityLabel(voice.isAskPinned ? "取消固定浮窗" : "固定浮窗")

      Button {
        voice.cancel()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(Color.white.opacity(closeHover ? 0.96 : 0.72))
          .frame(width: 26, height: 26)
          .background(
            Color.white.opacity(closeHover ? 0.16 : 0.08),
            in: Circle()
          )
          .overlay(
            Circle()
              .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { closeHover = $0 }
      .help(voice.isAskPinned ? "关闭" : "关闭（或双击 Esc）")
      .accessibilityLabel("关闭")
    }
    .padding(.horizontal, 2)
  }
}

private struct AskConversationThreadView: View {
  let voice: Voice

  private var turns: [QuickAskTurn] {
    if !voice.askTurns.isEmpty { return voice.askTurns }
    guard !voice.original.isEmpty || !voice.result.isEmpty else { return [] }
    return [
      QuickAskTurn(
        question: voice.original,
        answer: voice.result,
        isStreaming: voice.isAskStreaming
      )
    ]
  }

  var body: some View {
    let currentTurns = turns
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(Array(currentTurns.enumerated()), id: \.element.id) { index, turn in
            AskTurnCardView(
              turn: turn,
              index: index,
              total: currentTurns.count,
              insertFeedback: voice.askInsertFeedback?.turnID == turn.id
                ? voice.askInsertFeedback : nil,
              onStop: { voice.stopAskGeneration() },
              onRetry: { voice.retryAskTurn(turn.id) },
              onInsert: { voice.insertAskAnswer(turn.answer, turnID: turn.id) }
            )
          }
          Color.clear
            .frame(height: 1)
            .id("ask-thread-bottom")
        }
        .padding(.vertical, 2)
      }
      .frame(maxHeight: 416)
      .fixedSize(
        horizontal: false,
        vertical: currentTurns.count == 1 && (currentTurns.first?.answer.count ?? 0) < 340
          && (currentTurns.first?.question.count ?? 0) < 85
      )
      .onChange(of: currentTurns.count) {
        withAnimation(.easeOut(duration: 0.16)) {
          proxy.scrollTo("ask-thread-bottom", anchor: .bottom)
        }
      }
      .onChange(of: currentTurns.last?.answer.count ?? 0) {
        if voice.isAskStreaming {
          proxy.scrollTo("ask-thread-bottom", anchor: .bottom)
        }
      }
    }
  }
}

private struct AskTurnCardView: View {
  let turn: QuickAskTurn
  let index: Int
  let total: Int
  let insertFeedback: (turnID: UUID, message: String, inserted: Bool)?
  let onStop: () -> Void
  let onRetry: () -> Void
  let onInsert: () -> Void

  @State private var copied = false
  @State private var copyHover = false
  @State private var insertHover = false
  @State private var showContextSnippet = false
  @State private var copyResetTask: Task<Void, Never>?

  private var insertButton: some View {
    let title: String = insertFeedback?.message ?? "插入"
    let icon: String = insertFeedback.map { $0.inserted ? "checkmark" : "doc.on.clipboard" } ?? "text.insert"
    return Button(action: onInsert) {
      HStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 10.5, weight: .semibold))
        Text(title)
          .font(.system(size: 11, weight: .medium))
      }
      .foregroundStyle(
        insertFeedback != nil
          ? Color(red: 0.36, green: 0.88, blue: 0.56)
          : Color.white.opacity(insertHover ? 0.96 : 0.78)
      )
      .padding(.horizontal, 9)
      .frame(height: 25)
      .background(
        insertFeedback != nil
          ? Color(red: 0.22, green: 0.78, blue: 0.45).opacity(0.18)
          : Color.white.opacity(insertHover ? 0.16 : 0.08),
        in: Capsule()
      )
      .overlay(
        Capsule()
          .strokeBorder(
            insertFeedback != nil
              ? Color(red: 0.36, green: 0.88, blue: 0.56).opacity(0.32)
              : Color.white.opacity(0.10),
            lineWidth: 0.75
          )
      )
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { insertHover = $0 }
    .help("直接插入到当前光标处（不可写入时自动复制）")
  }

  private var copyButton: some View {
    Button {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(turn.answer, forType: .string)
      copyResetTask?.cancel()
      withAnimation(.easeOut(duration: 0.18)) {
        copied = true
      }
      copyResetTask = Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(1500))
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.2)) {
          copied = false
        }
      }
    } label: {
      HStack(spacing: 4) {
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .font(.system(size: 10.5, weight: .semibold))
        Text(copied ? "已复制" : "复制")
          .font(.system(size: 11, weight: .medium))
      }
      .foregroundStyle(
        copied
          ? Color(red: 0.36, green: 0.88, blue: 0.56)
          : Color.white.opacity(copyHover ? 0.96 : 0.78)
      )
      .padding(.horizontal, 9)
      .frame(height: 25)
      .background(
        copied
          ? Color(red: 0.22, green: 0.78, blue: 0.45).opacity(0.18)
          : Color.white.opacity(copyHover ? 0.16 : 0.08),
        in: Capsule()
      )
      .overlay(
        Capsule()
          .strokeBorder(
            copied
              ? Color(red: 0.36, green: 0.88, blue: 0.56).opacity(0.32)
              : Color.white.opacity(0.10),
            lineWidth: 0.75
          )
      )
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { copyHover = $0 }
    .help("复制此回答")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if !turn.question.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 6) {
            Image(systemName: "bubble.left.fill")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(Color.white.opacity(0.48))
            Text(total > 1 ? "问题 \(index + 1)" : "问题")
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.52))
            if let snippet = turn.contextSnippet, !snippet.isEmpty {
              Button {
                withAnimation(.easeOut(duration: 0.16)) {
                  showContextSnippet.toggle()
                }
              } label: {
                HStack(spacing: 3.5) {
                  Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 9.5, weight: .semibold))
                  Text("已附带选区 · \(snippet.count) 字")
                    .font(.system(size: 10.5, weight: .medium))
                  Image(systemName: showContextSnippet ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                }
                .foregroundStyle(Color(red: 0.56, green: 0.84, blue: 1))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color(red: 0.34, green: 0.68, blue: 1).opacity(0.14), in: Capsule())
              }
              .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
          }
          if showContextSnippet, let snippet = turn.contextSnippet, !snippet.isEmpty {
            ScrollView {
              Text(snippet)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.72))
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110)
            .padding(8)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.6)
            )
          }
          Text(turn.question)
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.92))
            .lineSpacing(4)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
          Color.white.opacity(0.055),
          in: RoundedRectangle(cornerRadius: 13, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 13, style: .continuous)
            .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.75)
        )
      }

      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          Image(systemName: turn.error != nil ? "exclamationmark.triangle.fill" : "sparkles")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(
              turn.error != nil ? Color.orange : Color(red: 0.56, green: 0.84, blue: 1)
            )
          Text(
            turn.isStreaming
              ? "正在生成…"
              : (turn.error != nil ? "回答失败" : (total > 1 ? "回答 \(index + 1)" : "回答"))
          )
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.54))
          Spacer(minLength: 0)

          if turn.isStreaming {
            Button(action: onStop) {
              HStack(spacing: 4) {
                Image(systemName: "stop.fill")
                  .font(.system(size: 9, weight: .semibold))
                Text("停止")
                  .font(.system(size: 11, weight: .medium))
              }
              .foregroundStyle(Color.white.opacity(0.92))
              .padding(.horizontal, 10)
              .frame(height: 25)
              .background(Color.red.opacity(0.24), in: Capsule())
              .overlay(
                Capsule()
                  .strokeBorder(Color.red.opacity(0.45), lineWidth: 0.75)
              )
              .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("停止生成并保留当前内容")
            .accessibilityLabel("停止生成")
          } else if turn.error != nil, turn.answer.isEmpty {
            Button(action: onRetry) {
              HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                  .font(.system(size: 10, weight: .semibold))
                Text("重试")
                  .font(.system(size: 11, weight: .medium))
              }
              .foregroundStyle(Color.white.opacity(0.92))
              .padding(.horizontal, 10)
              .frame(height: 25)
              .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
          } else if !turn.answer.isEmpty {
            insertButton
            copyButton
          }
        }

        if !turn.answer.isEmpty {
          MarkdownContentView(
            markdown: turn.answer,
            fontSize: 14,
            lineSpacing: 5,
            isDarkHUD: true
          )
          .equatable()
        } else if turn.isStreaming {
          HStack(spacing: 8) {
            ProgressView()
              .controlSize(.small)
              .colorScheme(.dark)
            Text("正在思考…")
              .font(.system(size: 13))
              .foregroundStyle(Color.white.opacity(0.62))
          }
          .padding(.vertical, 4)
        } else if let error = turn.error {
          Text(error)
            .font(.system(size: 13))
            .foregroundStyle(Color.orange.opacity(0.95))
            .textSelection(.enabled)
        }
      }
      .padding(.horizontal, 14)
      .padding(.top, 10)
      .padding(.bottom, 12)
      .background(
        Color.white.opacity(0.075),
        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 13, style: .continuous)
          .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
      )
    }
    .onDisappear {
      copyResetTask?.cancel()
      copyResetTask = nil
    }
  }
}

private struct AskFollowUpBarView: View {
  let voice: Voice

  var body: some View {
    if voice.isAskFollowUpRecording {
      HStack(spacing: 10) {
        Button {
          voice.cancelAskFollowUp()
        } label: {
          ZStack {
            Circle()
              .fill(Color(red: 0.92, green: 0.24, blue: 0.22))
              .frame(width: 24, height: 24)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
              .fill(.white)
              .frame(width: 8, height: 8)
          }
        }
        .buttonStyle(.plain)
        .help("取消追问录音")

        AskFollowUpWaveformView(voice: voice)
        AskFollowUpLiveTranscriptView(voice: voice)

        Button {
          voice.stopAskFollowUpVoice()
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "arrow.up")
              .font(.system(size: 10.5, weight: .bold))
            Text("发送")
              .font(.system(size: 11.5, weight: .semibold))
          }
          .foregroundStyle(.black)
          .padding(.horizontal, 11)
          .frame(height: 26)
          .background(Color.white, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("结束录音并发送追问")
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        Color(red: 0.24, green: 0.52, blue: 0.96).opacity(0.14),
        in: Capsule()
      )
      .overlay(
        Capsule()
          .strokeBorder(Color(red: 0.48, green: 0.84, blue: 1).opacity(0.35), lineWidth: 0.85)
      )
    } else if voice.isAskFollowUpTranscribing {
      HStack(spacing: 8) {
        ProgressView()
          .controlSize(.small)
          .colorScheme(.dark)
        Text("正在转写追问…")
          .font(.system(size: 12.5))
          .foregroundStyle(Color.white.opacity(0.76))
        Spacer(minLength: 0)
        Button("取消") {
          voice.cancelAskFollowUp()
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(Color.white.opacity(0.72))
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Color.white.opacity(0.10), in: Capsule())
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      .background(Color.white.opacity(0.06), in: Capsule())
      .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
    } else if !voice.isAskStreaming {
      AskFollowUpTextInputView(voice: voice)
    }
  }
}

private struct AskFollowUpWaveformView: View {
  let voice: Voice
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 2) {
      ForEach(Array(voice.levels.prefix(12).enumerated()), id: \.offset) { _, level in
        Capsule()
          .fill(Color(red: 0.56, green: 0.84, blue: 1))
          .frame(width: 2, height: 4 + 14 * level)
      }
    }
    .frame(height: 18)
    .animation(
      reduceMotion ? nil : .easeOut(duration: 0.08),
      value: voice.levels
    )
  }
}

private struct AskFollowUpLiveTranscriptView: View {
  let voice: Voice

  var body: some View {
    let text = voice.liveTranscript
    Text(text.isEmpty ? "正在聆听追问…" : text)
      .font(.system(size: 12.5))
      .foregroundStyle(
        text.isEmpty ? Color.white.opacity(0.62) : Color.white.opacity(0.94)
      )
      .lineLimit(1)
      .truncationMode(.head)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct AskFollowUpTextInputView: View {
  let voice: Voice
  @State private var draft = ""
  @State private var micHover = false

  private var canSend: Bool {
    !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func submit() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    draft = ""
    voice.submitAskFollowUpText(text)
  }

  private var promptText: String {
    if let primary = HotKeys.shared.key(for: .primaryDictation), !primary.isEmpty {
      return "继续追问…（回车发送，或按 \(primary) 语音追问）"
    }
    return "继续追问…（回车发送，或点右侧麦克风语音追问）"
  }

  private var micTooltip: String {
    let primary = HotKeys.shared.key(for: .primaryDictation)
    let ask = HotKeys.shared.key(for: .action(.ask))
    switch (primary, ask) {
    case (let p?, let a?) where !p.isEmpty && !a.isEmpty:
      return "语音追问（也可直接按 \(p) 或 \(a)）"
    case (let p?, _) where !p.isEmpty:
      return "语音追问（也可直接按 \(p)）"
    case (_, let a?) where !a.isEmpty:
      return "语音追问（也可直接按 \(a)）"
    default:
      return "语音追问"
    }
  }

  var body: some View {
    HStack(spacing: 8) {
      ZStack(alignment: .leading) {
        if draft.isEmpty {
          Text(promptText)
            .font(.system(size: 13))
            .foregroundStyle(Color.white.opacity(0.46))
            .lineLimit(1)
            .allowsHitTesting(false)
        }
        TextField("", text: $draft)
          .textFieldStyle(.plain)
          .font(.system(size: 13))
          .foregroundStyle(Color.white.opacity(0.94))
          .onSubmit { submit() }
      }
      .environment(\.colorScheme, .dark)

      Button {
        voice.startAskFollowUpVoice(held: false)
      } label: {
        Image(systemName: "mic.fill")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(Color.white.opacity(micHover ? 0.98 : 0.78))
          .frame(width: 26, height: 26)
          .background(
            Color.white.opacity(micHover ? 0.18 : 0.09),
            in: Circle()
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { micHover = $0 }
      .help(micTooltip)
      .accessibilityLabel("语音追问")

      Button(action: submit) {
        Image(systemName: "arrow.up")
          .font(.system(size: 11.5, weight: .bold))
          .foregroundStyle(canSend ? Color.black : Color.white.opacity(0.35))
          .frame(width: 26, height: 26)
          .background(
            canSend ? Color.white : Color.white.opacity(0.08),
            in: Circle()
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .disabled(!canSend)
      .help("发送追问")
      .accessibilityLabel("发送追问")
    }
    .padding(.leading, 14)
    .padding(.trailing, 7)
    .padding(.vertical, 6)
    .background(Color.white.opacity(0.065), in: Capsule())
    .overlay(Capsule().strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75))
  }
}
