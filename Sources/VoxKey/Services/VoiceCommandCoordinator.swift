import AppKit
import Foundation
import Observation
import OSLog
import VoxKeyKit

private let coordinatorLogger = Logger(
  subsystem: "com.geekmai.VoxKey", category: "voice-commands")

enum VoiceCommandHUDState: Equatable {
  case idle
  case matching(label: String)
  case awaitingConfirmation(prepared: PreparedVoiceCommandAction, remainingSeconds: Int)
  case awaitingDisambiguation(
    transcript: String,
    reason: String,
    candidates: [VoiceCommand]
  )
  case executing(commandName: String, symbol: String)
  case outputCard(title: String, symbol: String, outputText: String, isWarning: Bool)
}

struct VoiceCommandPreviewReport: Equatable {
  enum Kind: Equatable {
    case matched(PreparedVoiceCommandAction)
    case ambiguous(reason: String, candidates: [VoiceCommand])
    case missingParameter(commandName: String, message: String)
    case fallbackToQuickAsk(reason: String)
    case blocked(String)
    case modelError(String)
  }

  let transcript: String
  let usedAI: Bool
  let kind: Kind
  var explanation: String = ""
}

@MainActor @Observable final class VoiceCommandCoordinator {
  static let shared = VoiceCommandCoordinator(missLog: .shared, activity: .shared)

  static let confirmationTimeoutSeconds = 15

  var hudState: VoiceCommandHUDState = .idle
  var liveCandidateName: String?

  var isShowingInteractiveCard: Bool {
    switch hudState {
    case .awaitingConfirmation, .awaitingDisambiguation, .outputCard:
      return true
    default:
      return false
    }
  }

  var isBusy: Bool {
    hudState != .idle
  }

  private let routing: @MainActor () -> VoiceCommandRouting
  private let activity: VoiceCommandActivity?
  private let missLog: VoiceCommandMissLog?
  private let aiRouter: any VoiceCommandAIRouting
  private let executor: any VoiceCommandExecuting
  private let commandsProvider: @MainActor () -> [VoiceCommand]
  private let modelProvider: @MainActor () -> ResolvedVoiceCommandModel
  private var activeSessionID = UUID()
  private var executionConsumed = false
  private var pendingPrepared: PreparedVoiceCommandAction?
  private var pendingTranscript = ""
  private var pendingTargetSnapshot: VoiceCommandTargetSnapshot?
  private var pendingFallbackToQuickAsk: (@MainActor (String, String?, ResolvedVoiceCommandModel) -> Void)?
  private var pendingResolvedModel: ResolvedVoiceCommandModel?
  private var confirmCountdownTask: Task<Void, Never>?
  private var executionTask: Task<Void, Never>?

  init(
    missLog: VoiceCommandMissLog? = nil,
    activity: VoiceCommandActivity? = nil,
    routing: @escaping @MainActor () -> VoiceCommandRouting = { .current() },
    aiRouter: any VoiceCommandAIRouting = LiveVoiceCommandAIRouter(),
    executor: any VoiceCommandExecuting = SystemVoiceCommandExecutor(),
    commandsProvider: @escaping @MainActor () -> [VoiceCommand] = { VoiceCommandStore.shared.commands },
    modelProvider: @escaping @MainActor () -> ResolvedVoiceCommandModel = {
      ((try? AIServiceStore.load()) ?? .defaults).resolvedVoiceCommandModel()
    }
  ) {
    self.activity = activity
    self.routing = routing
    self.missLog = missLog
    self.aiRouter = aiRouter
    self.executor = executor
    self.commandsProvider = commandsProvider
    self.modelProvider = modelProvider
  }

  func beginRecording(sessionID: UUID, targetSnapshot: VoiceCommandTargetSnapshot) {
    resetInternalState()
    activeSessionID = sessionID
    pendingTargetSnapshot = targetSnapshot
    liveCandidateName = nil
    hudState = .idle
  }

  // 字幕只保留最新一帧，最多一个匹配任务在途。停录后完整转写独立匹配。
  @ObservationIgnored private var pendingPreview: String?
  @ObservationIgnored private var previewWorker: Task<Void, Never>?

  func updateLiveCandidatePreview(transcript: String) {
    pendingPreview = transcript
    guard previewWorker == nil else { return }
    previewWorker = Task { [weak self] in
      while let self, !Task.isCancelled, let text = self.pendingPreview {
        self.pendingPreview = nil
        let commands = self.commandsProvider()
        let name = await Task.detached(priority: .utility) { () -> String? in
          switch VoiceCommandMatcher.matchLocal(transcript: text, commands: commands) {
          case .matched(let hit):
            return hit.command.name.isEmpty ? hit.command.actionType.title : hit.command.name
          case .ambiguous(let hits):
            return "候选：" + hits.prefix(2).map(\.command.name).joined(separator: " / ")
          case .noMatch: return nil
          }
        }.value
        guard !Task.isCancelled else { return }
        self.liveCandidateName = name
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
      }
      if !Task.isCancelled { self?.previewWorker = nil }
    }
  }

