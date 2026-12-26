import AppKit
import Carbon
import Foundation
import OSLog
import VoxKeyKit

private let executorLogger = Logger(
  subsystem: "com.geekmai.VoxKey", category: "voice-commands")

struct VoiceCommandTargetSnapshot: Equatable, Sendable {
  let pid: pid_t
  let bundleID: String
  let appName: String
  let windowTitle: String
  let isSecure: Bool

  @MainActor
  static func captureCurrent() -> VoiceCommandTargetSnapshot {
    let front = NSWorkspace.shared.frontmostApplication
    let pid = front?.processIdentifier ?? 0
    let bundleID = front?.bundleIdentifier ?? ""
    let appName = front?.localizedName ?? ""
    let isSelf = pid == getpid()
    let windowTitle = isSelf ? "" : (Self.focusedWindowTitle(pid: pid) ?? "")
    let isSecure =
      IsSecureEventInputEnabled()
      || (!isSelf && Self.isFocusedElementSecure(pid: pid))
    return VoiceCommandTargetSnapshot(
      pid: pid,
      bundleID: bundleID,
      appName: appName,
      windowTitle: windowTitle,
      isSecure: isSecure
    )
  }

  @MainActor
  func isStillFrontmostAndSafe() -> Bool {
    guard pid > 0, pid != getpid() else { return false }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
    guard !IsSecureEventInputEnabled() else { return false }
    if Self.isFocusedElementSecure(pid: pid) { return false }
    if !windowTitle.isEmpty,
      let currentTitle = Self.focusedWindowTitle(pid: pid),
      !currentTitle.isEmpty,
      currentTitle != windowTitle
    {
      return false
    }
    return true
  }

  private static func focusedWindowTitle(pid: pid_t) -> String? {
    guard pid > 0, AXIsProcessTrusted() else { return nil }
    var ref: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &ref)
        == .success,
      let ref, CFGetTypeID(ref) == AXUIElementGetTypeID()
    else { return nil }
    let win = ref as! AXUIElement
    var titleRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success
    else { return nil }
    return titleRef as? String
  }

  private static func isFocusedElementSecure(pid: pid_t) -> Bool {
    guard pid > 0, AXIsProcessTrusted() else { return false }
    var focusedRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as CFString, &focusedRef)
        == .success,
      let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID()
    else { return false }
    let element = focusedRef as! AXUIElement
    var subroleRef: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
    return (subroleRef as? String) == (kAXSecureTextFieldSubrole as String)
  }
}

enum PreparedActionPayload: Equatable, Sendable {
  case openURL(url: URL, browserBundleID: String?, browserName: String?)
  case openApp(bundleID: String, appName: String, appPath: String)
  case openPath(path: String, displayName: String, isDirectory: Bool)
  case runShortcut(
    identifier: String,
    name: String,
    inputText: String?,
    waitForOutput: Bool,
    timeoutSeconds: Double
  )
  case runAppleScript(
    sourceMode: ScriptSourceMode,
    scriptBody: String,
    scriptFilePath: String,
    fileModifiedWarning: Bool,
    arguments: [String],
    timeoutSeconds: Double,
    waitForOutput: Bool
  )
  case runShellScript(
    sourceMode: ScriptSourceMode,
    interpreter: ShellInterpreter,
    scriptBody: String,
    scriptFilePath: String,
    fileModifiedWarning: Bool,
    arguments: [String],
    stdinText: String?,
    timeoutSeconds: Double,
    waitForOutput: Bool
  )
  case simulateKeystroke(
    keyDisplay: String,
    keyCode: Int,
    modifiers: [KeystrokeModifier],
    normalizedShortcut: String,
    targetAppBundleID: String?,
    targetAppName: String?
  )
  case insertText(text: String)
  case builtIn(
    kind: BuiltInActionKind,
    rawContent: String,
    targetName: String,
    defaultDurationMinutes: Int,
    alertLeadMinutes: Int?,
    apiKey: String,
    clientID: String,
    defaultTags: [String]
  )
}

struct PreparedParameterPreview: Equatable, Identifiable, Sendable {
  let id: String
  let label: String
  let value: String

  init(label: String, value: String) {
    self.id = "\(label)=\(value)"
    self.label = label
    self.value = value
  }
}

struct PreparedVoiceCommandAction: Equatable, Sendable {
  var isTrial = false
  var activitySource: String { isTrial ? "试运行" : matchSource.title }
  let sourceCommand: VoiceCommand
  // 试运行允许未保存的草稿，另存预览时的持久化版本用于比较。
  var previewBaseline: VoiceCommand? = nil
  let schedule: ParsedChineseSchedule?
  let scriptStamp: Date?

  let commandID: UUID
  let commandName: String
  let commandSymbol: String
  let actionType: VoiceCommandActionType
  let matchSource: VoiceCommandMatchSource
  let triggerWord: String
  let content: String
  let resolvedParameters: [String: VoiceCommandResolvedParamValue]
  let requiresConfirmation: Bool
  let outputBehavior: VoiceCommandOutputBehavior
  let targetSummary: String
  let previewItems: [PreparedParameterPreview]
  let payload: PreparedActionPayload
  let targetSnapshot: VoiceCommandTargetSnapshot?
}

enum VoiceCommandExecutionStatus: Equatable, Sendable {
  case launched(message: String)
  case completed(message: String, outputText: String?)
  case failed(message: String)
  case unknown(message: String)
}

struct VoiceCommandExecutionResult: Equatable, Sendable {
  let status: VoiceCommandExecutionStatus
  let duration: TimeInterval
  let outputBehavior: VoiceCommandOutputBehavior
  let didCopyOutput: Bool
  let didInsertOutput: Bool
}

protocol VoiceCommandExecuting: Sendable {
  func execute(_ prepared: PreparedVoiceCommandAction) async -> VoiceCommandExecutionResult
}

/// 纯准备阶段：校验目标、渲染变量与参数、生成供预览与确认共享的不可变执行计划。
/// 绝不启动进程、绝不修改剪贴板、绝不发送按键、绝不打开外部目标。
enum VoiceCommandPreparer {
  static func prepare(
    command: VoiceCommand,
    matchSource: VoiceCommandMatchSource,
    triggerWord: String,
    context: VoiceCommandRuntimeContext,
    extractedParameters: [String: String],
    targetSnapshot: VoiceCommandTargetSnapshot?,
    assistedSchedule: ParsedChineseSchedule? = nil
  ) throws -> PreparedVoiceCommandAction {
    guard !command.hasUnknownAction else {
      throw VoiceCommandValidationError.invalidCommandConfig(
        "该指令包含当前版本不支持的动作类型，已阻止执行"
      )
    }

    let resolvedParams = try VoiceCommandParameterValidator.resolveAndValidate(
      parameters: command.parameters,
      context: context,
      extractedValues: extractedParameters
    )

    var previewItems: [PreparedParameterPreview] = []
    if !context.content.isEmpty {
      previewItems.append(PreparedParameterPreview(label: "指令内容", value: context.content))
    }
    for param in command.parameters {
      let key = param.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if let val = resolvedParams[key] {
        previewItems.append(
          PreparedParameterPreview(label: param.displayName, value: val.stringValue))
      }
    }

    var schedule: ParsedChineseSchedule?
    var requiresConfirm = command.confirmationPolicy.requiresConfirmation(matchSource: matchSource)
      || (matchSource == .ai && command.requiresLiteralTrigger)
    let outputBehavior: VoiceCommandOutputBehavior
    let targetSummary: String
    let payload: PreparedActionPayload

    switch command.actionType {
    case .openURL:
      let cfg = command.actionConfig.openURL
      if cfg.requireContent
        && context.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        let hint = cfg.missingContentHint.trimmingCharacters(in: .whitespacesAndNewlines)
        throw VoiceCommandValidationError.missingParameter(
          name: "content",
          message: hint.isEmpty ? "还缺少必填内容" : hint
        )
      }
      let url = try VoiceCommandTemplateRenderer.buildURL(
        template: cfg.urlTemplate,
        context: context,
        parameters: resolvedParams
      )
      outputBehavior = .statusOnly
      let browserLabel =
        cfg.browserName.isEmpty ? (cfg.browserBundleID.isEmpty ? "默认浏览器" : cfg.browserBundleID) : cfg.browserName
      targetSummary = "\(url.absoluteString)"
      if !cfg.browserBundleID.isEmpty {
        previewItems.append(PreparedParameterPreview(label: "打开方式", value: browserLabel))
      }
      payload = .openURL(
        url: url,
        browserBundleID: cfg.browserBundleID.isEmpty ? nil : cfg.browserBundleID,
        browserName: cfg.browserName.isEmpty ? nil : cfg.browserName
      )

    case .openApp:
      let cfg = command.actionConfig.openApp
      guard !cfg.bundleID.isEmpty || !cfg.appPath.isEmpty else {
        throw VoiceCommandValidationError.invalidCommandConfig("未配置要打开的应用")
      }
      outputBehavior = .statusOnly
      targetSummary = cfg.appName.isEmpty ? cfg.bundleID : cfg.appName
      payload = .openApp(bundleID: cfg.bundleID, appName: cfg.appName, appPath: cfg.appPath)

    case .openPath:
      let cfg = command.actionConfig.openPath
      guard !cfg.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw VoiceCommandValidationError.invalidCommandConfig("未配置要打开的文件或文件夹")
      }
      outputBehavior = .statusOnly
      targetSummary = cfg.path
      payload = .openPath(path: cfg.path, displayName: cfg.displayName, isDirectory: cfg.isDirectory)