  private func stopPreview() {
    previewWorker?.cancel()
    previewWorker = nil
    pendingPreview = nil
    liveCandidateName = nil
  }

  func cancelSession() {
    resetInternalState()
    activeSessionID = UUID()
    hudState = .idle
    liveCandidateName = nil
  }

  private func resetInternalState() {
    stopPreview()
    confirmCountdownTask?.cancel()
    confirmCountdownTask = nil
    executionTask?.cancel()
    executionTask = nil
    HotKeys.shared.setConfirmReturnInterceptActive(false)
    pendingPrepared = nil
    pendingTranscript = ""
    pendingFallbackToQuickAsk = nil
    pendingResolvedModel = nil
    executionConsumed = false
  }

  private func recordMiss(_ transcript: String, target: VoiceCommandTargetSnapshot, reason: String) {
    guard !target.isSecure else { return }
    missLog?.record(transcript, reason: reason)
  }

  /// 主流程入口：收到最终转写文本后依次执行本地匹配 → 按需提参 / AI 智能匹配 → 准备 → 按需确认 → 执行或进入快速问答。
  func processFinalTranscript(
    _ transcript: String,
    sessionID: UUID,
    targetSnapshot: VoiceCommandTargetSnapshot,
    onStreamingQuickAskDelta: @escaping @MainActor (String, ResolvedVoiceCommandModel) -> Void,
    onFinishWithQuickAsk: @escaping @MainActor (String, String?, ResolvedVoiceCommandModel) -> Void,
    onFinishWithNotice: @escaping @MainActor (String, Bool, Int?) -> Void,
    onShowHUD: @escaping @MainActor () -> Void
  ) async {
    guard sessionID == activeSessionID else { return }
    stopPreview()
    let trimmed = VoiceCommandMatcher.stripTrailingPunctuation(
      transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    )
    guard !trimmed.isEmpty else {
      onFinishWithNotice("没有识别到语音，请重试", true, 3)
      return
    }

    pendingTranscript = trimmed
    pendingTargetSnapshot = targetSnapshot
    pendingFallbackToQuickAsk = onFinishWithQuickAsk
    liveCandidateName = nil

    let commands = commandsProvider()
    var blocked: VoiceCommandMatcher.BlockReason?
    let localOutcome = VoiceCommandMatcher.matchLocal(transcript: transcript, commands: commands) {
      blocked = $0
    }

    switch localOutcome {
    case .matched(let localMatch):
      await continueMatchedCommand(
        command: localMatch.command,
        matchSource: .local,
        triggerWord: localMatch.triggerWord,
        content: localMatch.content,
        transcript: trimmed,
        preExtractedParams: [:],
        sessionID: sessionID,
        targetSnapshot: targetSnapshot,
        onFinishWithNotice: onFinishWithNotice,
        onShowHUD: onShowHUD
      )

    case .ambiguous(let localHits):
      guard sessionID == activeSessionID else { return }
      pendingResolvedModel = modelProvider()
      hudState = .awaitingDisambiguation(
        transcript: trimmed,
        reason: "有多条触发词相近的指令，请选择要执行哪一条",
        candidates: localHits.map(\.command)
      )
      onShowHUD()

    case .noMatch:
      if let blocked {
        hudState = .idle
        if blocked == .question, routing().answer {
          // 问句直接走只回答的通道，不能再由分类模型选中动作。
          onFinishWithQuickAsk(trimmed, nil, modelProvider())
          return
        }
        recordMiss(transcript, target: targetSnapshot, reason: blocked.message)
        onFinishWithNotice(blocked.message, false, 3)
        return
      }
      if !routing().matching {
        if routing().answer {
          hudState = .idle
          onFinishWithQuickAsk(trimmed, nil, modelProvider())
          return
        }
        let count = commands.filter { $0.isExecutable }.count
        recordMiss(transcript, target: targetSnapshot, reason: count == 0 ? "没有可执行的指令"
          : "未匹配到触发词（可用指令 \(count) 条，已关闭 AI 兜底）")
        hudState = .idle
        onFinishWithNotice("未设置该语音指令", true, 3)
        return
      }
      await runAIMatchOrQuickAsk(
        transcript: trimmed,
        commands: commands,
        sessionID: sessionID,
        targetSnapshot: targetSnapshot,
        onStreamingQuickAskDelta: onStreamingQuickAskDelta,
        onFinishWithQuickAsk: onFinishWithQuickAsk,
        onFinishWithNotice: onFinishWithNotice,
        onShowHUD: onShowHUD
      )
    }
  }