    case .runShortcut:
      let cfg = command.actionConfig.runShortcut
      guard !cfg.shortcutIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw VoiceCommandValidationError.invalidCommandConfig("请先选择一个本机苹果快捷指令")
      }
      if cfg.requireContent
        && (cfg.inputMode == .content || cfg.inputMode == .template)
        && context.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        throw VoiceCommandValidationError.missingParameter(
          name: "content",
          message: "还缺少要传给快捷指令的内容"
        )
      }
      let inputText: String?
      switch cfg.inputMode {
      case .none:
        inputText = nil
      case .content:
        inputText = context.content
      case .template:
        inputText = VoiceCommandTemplateRenderer.render(
          template: cfg.inputTemplate,
          context: context,
          parameters: resolvedParams,
          omitEmptyLines: cfg.omitEmptyLines
        )
      case .jsonParameters:
        inputText = try VoiceCommandParameterValidator.encodeJSON(
          parameters: command.parameters,
          values: resolvedParams
        )
      }
      if let inputText, !inputText.isEmpty {
        previewItems.append(PreparedParameterPreview(label: "传入内容", value: inputText))
      }
      outputBehavior = cfg.outputBehavior
      targetSummary = cfg.shortcutName.isEmpty ? cfg.shortcutIdentifier : cfg.shortcutName
      payload = .runShortcut(
        identifier: cfg.shortcutIdentifier,
        name: cfg.shortcutName,
        inputText: inputText,
        waitForOutput: cfg.waitForOutput || cfg.outputBehavior != .statusOnly,
        timeoutSeconds: cfg.timeoutSeconds
      )

    case .runAppleScript:
      let cfg = command.actionConfig.runAppleScript
      let (fileChanged, targetName) = try validateScriptSource(
        mode: cfg.sourceMode,
        body: cfg.scriptBody,
        filePath: cfg.scriptFilePath,
        savedModDate: cfg.scriptFileModifiedAt,
        kindLabel: "AppleScript"
      )
      if fileChanged {
        requiresConfirm = true
        previewItems.append(
          PreparedParameterPreview(label: "安全提示", value: "脚本文件在保存后发生过变更，请核对后再执行"))
      }
      let renderedArgs = renderArguments(
        cfg.arguments, context: context, parameters: resolvedParams)
      for (idx, val) in renderedArgs.enumerated() {
        let label =
          cfg.arguments.indices.contains(idx) && !cfg.arguments[idx].label.isEmpty
          ? "参数 \(idx + 1)（\(cfg.arguments[idx].label)）" : "参数 \(idx + 1)"
        previewItems.append(PreparedParameterPreview(label: label, value: val))
      }
      outputBehavior = cfg.outputBehavior
      targetSummary = targetName
      payload = .runAppleScript(
        sourceMode: cfg.sourceMode,
        scriptBody: cfg.scriptBody,
        scriptFilePath: cfg.scriptFilePath,
        fileModifiedWarning: fileChanged,
        arguments: renderedArgs,
        timeoutSeconds: cfg.timeoutSeconds,
        waitForOutput: cfg.waitForOutput || cfg.outputBehavior != .statusOnly
      )

    case .runShellScript:
      let cfg = command.actionConfig.runShellScript
      let (fileChanged, targetName) = try validateScriptSource(
        mode: cfg.sourceMode,
        body: cfg.scriptBody,
        filePath: cfg.scriptFilePath,
        savedModDate: cfg.scriptFileModifiedAt,
        kindLabel: "Shell"
      )
      if fileChanged {
        requiresConfirm = true
        previewItems.append(
          PreparedParameterPreview(label: "安全提示", value: "脚本文件在保存后发生过变更，请核对后再执行"))
      }
      let renderedArgs = renderArguments(
        cfg.arguments, context: context, parameters: resolvedParams)
      for (idx, val) in renderedArgs.enumerated() {
        let label =
          cfg.arguments.indices.contains(idx) && !cfg.arguments[idx].label.isEmpty
          ? "参数 $\(idx + 1)（\(cfg.arguments[idx].label)）" : "参数 $\(idx + 1)"
        previewItems.append(PreparedParameterPreview(label: label, value: val))
      }
      let stdinText: String? =
        cfg.stdinTemplate.isEmpty
        ? nil
        : VoiceCommandTemplateRenderer.render(
          template: cfg.stdinTemplate,
          context: context,
          parameters: resolvedParams
        )
      if let stdinText, !stdinText.isEmpty {
        previewItems.append(PreparedParameterPreview(label: "标准输入", value: stdinText))
      }
      outputBehavior = cfg.outputBehavior
      targetSummary = "\(cfg.interpreter.rawValue) · \(targetName)"
      payload = .runShellScript(
        sourceMode: cfg.sourceMode,
        interpreter: cfg.interpreter,
        scriptBody: cfg.scriptBody,
        scriptFilePath: cfg.scriptFilePath,
        fileModifiedWarning: fileChanged,
        arguments: renderedArgs,
        stdinText: stdinText,
        timeoutSeconds: cfg.timeoutSeconds,
        waitForOutput: cfg.waitForOutput || cfg.outputBehavior != .statusOnly
      )

    case .simulateKeystroke:
      let cfg = command.actionConfig.simulateKeystroke
      guard cfg.keyCode >= 0, !cfg.keyDisplay.isEmpty else {
        throw VoiceCommandValidationError.invalidCommandConfig("未配置要模拟的快捷键")
      }
      outputBehavior = .statusOnly
      let normalized = cfg.normalizedShortcutString
      targetSummary =
        cfg.targetAppName.isEmpty
        ? "发送快捷键 \(normalized)" : "在「\(cfg.targetAppName)」中发送 \(normalized)"
      payload = .simulateKeystroke(
        keyDisplay: cfg.keyDisplay,
        keyCode: cfg.keyCode,
        modifiers: cfg.modifiers,
        normalizedShortcut: normalized,
        targetAppBundleID: cfg.targetAppBundleID.isEmpty ? nil : cfg.targetAppBundleID,
        targetAppName: cfg.targetAppName.isEmpty ? nil : cfg.targetAppName
      )

    case .builtIn:
      let cfg = command.actionConfig.builtIn
      let rawContent = context.content.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawContent.isEmpty, cfg.kind != .saveToGetNote || VoiceCommandMatcher.hasNoteBody(rawContent) else {
        let missingMsg: String
        switch cfg.kind {
        case .addReminder: missingMsg = "请说出要添加的待办内容"
        case .addCalendarEvent: missingMsg = "请说出要安排的行程内容"
        case .saveToGetNote: missingMsg = "请说出要记录到得到大脑的笔记内容"
        }
        throw VoiceCommandValidationError.missingParameter(name: "content", message: missingMsg)
      }
      outputBehavior = .statusOnly
      switch cfg.kind {
      case .addReminder, .addCalendarEvent:
        let parsed = assistedSchedule ?? cfg.parseSchedule(rawContent)
        if let issue = parsed.issue { throw VoxError(issue) }
        schedule = parsed
        let reminder = cfg.kind == .addReminder
        let time = reminder ? (parsed.hasAnyScheduleTime ? ChineseDateTimeParser.formatReminderDate(parsed.startDate) : "")
          : ChineseDateTimeParser.formatCalendarRange(start: parsed.startDate, end: parsed.endDate)
        let repeatLabel = parsed.recurrence.map { " · " + $0.rawValue } ?? ""
        targetSummary = parsed.title + (time.isEmpty ? "" : "（" + time + repeatLabel + "）")
        previewItems.append(.init(label: reminder ? "待办标题" : "日程标题", value: parsed.title))
        if !time.isEmpty { previewItems.append(.init(label: "时间", value: time + repeatLabel)) }
        if !cfg.targetName.isEmpty { previewItems.append(.init(label: "目标", value: cfg.targetName)) }
        if assistedSchedule != nil || parsed.recurrence != nil || (!reminder && !parsed.hasExplicitTime) {
          requiresConfirm = true
        }
        if assistedSchedule != nil { previewItems.append(.init(label: "时间来源", value: "AI 辅助，请核对")) }
      case .saveToGetNote:
        let trimmedKey = cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedClientID = cfg.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, !trimmedClientID.isEmpty else {
          throw VoiceCommandValidationError.missingParameter(
            name: "credentials",
            message: "请先在指令配置中填写得到大脑 API Key 和 X-Client-ID"
          )
        }
        let title = GetNoteService.deriveTitle(from: rawContent)
        targetSummary = "保存笔记：\(title)"
        previewItems.append(PreparedParameterPreview(label: "笔记标题", value: title))
        previewItems.append(PreparedParameterPreview(label: "正文内容", value: rawContent))
        if !cfg.defaultTags.isEmpty {
          previewItems.append(
            PreparedParameterPreview(label: "标签", value: cfg.defaultTags.joined(separator: "、")))
        }
      }
      payload = .builtIn(
        kind: cfg.kind,
        rawContent: rawContent,
        targetName: cfg.targetName,
        defaultDurationMinutes: cfg.defaultDurationMinutes,
        alertLeadMinutes: cfg.alertLeadMinutes,
        apiKey: cfg.apiKey,
        clientID: cfg.clientID,
        defaultTags: cfg.defaultTags
      )

    case .insertText:
      let cfg = command.actionConfig.insertText
      let rendered = VoiceCommandTemplateRenderer.render(
        template: cfg.textTemplate,
        context: context,
        parameters: resolvedParams
      )
      guard !rendered.isEmpty else {
        throw VoiceCommandValidationError.missingParameter(
          name: "text",
          message: "待输入文字为空，已跳过输入"
        )
      }
      outputBehavior = .statusOnly
      targetSummary = rendered.count > 48 ? String(rendered.prefix(48)) + "…" : rendered
      previewItems.append(PreparedParameterPreview(label: "输入内容", value: rendered))
      payload = .insertText(text: rendered)
    }

    return PreparedVoiceCommandAction(
      sourceCommand: command, schedule: schedule, scriptStamp: try command.externalScriptStamp(),
      commandID: command.id,
      commandName: command.name.isEmpty ? command.actionType.title : command.name,
      commandSymbol: command.symbol,
      actionType: command.actionType,
      matchSource: matchSource,
      triggerWord: triggerWord,
      content: context.content,
      resolvedParameters: resolvedParams,
      requiresConfirmation: requiresConfirm,
      outputBehavior: outputBehavior,
      targetSummary: targetSummary,
      previewItems: previewItems,
      payload: payload,
      targetSnapshot: targetSnapshot
    )
  }

  private static func renderArguments(
    _ items: [VoiceCommandArgumentItem],
    context: VoiceCommandRuntimeContext,
    parameters: [String: VoiceCommandResolvedParamValue]
  ) -> [String] {
    items.map { item in
      switch item.kind {
      case .content:
        return context.content
      case .variable:
        return context.value(for: item.variable)
      case .parameter:
        let key = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return parameters[key]?.stringValue ?? ""
      case .fixed:
        return item.value
      case .template:
        return VoiceCommandTemplateRenderer.render(
          template: item.value,
          context: context,
          parameters: parameters
        )
      }
    }
  }

  private static func validateScriptSource(
    mode: ScriptSourceMode,
    body: String,
    filePath: String,
    savedModDate: Date?,
    kindLabel: String
  ) throws -> (fileChanged: Bool, displayName: String) {
    switch mode {
    case .inline:
      guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw VoiceCommandValidationError.invalidCommandConfig("\(kindLabel) 内嵌脚本内容为空")
      }
      return (false, "内嵌 \(kindLabel) 脚本")
    case .file:
      let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw VoiceCommandValidationError.invalidCommandConfig("未选择 \(kindLabel) 脚本文件")
      }
      let fm = FileManager.default
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: trimmed, isDirectory: &isDir), !isDir.boolValue else {
        throw VoiceCommandValidationError.invalidCommandConfig("脚本文件不存在：\(trimmed)")
      }
      var changed = false
      if let savedModDate,
        let attrs = try? fm.attributesOfItem(atPath: trimmed),
        let currentMod = attrs[.modificationDate] as? Date,
        abs(currentMod.timeIntervalSince(savedModDate)) > 1.0
      {
        changed = true
      }
      return (changed, URL(fileURLWithPath: trimmed).lastPathComponent)
    }
  }
}

/// 系统真实动作执行器（完整实现 A1–A8）。
struct SystemVoiceCommandExecutor: VoiceCommandExecuting {
  func execute(_ prepared: PreparedVoiceCommandAction) async -> VoiceCommandExecutionResult {
    let started = Date()
    let outcome = await runPayload(prepared)
    let duration = Date().timeIntervalSince(started)

    executorLogger.info(
      "Voice command executed: action=\(prepared.actionType.rawValue, privacy: .public) duration=\(duration, format: .fixed(precision: 2), privacy: .public)s"
    )

    // 仅在执行成功且返回非空文本时按结果去向处理；错误文本永不自动上屏或覆盖剪贴板。
    switch outcome {
    case .completed(let message, let outputText):
      guard let text = outputText, !text.isEmpty else {
        return VoiceCommandExecutionResult(
          status: .completed(message: message, outputText: nil),
          duration: duration,
          outputBehavior: prepared.outputBehavior,
          didCopyOutput: false,
          didInsertOutput: false
        )
      }
      return await handleOutput(
        text: text,
        commandName: prepared.commandName,
        behavior: prepared.outputBehavior,
        targetSnapshot: prepared.targetSnapshot,
        duration: duration
      )

    default:
      return VoiceCommandExecutionResult(
        status: outcome,
        duration: duration,
        outputBehavior: prepared.outputBehavior,
        didCopyOutput: false,
        didInsertOutput: false
      )
    }
  }