  private func runAIMatchOrQuickAsk(
    transcript: String,
    commands: [VoiceCommand],
    sessionID: UUID,
    targetSnapshot: VoiceCommandTargetSnapshot,
    onStreamingQuickAskDelta: @escaping @MainActor (String, ResolvedVoiceCommandModel) -> Void,
    onFinishWithQuickAsk: @escaping @MainActor (String, String?, ResolvedVoiceCommandModel) -> Void,
    onFinishWithNotice: @escaping @MainActor (String, Bool, Int?) -> Void,
    onShowHUD: @escaping @MainActor () -> Void
  ) async {
    let model = modelProvider()
    pendingResolvedModel = model

    if case .unavailable(let reason) = model {
      recordMiss(transcript, target: targetSnapshot, reason: "本地未命中，AI 模型不可用")
      hudState = .idle
      onFinishWithNotice(reason, true, 8)
      return
    }

    let allowAnswer = routing().answer
    let eligible = VoiceCommandAIProtocol.eligibleCandidates(from: commands)
    if eligible.isEmpty {
      recordMiss(transcript, target: targetSnapshot, reason: "本地未命中，没有开启 AI 匹配的指令")
      // 无可参与 AI 匹配的指令：跳过分类直接进入快速问答流式回答
      hudState = .idle
      if allowAnswer { onFinishWithQuickAsk(transcript, nil, model) }
      else { onFinishWithNotice("没有可供 AI 匹配的指令", true, 3) }
      return
    }

    hudState = .matching(label: "正在理解意图…")
    onShowHUD()

    do {
      let decision = try await aiRouter.routeOrAnswer(
        transcript: transcript,
        candidates: eligible,
        model: model,
        allowDirectAnswerStream: allowAnswer
      ) { partial in
        Task { @MainActor [weak self] in
          guard let self, allowAnswer, self.routing().answer, self.activeSessionID == sessionID else { return }
          self.hudState = .idle
          onStreamingQuickAskDelta(partial, model)
        }
      }
      guard sessionID == activeSessionID, !Task.isCancelled else { return }

      guard routing().matching else {
        hudState = .idle
        onFinishWithNotice("AI 匹配已关闭，未执行指令", false, 3)
        return
      }
      switch decision {
      case .selectCommand(let commandID, let content, let params):
        // 执行前再次核对最新配置，确保指令仍启用且开启 AI 智能匹配。
        guard let latest = commandsProvider().first(where: { $0.id == commandID }),
          latest.isEligibleForAIMatching, commands.contains(latest)
        else {
          hudState = .idle
          onFinishWithNotice("指令配置已变化，未执行", true, 5)
          return
        }
        await continueMatchedCommand(
          command: latest,
          matchSource: .ai,
          triggerWord: "",
          content: content,
          transcript: transcript,
          preExtractedParams: params,
          sessionID: sessionID,
          targetSnapshot: targetSnapshot,
          onFinishWithNotice: onFinishWithNotice,
          onShowHUD: onShowHUD
        )

      case .clarify(let candidateIDs, let reason):
        let latestList = commandsProvider()
        let latestCommands = candidateIDs.compactMap { cid in latestList.first(where: { $0.id == cid }) }
          .filter { $0.isEligibleForAIMatching && commands.contains($0) }
        guard latestCommands.count >= 2 else {
          hudState = .idle
          onFinishWithNotice("未能明确目标指令，请重试", true, 5)
          return
        }
        hudState = .awaitingDisambiguation(
          transcript: transcript,
          reason: reason,
          candidates: latestCommands
        )
        onShowHUD()

      case .missingParameter(let commandID, _, let prompt):
        let name = commandsProvider().first(where: { $0.id == commandID })?.name ?? "语音指令"
        hudState = .idle
        onFinishWithNotice("\(name)：\(prompt)", true, 6)

      case .directAnswer(let answer):
        hudState = .idle
        if allowAnswer && routing().answer { onFinishWithQuickAsk(transcript, answer, model) }
        else { onFinishWithNotice("未匹配到语音指令", true, 3) }

      case .noMatch:
        recordMiss(transcript, target: targetSnapshot, reason: "本地和 AI 均未匹配到指令")
        hudState = .idle
        if allowAnswer && routing().answer { onFinishWithQuickAsk(transcript, nil, model) }
        else { onFinishWithNotice("未匹配到语音指令", true, 3) }

      case .protocolError(let msg):
        recordMiss(transcript, target: targetSnapshot, reason: "本地未命中，AI 返回格式异常")
        hudState = .idle
        onFinishWithNotice(msg, true, 6)
      }
    } catch {
      guard sessionID == activeSessionID, !(error is CancellationError) else { return }
      hudState = .idle
      recordMiss(transcript, target: targetSnapshot, reason: "本地未命中，AI 匹配请求失败")
      FailureLog.record("语音指令 AI 匹配", error: error)
      onFinishWithNotice(error.localizedDescription, true, 8)
    }
  }