  private func runPayload(_ prepared: PreparedVoiceCommandAction) async
    -> VoiceCommandExecutionStatus
  {
    switch prepared.payload {
    case .openURL(let url, let browserBundleID, let browserName):
      return await executeOpenURL(
        url: url, browserBundleID: browserBundleID, browserName: browserName,
        commandName: prepared.commandName)

    case .openApp(let bundleID, let appName, let appPath):
      return await executeOpenApp(bundleID: bundleID, appName: appName, appPath: appPath)

    case .openPath(let path, let displayName, _):
      return await executeOpenPath(path: path, displayName: displayName)

    case .runShortcut(let identifier, let name, let inputText, let waitForOutput, let timeout):
      let result = await ShortcutsBridge.run(
        identifier: identifier,
        fallbackDisplayName: name,
        inputText: inputText,
        waitForOutput: waitForOutput,
        timeoutSeconds: timeout
      )
      switch result {
      case .completed(let output):
        return .completed(message: "已完成 · \(prepared.commandName)", outputText: output)
      case .failed(let message):
        return .failed(message: message)
      case .timedOut:
        return .unknown(message: "快捷指令运行超时，执行结果未知（不会自动重试）")
      case .cancelled:
        return .unknown(message: "已停止等待快捷指令，已启动的操作可能仍在后台运行")
      }

    case .runAppleScript(
      let sourceMode, let scriptBody, let scriptFilePath, _, let arguments, let timeout,
      let waitForOutput):
      return await executeAppleScript(
        commandName: prepared.commandName,
        sourceMode: sourceMode,
        scriptBody: scriptBody,
        scriptFilePath: scriptFilePath,
        arguments: arguments,
        timeoutSeconds: timeout,
        waitForOutput: waitForOutput
      )

    case .runShellScript(
      let sourceMode, let interpreter, let scriptBody, let scriptFilePath, _, let arguments,
      let stdinText, let timeout, let waitForOutput):
      return await executeShellScript(
        commandName: prepared.commandName,
        sourceMode: sourceMode,
        interpreter: interpreter,
        scriptBody: scriptBody,
        scriptFilePath: scriptFilePath,
        arguments: arguments,
        stdinText: stdinText,
        timeoutSeconds: timeout,
        waitForOutput: waitForOutput
      )

    case .simulateKeystroke(
      let keyDisplay, let keyCode, let modifiers, let normalized, let targetBundleID,
      let targetAppName):
      return await executeSimulateKeystroke(
        keyDisplay: keyDisplay,
        keyCode: keyCode,
        modifiers: modifiers,
        normalizedShortcut: normalized,
        targetAppBundleID: targetBundleID,
        targetAppName: targetAppName,
        snapshot: prepared.targetSnapshot
      )

    case .insertText(let text):
      return await executeInsertText(text: text, snapshot: prepared.targetSnapshot)

    case .builtIn(
      let kind,
      let rawContent,
      let targetName,
      _,
      let alertLeadMinutes,
      let apiKey,
      let clientID,
      let defaultTags
    ):
      do {
        let message: String
        switch kind {
        case .addReminder:
          guard let parsed = prepared.schedule else { throw VoxError("缺少提醒时间信息") }
          message = try await NativeScheduleService.addReminder(
            parsed: parsed,
            listName: targetName
          )
        case .addCalendarEvent:
          guard let parsed = prepared.schedule else { throw VoxError("缺少日程时间信息") }
          message = try await NativeScheduleService.addCalendarEvent(
            parsed: parsed,
            calendarName: targetName,
            alertLeadMinutes: alertLeadMinutes
          )
        case .saveToGetNote:
          try await GetNoteQueue.shared.enqueue(
            commandID: prepared.commandID, content: rawContent, tags: defaultTags, topic: targetName,
            credentials: .init(key: apiKey, client: clientID),
            commandName: prepared.commandName, source: prepared.activitySource,
            isDraftTrial: prepared.isTrial && prepared.previewBaseline != prepared.sourceCommand)
          return .launched(message: "已加入得到大脑保存队列")
        }
        return .completed(message: message, outputText: nil)
      } catch {
        return .failed(message: error.localizedDescription)
      }
    }
  }

  // MARK: - A1. 打开网址

  @MainActor
  private func executeOpenURL(
    url: URL,
    browserBundleID: String?,
    browserName: String?,
    commandName: String
  ) async -> VoiceCommandExecutionStatus {
    let ws = NSWorkspace.shared
    if let browserBundleID, !browserBundleID.isEmpty {
      guard let browserURL = ws.urlForApplication(withBundleIdentifier: browserBundleID) else {
        let name = browserName ?? browserBundleID
        return .failed(message: "找不到指定的浏览器「\(name)」，可能已卸载，请在指令中重新选择")
      }
      let config = NSWorkspace.OpenConfiguration()
      config.activates = true
      do {
        try await ws.open([url], withApplicationAt: browserURL, configuration: config)
        return .launched(message: "已打开 · \(commandName)")
      } catch {
        return .failed(message: "无法通过「\(browserName ?? browserBundleID)」打开网址：\(error.localizedDescription)")
      }
    }

    guard ws.urlForApplication(toOpen: url) != nil else {
      let scheme = url.scheme ?? ""
      return .failed(message: "本机没有可处理「\(scheme)://」协议的应用，请检查链接或安装对应应用")
    }
    if ws.open(url) {
      return .launched(message: "已打开 · \(commandName)")
    }
    return .failed(message: "系统未能打开该网址，请检查网址格式")
  }

  // MARK: - A2. 打开应用

  @MainActor
  private func executeOpenApp(
    bundleID: String,
    appName: String,
    appPath: String
  ) async -> VoiceCommandExecutionStatus {
    let ws = NSWorkspace.shared
    let fm = FileManager.default

    var resolvedURL: URL?
    if !appPath.isEmpty, fm.fileExists(atPath: appPath) {
      let candidate = URL(fileURLWithPath: appPath)
      if bundleID.isEmpty || Bundle(url: candidate)?.bundleIdentifier == bundleID {
        resolvedURL = candidate
      }
    }
    if resolvedURL == nil, !bundleID.isEmpty {
      resolvedURL = ws.urlForApplication(withBundleIdentifier: bundleID)
    }

    guard let appURL = resolvedURL else {
      let label = appName.isEmpty ? bundleID : appName
      return .failed(message: "找不到应用「\(label)」，可能已被移动或卸载，请重新选择")
    }

    let label = appName.isEmpty ? appURL.deletingPathExtension().lastPathComponent : appName
    if !bundleID.isEmpty,
      let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
      !running.isTerminated
    {
      running.unhide()
      if running.activate() {
        // 同时通过 openApplication 唤起主窗口（例如已关闭所有窗口但仍在后台运行的 Finder/Safari）
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try? await ws.openApplication(at: appURL, configuration: config)
        return .launched(message: "已切换到 \(label)")
      }
    }

    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    do {
      _ = try await ws.openApplication(at: appURL, configuration: config)
      return .launched(message: "已打开 \(label)")
    } catch {
      return .failed(message: "无法打开「\(label)」：\(error.localizedDescription)")
    }
  }

  // MARK: - A3. 打开文件或文件夹

  @MainActor
  private func executeOpenPath(
    path: String,
    displayName: String
  ) async -> VoiceCommandExecutionStatus {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
      let label = displayName.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : displayName
      return .failed(message: "找不到「\(label)」，文件可能已移动、删除或外接卷未挂载")
    }
    guard fm.isReadableFile(atPath: path) else {
      return .failed(message: "没有读取该路径的权限，请检查系统隐私与文件访问权限")
    }

    let url = URL(fileURLWithPath: path, isDirectory: isDir.boolValue)
    let label = displayName.isEmpty ? url.lastPathComponent : displayName
    if NSWorkspace.shared.open(url) {
      return .launched(message: isDir.boolValue ? "已在访达打开 \(label)" : "已打开 \(label)")
    }
    return .failed(message: "系统未能打开「\(label)」，请检查默认打开方式或权限")
  }

  // MARK: - A5. 运行 AppleScript

  private func executeAppleScript(
    commandName: String,
    sourceMode: ScriptSourceMode,
    scriptBody: String,
    scriptFilePath: String,
    arguments: [String],
    timeoutSeconds: Double,
    waitForOutput: Bool
  ) async -> VoiceCommandExecutionStatus {
    let fm = FileManager.default
    let sessionDir = fm.temporaryDirectory.appendingPathComponent(
      "voxkey-as-\(UUID().uuidString)", isDirectory: true)
    var cleanupDir = false
    defer {
      if cleanupDir {
        try? fm.removeItem(at: sessionDir)
      }
    }

    let scriptPath: String
    switch sourceMode {
    case .inline:
      do {
        try fm.createDirectory(
          at: sessionDir, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        cleanupDir = true
        let fileURL = sessionDir.appendingPathComponent("script.applescript")
        try Data(scriptBody.utf8).write(to: fileURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        scriptPath = fileURL.path
      } catch {
        return .failed(message: "无法准备 AppleScript 临时文件：\(error.localizedDescription)")
      }
    case .file:
      guard fm.fileExists(atPath: scriptFilePath) else {
        return .failed(message: "找不到 AppleScript 文件：\(scriptFilePath)")
      }
      scriptPath = scriptFilePath
    }

    // 代码与数据严格分离：脚本路径在前，所有动态参数作为独立 argv 传给 on run argv。
    var procArgs = [scriptPath]
    procArgs.append(contentsOf: arguments)

    let outcome = await SubprocessRunner.run(
      executablePath: "/usr/bin/osascript",
      arguments: procArgs,
      timeoutSeconds: timeoutSeconds
    )

    switch outcome {
    case .cancelled:
      return .unknown(message: "已取消等待 AppleScript，已触发的操作可能无法撤销")
    case .timedOut:
      return .unknown(message: "AppleScript 执行超时，结果未知（不会自动重试）")
    case .launchFailed(let msg):
      return .failed(message: msg)
    case .exited(let exitCode, let stdout, let stderr, _):
      if exitCode != 0 {
        return .failed(message: Self.friendlyAppleScriptError(stderr: stderr, exitCode: exitCode))
      }
      let out = waitForOutput ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
      return .completed(message: "已完成 · \(commandName)", outputText: out.isEmpty ? nil : out)
    }
  }

  private static func friendlyAppleScriptError(stderr: String, exitCode: Int32) -> String {
    let cleaned = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = cleaned.lowercased()
    if cleaned.contains("-1743") || lower.contains("not authorized to send apple events")
      || lower.contains("not permitted to send apple events")
    {
      return "没有控制目标应用的自动化权限（-1743），请前往系统设置 → 隐私与安全性 → 自动化中允许 VoxKey"
    }
    if cleaned.contains("-2741") || lower.contains("syntax error") {
      return "AppleScript 存在语法错误：\(cleaned)"
    }
    if cleaned.contains("-128") || lower.contains("user canceled") {
      return "AppleScript 执行已被取消"
    }
    if cleaned.isEmpty {
      return "AppleScript 执行失败（退出码 \(exitCode)）"
    }
    return "AppleScript 执行失败：\(cleaned)"
  }

  // MARK: - A6. 运行 Shell 脚本

  private func executeShellScript(
    commandName: String,
    sourceMode: ScriptSourceMode,
    interpreter: ShellInterpreter,
    scriptBody: String,
    scriptFilePath: String,
    arguments: [String],
    stdinText: String?,
    timeoutSeconds: Double,
    waitForOutput: Bool
  ) async -> VoiceCommandExecutionStatus {
    let fm = FileManager.default
    let sessionDir = fm.temporaryDirectory.appendingPathComponent(
      "voxkey-sh-\(UUID().uuidString)", isDirectory: true)
    var cleanupDir = false
    defer {
      if cleanupDir {
        try? fm.removeItem(at: sessionDir)
      }
    }

    let scriptPath: String
    switch sourceMode {
    case .inline:
      do {
        try fm.createDirectory(
          at: sessionDir, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        cleanupDir = true
        let fileURL = sessionDir.appendingPathComponent("script.sh")
        try Data(scriptBody.utf8).write(to: fileURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        scriptPath = fileURL.path
      } catch {
        return .failed(message: "无法准备 Shell 临时脚本：\(error.localizedDescription)")
      }
    case .file:
      guard fm.fileExists(atPath: scriptFilePath) else {
        return .failed(message: "找不到 Shell 脚本文件：\(scriptFilePath)")
      }
      scriptPath = scriptFilePath
    }

    // 严格分离脚本与数据：解释器执行脚本文件，动态参数通过 $1, $2 ... 或 stdin 传递。
    var procArgs = [scriptPath]
    procArgs.append(contentsOf: arguments)

    let outcome = await SubprocessRunner.run(
      executablePath: interpreter.executablePath,
      arguments: procArgs,
      stdinText: stdinText,
      timeoutSeconds: timeoutSeconds
    )

    switch outcome {
    case .cancelled:
      return .unknown(message: "已取消等待 Shell 脚本，已执行的外部操作可能无法撤销")
    case .timedOut:
      return .unknown(message: "Shell 脚本执行超时，结果未知（不会自动重试）")
    case .launchFailed(let msg):
      return .failed(message: msg)
    case .exited(let exitCode, let stdout, let stderr, let truncated):
      if exitCode != 0 {
        let errText = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if errText.isEmpty {
          return .failed(message: "Shell 脚本执行失败（退出码 \(exitCode)）")
        }
        let preview = errText.count > 240 ? String(errText.prefix(240)) + "…" : errText
        return .failed(message: "Shell 脚本退出码 \(exitCode)：\(preview)")
      }
      var out = waitForOutput ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
      if truncated && !out.isEmpty {
        out += "\n…（输出过长，已截断）"
      }
      return .completed(message: "已完成 · \(commandName)", outputText: out.isEmpty ? nil : out)
    }
  }

  // MARK: - A7. 模拟快捷键

  @MainActor
  private func executeSimulateKeystroke(
    keyDisplay: String,
    keyCode: Int,
    modifiers: [KeystrokeModifier],
    normalizedShortcut: String,
    targetAppBundleID: String?,
    targetAppName: String?,
    snapshot: VoiceCommandTargetSnapshot?
  ) async -> VoiceCommandExecutionStatus {
    guard AXIsProcessTrusted() else {
      return .failed(message: "模拟快捷键需要在系统设置 → 隐私与安全性 → 辅助功能中授权 VoxKey")
    }
    guard !IsSecureEventInputEnabled() else {
      return .failed(message: "当前处于安全输入状态（如密码框），已停止模拟快捷键")
    }

    // 防循环递归：拒绝与 VoxKey 自身任何快捷键相同的组合
    if !normalizedShortcut.isEmpty,
      HotKeys.shared.allRegisteredShortcutStrings.contains(normalizedShortcut)
    {
      return .failed(message: "快捷键「\(normalizedShortcut)」与 VoxKey 自身快捷键冲突，为避免循环触发已阻止执行")
    }

    // 焦点与窗口校验：如果限定了目标应用或原窗口已切换，绝不向错误窗口发键
    let front = NSWorkspace.shared.frontmostApplication
    guard let front, front.processIdentifier != getpid() else {
      return .failed(message: "当前没有可接收快捷键的外部应用窗口")
    }
    if let targetAppBundleID, !targetAppBundleID.isEmpty,
      front.bundleIdentifier != targetAppBundleID
    {
      let label = targetAppName ?? targetAppBundleID
      return .failed(message: "当前前台应用不是「\(label)」，已停止发送快捷键")
    }
    if let snapshot, !snapshot.isStillFrontmostAndSafe() {
      return .failed(message: "目标窗口已切换或进入安全输入状态，已停止发送快捷键")
    }

    // 等待实体修饰键释放（最多 600ms），防止物理按键与合成按键叠加产生错乱快捷键
    await waitForPhysicalModifiersRelease(timeout: .milliseconds(600))
    guard !Task.isCancelled else {
      return .unknown(message: "已取消模拟快捷键")
    }
    if let snapshot, !snapshot.isStillFrontmostAndSafe() {
      return .failed(message: "等待按键释放期间窗口已切换，已停止发送快捷键")
    }

    var cgFlags: CGEventFlags = []
    var modKeyCodes: [CGKeyCode] = []
    for mod in modifiers {
      switch mod {
      case .command:
        cgFlags.insert(.maskCommand)
        modKeyCodes.append(CGKeyCode(kVK_Command))
      case .option:
        cgFlags.insert(.maskAlternate)
        modKeyCodes.append(CGKeyCode(kVK_Option))
      case .control:
        cgFlags.insert(.maskControl)
        modKeyCodes.append(CGKeyCode(kVK_Control))
      case .shift:
        cgFlags.insert(.maskShift)
        modKeyCodes.append(CGKeyCode(kVK_Shift))
      }
    }

    guard let source = CGEventSource(stateID: .privateState),
      let keyDown = CGEvent(
        keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
      let keyUp = CGEvent(
        keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false)
    else {
      return .failed(message: "无法创建系统键盘事件")
    }

    var runningFlags: CGEventFlags = []
    for modCode in modKeyCodes {
      if let flag = Self.flag(forModifierKeyCode: modCode) {
        runningFlags.insert(flag)
      }
      if let modDown = CGEvent(keyboardEventSource: source, virtualKey: modCode, keyDown: true) {
        modDown.flags = runningFlags
        modDown.setIntegerValueField(
          .eventSourceUserData, value: ContextCapture.syntheticEventUserData)
        modDown.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(8))
      }
    }

    keyDown.flags = cgFlags
    keyUp.flags = cgFlags
    keyDown.setIntegerValueField(.eventSourceUserData, value: ContextCapture.syntheticEventUserData)
    keyUp.setIntegerValueField(.eventSourceUserData, value: ContextCapture.syntheticEventUserData)
    keyDown.post(tap: .cghidEventTap)
    try? await Task.sleep(for: .milliseconds(10))
    keyUp.post(tap: .cghidEventTap)
    try? await Task.sleep(for: .milliseconds(8))

    for modCode in modKeyCodes.reversed() {
      if let flag = Self.flag(forModifierKeyCode: modCode) {
        runningFlags.remove(flag)
      }
      if let modUp = CGEvent(keyboardEventSource: source, virtualKey: modCode, keyDown: false) {
        modUp.flags = runningFlags
        modUp.setIntegerValueField(
          .eventSourceUserData, value: ContextCapture.syntheticEventUserData)
        modUp.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(6))
      }
    }

    return .launched(message: "已发送快捷键 \(normalizedShortcut.isEmpty ? keyDisplay : normalizedShortcut)")
  }

  private static func flag(forModifierKeyCode code: CGKeyCode) -> CGEventFlags? {
    switch Int(code) {
    case kVK_Command: return .maskCommand
    case kVK_Option: return .maskAlternate
    case kVK_Control: return .maskControl
    case kVK_Shift: return .maskShift
    default: return nil
    }
  }

  @MainActor
  private func waitForPhysicalModifiersRelease(timeout: Duration) async {
    let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if NSEvent.modifierFlags.intersection(relevant).isEmpty {
        return
      }
      if Task.isCancelled { return }
      try? await Task.sleep(for: .milliseconds(25))
    }
  }

  // MARK: - A8. 输入文字

  @MainActor
  private func executeInsertText(
    text: String,
    snapshot: VoiceCommandTargetSnapshot?
  ) async -> VoiceCommandExecutionStatus {
    guard !IsSecureEventInputEnabled() else {
      return .failed(message: "当前处于密码框或安全输入状态，已暂停输入文字")
    }
    if let snapshot, !snapshot.isStillFrontmostAndSafe() {
      return .completed(
        message: "目标窗口已切换，未自动写入（可手动复制）",
        outputText: text
      )
    }

    let destination = Destination()
    guard destination.pid > 0, destination.pid != getpid(), !destination.secure else {
      return .completed(
        message: "当前没有可安全写入的输入框（可手动复制）",
        outputText: text
      )
    }

    // 严格保留文本原样，不走润色、不自动发送、不触发自动学词。
    let outcome = await destination.insert(text)
    switch outcome {
    case .inserted:
      return .completed(message: "已输入文字", outputText: nil)
    case .unconfirmed, .unavailable:
      return .completed(
        message: "未能自动写入当前输入框，可点击复制后 ⌘V 粘贴",
        outputText: text
      )
    }
  }

  // MARK: - 返回值去向处理（A4/A5/A6）

  @MainActor
  private func handleOutput(
    text: String,
    commandName: String,
    behavior: VoiceCommandOutputBehavior,
    targetSnapshot: VoiceCommandTargetSnapshot?,
    duration: TimeInterval
  ) async -> VoiceCommandExecutionResult {
    switch behavior {
    case .statusOnly:
      return VoiceCommandExecutionResult(
        status: .completed(message: "已完成 · \(commandName)", outputText: nil),
        duration: duration,
        outputBehavior: behavior,
        didCopyOutput: false,
        didInsertOutput: false
      )

    case .showInHUD:
      return VoiceCommandExecutionResult(
        status: .completed(message: "已完成 · \(commandName)", outputText: text),
        duration: duration,
        outputBehavior: behavior,
        didCopyOutput: false,
        didInsertOutput: false
      )

    case .copyToClipboard:
      let pb = NSPasteboard.general
      pb.clearContents()
      let copied = pb.setString(text, forType: .string)
      return VoiceCommandExecutionResult(
        status: .completed(
          message: copied ? "已完成并复制结果 · \(commandName)" : "已完成 · \(commandName)",
          outputText: copied ? nil : text
        ),
        duration: duration,
        outputBehavior: behavior,
        didCopyOutput: copied,
        didInsertOutput: false
      )

    case .insertAtCursor:
      // 上屏前重新检查目标窗口和安全输入状态，切窗或密码框绝不写入。
      if let targetSnapshot, !targetSnapshot.isStillFrontmostAndSafe() {
        return VoiceCommandExecutionResult(
          status: .completed(
            message: "目标窗口已切换，未将结果写入新窗口（可点击复制）",
            outputText: text
          ),
          duration: duration,
          outputBehavior: .showInHUD,
          didCopyOutput: false,
          didInsertOutput: false
        )
      }
      let dest = Destination()
      if dest.pid > 0, dest.pid != getpid(), !dest.secure, !IsSecureEventInputEnabled() {
        let outcome = await dest.insert(text)
        if outcome == .inserted {
          return VoiceCommandExecutionResult(
            status: .completed(message: "已将结果输入到原位置", outputText: nil),
            duration: duration,
            outputBehavior: behavior,
            didCopyOutput: false,
            didInsertOutput: true
          )
        }
      }
      return VoiceCommandExecutionResult(
        status: .completed(
          message: "未能写入原位置，结果已展示（可点击复制）",
          outputText: text
        ),
        duration: duration,
        outputBehavior: .showInHUD,
        didCopyOutput: false,
        didInsertOutput: false
      )
    }
  }
}

extension VoiceCommand {
  func externalScriptStamp() throws -> Date? {
    let path: String
    switch actionType {
    case .runAppleScript where actionConfig.runAppleScript.sourceMode == .file:
      path = actionConfig.runAppleScript.scriptFilePath
    case .runShellScript where actionConfig.runShellScript.sourceMode == .file:
      path = actionConfig.runShellScript.scriptFilePath
    default: return nil
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: path.trimmingCharacters(in: .whitespacesAndNewlines))
    guard let date = attrs[.modificationDate] as? Date else { throw VoxError("无法核对脚本文件") }
    return date
  }
}

extension BuiltInActionConfig {
  func parseSchedule(_ content: String) -> ParsedChineseSchedule {
    kind == .addReminder ? ChineseDateTimeParser.parseReminder(content)
      : ChineseDateTimeParser.parseCalendarEvent(content, defaultDurationMinutes: defaultDurationMinutes)
  }
}