  // 只让模型补全本地无法理解的时间。模型不能改变动作、目标列表或指定循环规则。
  private func assistSchedule(_ command: VoiceCommand, content: String) async throws -> ParsedChineseSchedule? {
    let config = command.actionConfig.builtIn
    guard command.actionType == .builtIn, !command.savesGetNote, config.assistSchedule,
      config.parseSchedule(content).issue == ChineseDateTimeParser.ambiguousTime else { return nil }
    guard !content.contains("每") else { throw VoxError("请明确重复日期，例如每周一上午九点") }
    let model = modelProvider()
    if case .unavailable(let reason) = model { throw VoxError(reason) }
    var request = command
    request.parameters = [
      VoiceCommandParameter(name: "title", label: "事项标题", description: "只保留事项，不带时间"),
      VoiceCommandParameter(name: "start", label: "开始时间", description: "按本地时间转成 yyyy-MM-dd HH:mm，无法确定时报告缺失"),
      VoiceCommandParameter(name: "minutes", label: "时长", description: "仅当用户指定时长或结束时间时返回总分钟数",
        type: .integer, required: false, minValue: 1, maxValue: 10080)
    ]
    let result = try await aiRouter.extractParameters(transcript: content, command: request, model: model)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    formatter.isLenient = false
    guard result.missingFields.isEmpty,
      let title = result.parameters["title"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !title.isEmpty, title.count <= 500,
      let raw = result.parameters["start"], let start = formatter.date(from: raw),
      formatter.string(from: start) == raw, start > Date(),
      let minutes = Int(result.parameters["minutes"] ?? String(config.defaultDurationMinutes)),
      (1...10080).contains(minutes)
    else { throw VoxError("AI 未能确定有效时间，请明确日期、时间和事项") }
    return ParsedChineseSchedule(title: title, startDate: start,
      endDate: start.addingTimeInterval(Double(minutes) * 60), hasExplicitDate: true,
      hasExplicitTime: true, durationMinutes: minutes)
  }

  private func continueMatchedCommand(
    command: VoiceCommand,
    matchSource: VoiceCommandMatchSource,
    triggerWord: String,
    content: String,
    transcript: String,
    preExtractedParams: [String: String],
    sessionID: UUID,
    targetSnapshot: VoiceCommandTargetSnapshot,
    onFinishWithNotice: @escaping @MainActor (String, Bool, Int?) -> Void,
    onShowHUD: @escaping @MainActor () -> Void
  ) async {
    guard sessionID == activeSessionID else { return }

    var extracted = preExtractedParams
    // 仅当本地命中且存在需要 AI 提取的参数时才单独调用参数提取（纯本地指令绝不发起文本模型请求）。
    if matchSource == .local && command.needsAIParameterExtraction {
      let model = modelProvider()
      if case .unavailable(let reason) = model {
        hudState = .idle
        onFinishWithNotice(reason, true, 8)
        return
      }
      hudState = .matching(label: "正在提取参数…")
      onShowHUD()
      do {
        let res = try await aiRouter.extractParameters(
          transcript: transcript, command: command, model: model)
        guard sessionID == activeSessionID, !Task.isCancelled else { return }
        extracted = res.parameters
        if !res.missingFields.isEmpty {
          let labels = res.missingFields.map { field in
            command.parameters.first(where: { $0.name == field })?.displayName ?? field
          }.joined(separator: "、")
          hudState = .idle
          onFinishWithNotice("\(command.name)：还缺少 \(labels)", true, 6)
          return
        }
      } catch {
        guard sessionID == activeSessionID, !(error is CancellationError) else { return }
        hudState = .idle
        FailureLog.record("语音指令参数提取", error: error)
        onFinishWithNotice("参数提取失败：\(error.localizedDescription)", true, 6)
        return
      }
    }

    let cleanedContent = VoiceCommandMatcher.stripTrailingPunctuation(content)
    // 仅采集当前指令实际引用到的上下文变量（切窗后不拿新窗口内容替代）。
    let runtimeContext = await captureRuntimeContext(
      for: command,
      transcript: transcript,
      triggerWord: triggerWord,
      content: cleanedContent,
      targetSnapshot: targetSnapshot
    )
    guard sessionID == activeSessionID, !Task.isCancelled else { return }

    let prepared: PreparedVoiceCommandAction
    do {
      let assisted = try await assistSchedule(command, content: cleanedContent)
      guard sessionID == activeSessionID, !Task.isCancelled else { return }
      guard command.isExecutable && commandsProvider().contains(command) else {
        hudState = .idle
        onFinishWithNotice("指令配置已变化，请重新说出指令", true, 4)
        return
      }
      prepared = try VoiceCommandPreparer.prepare(
        command: command,
        matchSource: matchSource,
        triggerWord: triggerWord,
        context: runtimeContext,
        extractedParameters: extracted,
        targetSnapshot: targetSnapshot, assistedSchedule: assisted
      )
    } catch {
      guard sessionID == activeSessionID, !Task.isCancelled else { return }
      hudState = .idle
      onFinishWithNotice(error.localizedDescription, true, 6)
      return
    }

    if prepared.requiresConfirmation {
      enterConfirmation(
        prepared: prepared,
        sessionID: sessionID,
        onFinishWithNotice: onFinishWithNotice,
        onShowHUD: onShowHUD
      )
    } else {
      await executeOnce(
        prepared: prepared,
        sessionID: sessionID,
        onFinishWithNotice: onFinishWithNotice,
        onShowHUD: onShowHUD
      )
    }
  }

  private func enterConfirmation(
    prepared: PreparedVoiceCommandAction,
    sessionID: UUID,
    onFinishWithNotice: @escaping @MainActor (String, Bool, Int?) -> Void,
    onShowHUD: @escaping @MainActor () -> Void
  ) {
    guard sessionID == activeSessionID, !executionConsumed else { return }
    pendingPrepared = prepared
    hudState = .awaitingConfirmation(
      prepared: prepared, remainingSeconds: Self.confirmationTimeoutSeconds)
    onShowHUD()

    HotKeys.shared.setConfirmReturnInterceptActive(true) { [weak self] in
      self?.confirmPendingExecution(
        onFinishWithNotice: onFinishWithNotice,
        onShowHUD: onShowHUD
      )
    }

    confirmCountdownTask?.cancel()
    confirmCountdownTask = Task { @MainActor [weak self] in
      var remaining = Self.confirmationTimeoutSeconds
      while remaining > 0 {
        try? await Task.sleep(for: .seconds(1))
        guard let self, !Task.isCancelled, self.activeSessionID == sessionID,
          !self.executionConsumed, self.pendingPrepared != nil
        else { return }
        remaining -= 1
        if remaining > 0 {
          self.hudState = .awaitingConfirmation(prepared: prepared, remainingSeconds: remaining)
        }
      }
      guard let self, self.activeSessionID == sessionID, !self.executionConsumed else { return }
      self.cancelSession()
      onFinishWithNotice("已超时取消执行", false, 2)
    }
  }

  /// 确认执行（单次消费守卫：按钮点击、回车快捷键或重复回调只会触发一次执行）。
  func confirmPendingExecution(
    onFinishWithNotice: (@MainActor (String, Bool, Int?) -> Void)? = nil,
    onShowHUD: (@MainActor () -> Void)? = nil
  ) {
    guard !executionConsumed, let prepared = pendingPrepared else { return }
    let sessionID = activeSessionID
    confirmCountdownTask?.cancel()
    confirmCountdownTask = nil
    HotKeys.shared.setConfirmReturnInterceptActive(false)
    pendingPrepared = nil

    // 确认前再次核验指令仍启用且未被删除
    guard let latest = commandsProvider().first(where: { $0.id == prepared.commandID }),
      latest.isExecutable, latest == prepared.sourceCommand
    else {
      cancelSession()
      let finish = onFinishWithNotice ?? { msg, isErr, sec in
        Voice.shared.presentVoiceCommandNotice(msg, isError: isErr, seconds: sec)
      }
      finish("指令已变化、停用或删除，未执行", true, 4)
      return
    }

    let finishCallback = onFinishWithNotice ?? { msg, isErr, sec in
      Voice.shared.presentVoiceCommandNotice(msg, isError: isErr, seconds: sec)
    }
    let showCallback = onShowHUD ?? { Voice.shared.show() }

    executionTask = Task { @MainActor [weak self] in
      await self?.executeOnce(
        prepared: prepared,
        sessionID: sessionID,
        onFinishWithNotice: finishCallback,
        onShowHUD: showCallback
      )
    }
  }

  func selectDisambiguationCandidate(_ command: VoiceCommand) {
    let sessionID = activeSessionID
    let transcript = pendingTranscript
    let snapshot = pendingTargetSnapshot ?? VoiceCommandTargetSnapshot.captureCurrent()
    guard case .awaitingDisambiguation(_, _, let options) = hudState, options.contains(command),
      command.isExecutable, commandsProvider().contains(command) else {
      cancelSession()
      Voice.shared.presentVoiceCommandNotice("指令配置已变化，未执行", isError: true, seconds: 4)
      return
    }

    // 从本地剥离触发词（若命中前缀），否则将整句作为内容
    var triggerWord = ""
    var content = transcript
    if case .matched(let hit) = VoiceCommandMatcher.matchLocal(
      transcript: transcript, commands: [command])
    {
      triggerWord = hit.triggerWord
      content = hit.content
    }

    executionTask = Task { @MainActor [weak self] in
      await self?.continueMatchedCommand(
        command: command,
        matchSource: .ai,
        triggerWord: triggerWord,
        content: content,
        transcript: transcript,
        preExtractedParams: [:],
        sessionID: sessionID,
        targetSnapshot: snapshot,
        onFinishWithNotice: { msg, isErr, sec in
          Voice.shared.presentVoiceCommandNotice(msg, isError: isErr, seconds: sec)
        },
        onShowHUD: { Voice.shared.show() }
      )
    }
  }

  func fallbackToQuickAskFromDisambiguation() {
    let transcript = pendingTranscript
    let model = pendingResolvedModel ?? modelProvider()
    let callback = pendingFallbackToQuickAsk
    hudState = .idle
    pendingPrepared = nil
    callback?(transcript, nil, model)
  }

  private func executeOnce(
    prepared: PreparedVoiceCommandAction,
    sessionID: UUID,
    onFinishWithNotice: @escaping @MainActor (String, Bool, Int?) -> Void,
    onShowHUD: @escaping @MainActor () -> Void
  ) async {
    guard sessionID == activeSessionID, !executionConsumed else { return }
    executionConsumed = true
    confirmCountdownTask?.cancel()
    confirmCountdownTask = nil
    HotKeys.shared.setConfirmReturnInterceptActive(false)

    hudState = .executing(commandName: prepared.commandName, symbol: prepared.commandSymbol)
    onShowHUD()

    guard !Task.isCancelled, prepared.sourceCommand.isExecutable,
      commandsProvider().contains(prepared.sourceCommand),
      scriptUnchanged(prepared) else {
      hudState = .idle
      onFinishWithNotice("指令或脚本已变化，请重新发起", true, 4)
      return
    }
    let execResult = await executeAndRecord(prepared)
    guard sessionID == activeSessionID else { return }

    coordinatorLogger.info(
      "VoiceCommand finished: action=\(prepared.actionType.rawValue, privacy: .public) duration=\(execResult.duration, format: .fixed(precision: 2), privacy: .public)s"
    )

    if self === Self.shared {
      switch execResult.status {
      case .completed, .launched: VoiceCommandStore.shared.recordUse(prepared.commandID)
      case .failed, .unknown: break
      }
    }
    switch execResult.status {
    case .launched(let msg):
      hudState = .idle
      SoundFeedback.shared.playStop()
      onFinishWithNotice(msg, false, 2)

    case .completed(let msg, let outputText):
      SoundFeedback.shared.playStop()
      if let outputText, !outputText.isEmpty {
        hudState = .outputCard(
          title: msg,
          symbol: prepared.commandSymbol,
          outputText: outputText,
          isWarning: false
        )
        onShowHUD()
      } else {
        hudState = .idle
        onFinishWithNotice(msg, false, 2)
      }

    case .failed(let msg):
      hudState = .idle
      onFinishWithNotice(msg, true, 8)

    case .unknown(let msg):
      hudState = .idle
      onFinishWithNotice(msg, true, 8)
    }
  }

  // MARK: - 按需动态上下文采集

  private func captureRuntimeContext(
    for command: VoiceCommand,
    transcript: String,
    triggerWord: String,
    content: String,
    targetSnapshot: VoiceCommandTargetSnapshot
  ) async -> VoiceCommandRuntimeContext {
    let needed = command.requiredContextVariables
    var selectedText = ""
    var clipboard = ""
    var browserURL = ""

    let frontApp = NSRunningApplication(processIdentifier: targetSnapshot.pid)
    let stillSameApp =
      NSWorkspace.shared.frontmostApplication?.processIdentifier == targetSnapshot.pid

    if needed.contains(.selectedText), !targetSnapshot.isSecure, stillSameApp {
      selectedText = await ContextCapture.captureSelectedText(frontmostApp: frontApp, maxChars: 4000)
    }
    if needed.contains(.clipboard) {
      clipboard = ContextCapture.captureClipboardText()
    }
    if needed.contains(.browserURL), stillSameApp {
      browserURL = await ContextCapture.captureActiveBrowserURL(frontmostApp: frontApp) ?? ""
    }

    return VoiceCommandRuntimeContext(
      transcript: transcript,
      triggerWord: triggerWord,
      content: content,
      selectedText: selectedText,
      clipboard: clipboard,
      appName: targetSnapshot.appName,
      windowTitle: targetSnapshot.windowTitle,
      browserURL: browserURL
    )
  }

  // MARK: - 图形界面预览匹配 & 真实试运行（共享同一匹配与准备链路）

  func previewMatch(
    transcript rawTranscript: String,
    commands: [VoiceCommand],
    useAI: Bool,
    focusCommand: VoiceCommand? = nil
  ) async -> VoiceCommandPreviewReport {
    let transcript = VoiceCommandMatcher.stripTrailingPunctuation(
      rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    )
    guard !transcript.isEmpty else {
      return VoiceCommandPreviewReport(
        transcript: "",
        usedAI: useAI,
        kind: .modelError("请输入一句测试语音文本")
      )
    }

    let snapshot = VoiceCommandTargetSnapshot.captureCurrent()
    let storedAtPreview = commandsProvider()
    let targetCommands = focusCommand.map { [$0] } ?? commands

    // 1. 先跑本地规则匹配
    var blocked: VoiceCommandMatcher.BlockReason?
    var rule = ""
    let outcome = VoiceCommandMatcher.matchExplained(transcript: rawTranscript, commands: targetCommands,
      onRule: { rule = $0 }, onBlocked: { blocked = $0 })
    if let blocked {
      return VoiceCommandPreviewReport(transcript: transcript, usedAI: false,
        kind: .blocked(blocked.message))
    }
    switch outcome {
    case .matched(let hit):
      var extracted: [String: String] = [:]
      if hit.command.needsAIParameterExtraction {
        if useAI {
          let model = modelProvider()
          if case .unavailable(let reason) = model {
            return VoiceCommandPreviewReport(
              transcript: transcript, usedAI: true, kind: .modelError(reason))
          }
          do {
            let res = try await aiRouter.extractParameters(
              transcript: transcript, command: hit.command, model: model)
            extracted = res.parameters
            if !res.missingFields.isEmpty {
              return VoiceCommandPreviewReport(
                transcript: transcript,
                usedAI: true,
                kind: .missingParameter(
                  commandName: hit.command.name,
                  message: "缺少必填参数：\(res.missingFields.joined(separator: "、"))"
                )
              )
            }
          } catch {
            return VoiceCommandPreviewReport(
              transcript: transcript, usedAI: true, kind: .modelError(error.localizedDescription))
          }
        } else {
          // 仅测本地规则时不调用模型
        }
      }

      let ctx = await captureRuntimeContext(
        for: hit.command,
        transcript: transcript,
        triggerWord: hit.triggerWord,
        content: hit.content,
        targetSnapshot: snapshot
      )
      do {
        let assisted = useAI ? try await assistSchedule(hit.command, content: hit.content) : nil
        var prepared = try VoiceCommandPreparer.prepare(
          command: hit.command,
          matchSource: .local,
          triggerWord: hit.triggerWord,
          context: ctx,
          extractedParameters: extracted,
          targetSnapshot: snapshot, assistedSchedule: assisted
        )
        prepared.previewBaseline = storedAtPreview.first { $0.id == hit.command.id }
        return VoiceCommandPreviewReport(
          transcript: transcript, usedAI: assisted != nil || (useAI && hit.command.needsAIParameterExtraction),
          kind: .matched(prepared), explanation: rule == "直接匹配" ? hit.matchMode.shortTitle + "匹配" : rule)
      } catch VoiceCommandValidationError.missingParameter(_, let msg) {
        return VoiceCommandPreviewReport(
          transcript: transcript,
          usedAI: false,
          kind: .missingParameter(commandName: hit.command.name, message: msg),
          explanation: "已识别触发词「\(hit.triggerWord)」"
        )
      } catch {
        return VoiceCommandPreviewReport(
          transcript: transcript, usedAI: false, kind: .modelError(error.localizedDescription))
      }

    case .ambiguous(let hits):
      return VoiceCommandPreviewReport(
        transcript: transcript,
        usedAI: false,
        kind: .ambiguous(reason: rule + "，同时命中 " + hits.map { "「\($0.command.name)」（\($0.triggerWord)）" }.joined(separator: "、"), candidates: hits.map(\.command))
      )

    case .noMatch:
      if !routing().matching {
        return VoiceCommandPreviewReport(
          transcript: transcript,
          usedAI: false,
          kind: .fallbackToQuickAsk(reason: routing().summary)
        )
      }
      guard useAI else {
        return VoiceCommandPreviewReport(
          transcript: transcript,
          usedAI: false,
          kind: .fallbackToQuickAsk(reason: routing().summary)
        )
      }
    }

    // 2. AI 智能匹配预览（不触发流式问答正文，只预览分类与提参）
    let eligible = VoiceCommandAIProtocol.eligibleCandidates(from: targetCommands)
    guard !eligible.isEmpty else {
      return VoiceCommandPreviewReport(
        transcript: transcript,
        usedAI: true,
        kind: .fallbackToQuickAsk(reason: routing().summary)
      )
    }

    let model = modelProvider()
    if case .unavailable(let reason) = model {
      return VoiceCommandPreviewReport(
        transcript: transcript, usedAI: true, kind: .modelError(reason))
    }

    do {
      let decision = try await aiRouter.routeOrAnswer(
        transcript: transcript,
        candidates: eligible,
        model: model,
        allowDirectAnswerStream: false,
        onAnswerDelta: nil
      )
      switch decision {
      case .selectCommand(let commandID, let content, let params):
        guard let cmd = targetCommands.first(where: { $0.id == commandID }),
          cmd.isEligibleForAIMatching
        else {
          return VoiceCommandPreviewReport(
            transcript: transcript, usedAI: true, kind: .modelError("模型选择了不可执行的指令"))
        }
        let ctx = await captureRuntimeContext(
          for: cmd,
          transcript: transcript,
          triggerWord: "",
          content: content,
          targetSnapshot: snapshot
        )
        do {
          let assisted = try await assistSchedule(cmd, content: content)
          var prepared = try VoiceCommandPreparer.prepare(
            command: cmd,
            matchSource: .ai,
            triggerWord: "",
            context: ctx,
            extractedParameters: params,
            targetSnapshot: snapshot, assistedSchedule: assisted
          )
          prepared.previewBaseline = storedAtPreview.first { $0.id == cmd.id }
          return VoiceCommandPreviewReport(
            transcript: transcript, usedAI: true, kind: .matched(prepared))
        } catch VoiceCommandValidationError.missingParameter(_, let msg) {
          return VoiceCommandPreviewReport(
            transcript: transcript,
            usedAI: true,
            kind: .missingParameter(commandName: cmd.name, message: msg)
          )
        } catch {
          return VoiceCommandPreviewReport(
            transcript: transcript, usedAI: true, kind: .modelError(error.localizedDescription))
        }

      case .clarify(let ids, let reason):
        let list = ids.compactMap { id in targetCommands.first(where: { $0.id == id }) }
        return VoiceCommandPreviewReport(
          transcript: transcript, usedAI: true, kind: .ambiguous(reason: reason, candidates: list))

      case .missingParameter(let id, _, let prompt):
        let name = targetCommands.first(where: { $0.id == id })?.name ?? "语音指令"
        return VoiceCommandPreviewReport(
          transcript: transcript,
          usedAI: true,
          kind: .missingParameter(commandName: name, message: prompt)
        )

      case .noMatch, .directAnswer:
        return VoiceCommandPreviewReport(
          transcript: transcript,
          usedAI: true,
          kind: .fallbackToQuickAsk(reason: routing().summary)
        )

      case .protocolError(let msg):
        return VoiceCommandPreviewReport(
          transcript: transcript, usedAI: true, kind: .modelError(msg))
      }
    } catch {
      return VoiceCommandPreviewReport(
        transcript: transcript, usedAI: true, kind: .modelError(error.localizedDescription))
    }
  }

  private func scriptUnchanged(_ prepared: PreparedVoiceCommandAction) -> Bool {
    do { return try prepared.sourceCommand.externalScriptStamp() == prepared.scriptStamp }
    catch { return false }
  }

  /// 真实试运行（仅在用户在测试面板明确点击「确认并试运行」后调用）。
  func trialRun(_ prepared: PreparedVoiceCommandAction) async -> VoiceCommandExecutionResult {
    guard commandsProvider().first(where: { $0.id == prepared.sourceCommand.id }) == prepared.previewBaseline,
      scriptUnchanged(prepared) else {
      return VoiceCommandExecutionResult(status: .failed(message: "指令或脚本已变化，请重新预览"),
        duration: 0, outputBehavior: prepared.outputBehavior, didCopyOutput: false, didInsertOutput: false)
    }
    var trial = prepared
    trial.isTrial = true
    return await executeAndRecord(trial)
  }

  private func executeAndRecord(_ prepared: PreparedVoiceCommandAction) async -> VoiceCommandExecutionResult {
    let result = await executor.execute(prepared)
    let status: String
    switch result.status {
    case .launched:
      // 笔记由队列按任务 ID 跟踪到最终回执。
      if prepared.sourceCommand.savesGetNote { return result }
      status = "已启动"
    case .completed: status = "已完成"
    case .failed: status = "执行失败"
    case .unknown: status = "结果待确认"
    }
    activity?.record(name: prepared.commandName, source: prepared.activitySource, status: status)
    return result
  }
}
