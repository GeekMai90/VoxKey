import Foundation

public let voiceCommandSchemaVersion = 2

public enum VoiceCommandActionType: String, CaseIterable, Codable, Identifiable, Sendable {
  case builtIn
  case openURL
  case openApp
  case openPath
  case runShortcut
  case runAppleScript
  case runShellScript
  case simulateKeystroke
  case insertText

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .builtIn: "内置功能"
    case .openURL: "打开网址"
    case .openApp: "打开应用"
    case .openPath: "打开文件或文件夹"
    case .runShortcut: "运行苹果快捷指令"
    case .runAppleScript: "运行 AppleScript"
    case .runShellScript: "运行 Shell 脚本"
    case .simulateKeystroke: "模拟快捷键"
    case .insertText: "输入文字"
    }
  }

  public var shortTitle: String {
    switch self {
    case .builtIn: "内置"
    case .openURL: "网址"
    case .openApp: "应用"
    case .openPath: "文件"
    case .runShortcut: "快捷指令"
    case .runAppleScript: "AppleScript"
    case .runShellScript: "Shell"
    case .simulateKeystroke: "快捷键"
    case .insertText: "输入文字"
    }
  }

  public var symbol: String {
    switch self {
    case .builtIn: "sparkles.rectangle.stack"
    case .openURL: "globe"
    case .openApp: "app.badge"
    case .openPath: "folder"
    case .runShortcut: "square.stack.3d.up"
    case .runAppleScript: "applescript"
    case .runShellScript: "terminal"
    case .simulateKeystroke: "keyboard"
    case .insertText: "text.cursor"
    }
  }

  public var defaultMatchMode: VoiceCommandMatchMode {
    switch self {
    case .builtIn, .openURL, .runShortcut, .runAppleScript, .runShellScript, .insertText:
      return .prefix
    case .openApp, .openPath, .simulateKeystroke:
      return .exact
    }
  }

  public var supportsOutputBehavior: Bool {
    switch self {
    case .runShortcut, .runAppleScript, .runShellScript: true
    case .builtIn, .openURL, .openApp, .openPath, .simulateKeystroke, .insertText: false
    }
  }

  public var supportsStructuredParameters: Bool {
    switch self {
    case .openURL, .runShortcut, .runAppleScript, .runShellScript, .insertText: true
    case .builtIn, .openApp, .openPath, .simulateKeystroke: false
    }
  }

  /// 按设计文档第 1.4 节返回各类动作的默认确认策略。
  public func defaultConfirmationPolicy(isURLScheme: Bool = false) -> VoiceCommandConfirmationPolicy
  {
    switch self {
    case .builtIn:
      return .aiOnly
    case .openURL:
      return isURLScheme ? .aiOnly : .never
    case .openApp, .openPath:
      return .never
    case .insertText, .simulateKeystroke:
      return .aiOnly
    case .runShortcut, .runAppleScript, .runShellScript:
      return .always
    }
  }
}

public enum VoiceCommandConfirmationPolicy: String, CaseIterable, Codable, Identifiable, Sendable {
  case never
  case aiOnly
  case always

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .never: "无需确认，直接执行"
    case .aiOnly: "仅 AI 智能匹配时确认"
    case .always: "每次执行前确认"
    }
  }

  public var shortTitle: String {
    switch self {
    case .never: "直接执行"
    case .aiOnly: "AI 匹配时确认"
    case .always: "每次确认"
    }
  }

  /// 第 1.4 节约定：本地触发词选中指令、仅用 AI 提参时，仍视为 `.local` 命中。
  public func requiresConfirmation(matchSource: VoiceCommandMatchSource) -> Bool {
    switch self {
    case .never: false
    case .aiOnly: matchSource == .ai
    case .always: true
    }
  }
}

public enum VoiceCommandMatchMode: String, CaseIterable, Codable, Identifiable, Sendable {
  case prefix
  case exact

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .prefix: "前缀匹配（可带指令内容）"
    case .exact: "整句匹配（仅触发词本身）"
    }
  }

  public var shortTitle: String {
    switch self {
    case .prefix: "前缀"
    case .exact: "整句"
    }
  }
}

public enum VoiceCommandMatchSource: String, Codable, Equatable, Sendable {
  case local
  case ai

  public var title: String {
    switch self {
    case .local: "本地规则匹配"
    case .ai: "AI 智能匹配"
    }
  }
}

public enum VoiceCommandOutputBehavior: String, CaseIterable, Codable, Identifiable, Sendable {
  case statusOnly
  case showInHUD
  case copyToClipboard
  case insertAtCursor

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .statusOnly: "仅提示状态"
    case .showInHUD: "浮窗展示"
    case .copyToClipboard: "复制到剪贴板"
    case .insertAtCursor: "输入到原位置"
    }
  }
}

public enum VoiceCommandVariable: String, CaseIterable, Codable, Identifiable, Sendable {
  case transcript
  case triggerWord
  case content
  case selectedText
  case clipboard
  case appName
  case windowTitle
  case browserURL
  case currentDate
  case currentTime

  public var id: String { rawValue }

  public var tokenKey: String {
    switch self {
    case .transcript: "transcript"
    case .triggerWord: "trigger_word"
    case .content: "content"
    case .selectedText: "selected_text"
    case .clipboard: "clipboard"
    case .appName: "app_name"
    case .windowTitle: "window_title"
    case .browserURL: "browser_url"
    case .currentDate: "current_date"
    case .currentTime: "current_time"
    }
  }

  public var displayTitle: String {
    switch self {
    case .transcript: "完整转写"
    case .triggerWord: "命中触发词"
    case .content: "指令内容"
    case .selectedText: "选中文字"
    case .clipboard: "剪贴板"
    case .appName: "当前应用"
    case .windowTitle: "窗口标题"
    case .browserURL: "当前网址"
    case .currentDate: "当前日期"
    case .currentTime: "当前时间"
    }
  }

  public var placeholder: String {
    "{{\(tokenKey)}}"
  }

  public var chineseAlias: String {
    "{\(displayTitle)}"
  }

  public var requiresDynamicContext: Bool {
    switch self {
    case .selectedText, .clipboard, .appName, .windowTitle, .browserURL: true
    case .transcript, .triggerWord, .content, .currentDate, .currentTime: false
    }
  }

  public static func fromToken(_ raw: String) -> VoiceCommandVariable? {
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for item in Self.allCases {
      if item.tokenKey == key || item.displayTitle == key || item.rawValue == key {
        return item
      }
    }
    if key == "剪贴板文本" { return .clipboard }
    if key == "浏览器网址" { return .browserURL }
    return nil
  }
}

public enum VoiceCommandParameterType: String, CaseIterable, Codable, Identifiable, Sendable {
  case text
  case integer
  case number
  case boolean

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .text: "文本"
    case .integer: "整数"
    case .number: "小数"
    case .boolean: "布尔值"
    }
  }
}

public enum VoiceCommandParameterSource: String, CaseIterable, Codable, Identifiable, Sendable {
  case content
  case variable
  case fixed
  case aiExtract

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .content: "指令内容"
    case .variable: "动态变量"
    case .fixed: "固定值"
    case .aiExtract: "AI 提取"
    }
  }
}

public struct VoiceCommandParameter: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var name: String
  public var label: String
  public var description: String
  public var type: VoiceCommandParameterType
  public var required: Bool
  public var source: VoiceCommandParameterSource
  public var fixedValue: String
  public var variable: VoiceCommandVariable
  public var minValue: Double?
  public var maxValue: Double?
  public var defaultValue: String

  enum CodingKeys: String, CodingKey {
    case id, name, label, description, type, required, source
    case fixedValue, variable, minValue, maxValue, defaultValue
  }

  public init(
    id: UUID = UUID(),
    name: String = "",
    label: String = "",
    description: String = "",
    type: VoiceCommandParameterType = .text,
    required: Bool = true,
    source: VoiceCommandParameterSource = .aiExtract,
    fixedValue: String = "",
    variable: VoiceCommandVariable = .content,
    minValue: Double? = nil,
    maxValue: Double? = nil,
    defaultValue: String = ""
  ) {
    self.id = id
    self.name = name
    self.label = label
    self.description = description
    self.type = type
    self.required = required
    self.source = source
    self.fixedValue = fixedValue
    self.variable = variable
    self.minValue = minValue
    self.maxValue = maxValue
    self.defaultValue = defaultValue
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
    description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    type = try c.decodeIfPresent(VoiceCommandParameterType.self, forKey: .type) ?? .text
    required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? true
    source = try c.decodeIfPresent(VoiceCommandParameterSource.self, forKey: .source) ?? .aiExtract
    fixedValue = try c.decodeIfPresent(String.self, forKey: .fixedValue) ?? ""
    variable = try c.decodeIfPresent(VoiceCommandVariable.self, forKey: .variable) ?? .content
    minValue = try c.decodeIfPresent(Double.self, forKey: .minValue)
    maxValue = try c.decodeIfPresent(Double.self, forKey: .maxValue)
    defaultValue = try c.decodeIfPresent(String.self, forKey: .defaultValue) ?? ""
  }

  public var displayName: String {
    let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedLabel.isEmpty { return trimmedLabel }
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmedName.isEmpty ? "未命名参数" : trimmedName
  }

  public var placeholder: String {
    "{{param:\(name.trimmingCharacters(in: .whitespacesAndNewlines))}}"
  }
}

public enum ShortcutInputMode: String, CaseIterable, Codable, Identifiable, Sendable {
  case none
  case content
  case template
  case jsonParameters

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .none: "无输入"
    case .content: "单段文本（指令内容）"
    case .template: "文本模板"
    case .jsonParameters: "多字段 JSON"
    }
  }
}

public enum ScriptSourceMode: String, CaseIterable, Codable, Identifiable, Sendable {
  case inline
  case file

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .inline: "直接编写脚本"
    case .file: "使用已有脚本文件"
    }
  }
}

public enum ShellInterpreter: String, CaseIterable, Codable, Identifiable, Sendable {
  case zsh
  case bash

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .zsh: "zsh (/bin/zsh)"
    case .bash: "bash (/bin/bash)"
    }
  }

  public var executablePath: String {
    switch self {
    case .zsh: "/bin/zsh"
    case .bash: "/bin/bash"
    }
  }
}

public enum VoiceCommandArgumentKind: String, CaseIterable, Codable, Identifiable, Sendable {
  case content
  case variable
  case parameter
  case fixed
  case template

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .content: "指令内容"
    case .variable: "动态变量"
    case .parameter: "结构化参数"
    case .fixed: "固定文本"
    case .template: "文本模板"
    }
  }
}

public struct VoiceCommandArgumentItem: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var label: String
  public var kind: VoiceCommandArgumentKind
  public var value: String
  public var variable: VoiceCommandVariable

  enum CodingKeys: String, CodingKey {
    case id, label, kind, value, variable
  }

  public init(
    id: UUID = UUID(),
    label: String = "",
    kind: VoiceCommandArgumentKind = .content,
    value: String = "",
    variable: VoiceCommandVariable = .content
  ) {
    self.id = id
    self.label = label
    self.kind = kind
    self.value = value
    self.variable = variable
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
    kind = try c.decodeIfPresent(VoiceCommandArgumentKind.self, forKey: .kind) ?? .content
    value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
    variable = try c.decodeIfPresent(VoiceCommandVariable.self, forKey: .variable) ?? .content
  }
}

public enum KeystrokeModifier: String, CaseIterable, Codable, Hashable, Sendable {
  case control
  case option
  case shift
  case command

  public var symbol: String {
    switch self {
    case .control: "⌃"
    case .option: "⌥"
    case .shift: "⇧"
    case .command: "⌘"
    }
  }
}

// MARK: - Action Configs

public struct OpenURLConfig: Codable, Equatable, Sendable {
  public var urlTemplate: String
  public var browserBundleID: String
  public var browserName: String
  public var requireContent: Bool
  public var missingContentHint: String

  enum CodingKeys: String, CodingKey {
    case urlTemplate, browserBundleID, browserName, requireContent, missingContentHint
  }

  public init(
    urlTemplate: String = "",
    browserBundleID: String = "",
    browserName: String = "",
    requireContent: Bool = false,
    missingContentHint: String = "还缺少搜索内容"
  ) {
    self.urlTemplate = urlTemplate
    self.browserBundleID = browserBundleID
    self.browserName = browserName
    self.requireContent = requireContent
    self.missingContentHint = missingContentHint
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    urlTemplate = try c.decodeIfPresent(String.self, forKey: .urlTemplate) ?? ""
    browserBundleID = try c.decodeIfPresent(String.self, forKey: .browserBundleID) ?? ""
    browserName = try c.decodeIfPresent(String.self, forKey: .browserName) ?? ""
    requireContent = try c.decodeIfPresent(Bool.self, forKey: .requireContent) ?? false
    missingContentHint =
      try c.decodeIfPresent(String.self, forKey: .missingContentHint) ?? "还缺少搜索内容"
  }

  public var extractedScheme: String? {
    let trimmed = urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let colonRange = trimmed.range(of: ":") else { return nil }
    let candidate = String(trimmed[..<colonRange.lowerBound]).lowercased()
    guard !candidate.isEmpty,
      !candidate.contains("{"),
      !candidate.contains("}"),
      let first = candidate.unicodeScalars.first,
      CharacterSet.letters.contains(first),
      candidate.unicodeScalars.allSatisfy({
        CharacterSet.alphanumerics.contains($0) || $0 == "+" || $0 == "-" || $0 == "."
      })
    else { return nil }
    return candidate
  }

  public var isURLScheme: Bool {
    guard let scheme = extractedScheme else { return false }
    return scheme != "http" && scheme != "https"
  }
}

public struct OpenAppConfig: Codable, Equatable, Sendable {
  public var bundleID: String
  public var appName: String
  public var appPath: String

  enum CodingKeys: String, CodingKey {
    case bundleID, appName, appPath
  }

  public init(bundleID: String = "", appName: String = "", appPath: String = "") {
    self.bundleID = bundleID
    self.appName = appName
    self.appPath = appPath
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID) ?? ""
    appName = try c.decodeIfPresent(String.self, forKey: .appName) ?? ""
    appPath = try c.decodeIfPresent(String.self, forKey: .appPath) ?? ""
  }
}

public struct OpenPathConfig: Codable, Equatable, Sendable {
  public var path: String
  public var displayName: String
  public var isDirectory: Bool

  enum CodingKeys: String, CodingKey {
    case path, displayName, isDirectory
  }

  public init(path: String = "", displayName: String = "", isDirectory: Bool = false) {
    self.path = path
    self.displayName = displayName
    self.isDirectory = isDirectory
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
    displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
    isDirectory = try c.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
  }
}

public struct RunShortcutConfig: Codable, Equatable, Sendable {
  public var shortcutIdentifier: String
  public var shortcutName: String
  public var folderName: String
  public var inputMode: ShortcutInputMode
  public var inputTemplate: String
  public var omitEmptyLines: Bool
  public var requireContent: Bool
  public var timeoutSeconds: Double
  public var waitForOutput: Bool
  public var outputBehavior: VoiceCommandOutputBehavior

  enum CodingKeys: String, CodingKey {
    case shortcutIdentifier, shortcutName, folderName
    case inputMode, inputTemplate, omitEmptyLines, requireContent
    case timeoutSeconds, waitForOutput, outputBehavior
  }

  public init(
    shortcutIdentifier: String = "",
    shortcutName: String = "",
    folderName: String = "",
    inputMode: ShortcutInputMode = .none,
    inputTemplate: String = "{{content}}",
    omitEmptyLines: Bool = true,
    requireContent: Bool = false,
    timeoutSeconds: Double = 30,
    waitForOutput: Bool = true,
    outputBehavior: VoiceCommandOutputBehavior = .showInHUD
  ) {
    self.shortcutIdentifier = shortcutIdentifier
    self.shortcutName = shortcutName
    self.folderName = folderName
    self.inputMode = inputMode
    self.inputTemplate = inputTemplate
    self.omitEmptyLines = omitEmptyLines
    self.requireContent = requireContent
    self.timeoutSeconds = timeoutSeconds
    self.waitForOutput = waitForOutput
    self.outputBehavior = outputBehavior
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    shortcutIdentifier = try c.decodeIfPresent(String.self, forKey: .shortcutIdentifier) ?? ""
    shortcutName = try c.decodeIfPresent(String.self, forKey: .shortcutName) ?? ""
    folderName = try c.decodeIfPresent(String.self, forKey: .folderName) ?? ""
    inputMode = try c.decodeIfPresent(ShortcutInputMode.self, forKey: .inputMode) ?? .none
    inputTemplate = try c.decodeIfPresent(String.self, forKey: .inputTemplate) ?? "{{content}}"
    omitEmptyLines = try c.decodeIfPresent(Bool.self, forKey: .omitEmptyLines) ?? true
    requireContent = try c.decodeIfPresent(Bool.self, forKey: .requireContent) ?? false
    timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? 30
    waitForOutput = try c.decodeIfPresent(Bool.self, forKey: .waitForOutput) ?? true
    outputBehavior =
      try c.decodeIfPresent(VoiceCommandOutputBehavior.self, forKey: .outputBehavior) ?? .showInHUD
  }
}

public struct RunAppleScriptConfig: Codable, Equatable, Sendable {
  public var sourceMode: ScriptSourceMode
  public var scriptBody: String
  public var scriptFilePath: String
  public var scriptFileModifiedAt: Date?
  public var arguments: [VoiceCommandArgumentItem]
  public var timeoutSeconds: Double
  public var waitForOutput: Bool
  public var outputBehavior: VoiceCommandOutputBehavior

  enum CodingKeys: String, CodingKey {
    case sourceMode, scriptBody, scriptFilePath, scriptFileModifiedAt
    case arguments, timeoutSeconds, waitForOutput, outputBehavior
  }

  public init(
    sourceMode: ScriptSourceMode = .inline,
    scriptBody: String = "on run argv\n  -- 在此处编写 AppleScript\n  return item 1 of argv\nend run",
    scriptFilePath: String = "",
    scriptFileModifiedAt: Date? = nil,
    arguments: [VoiceCommandArgumentItem] = [],
    timeoutSeconds: Double = 20,
    waitForOutput: Bool = true,
    outputBehavior: VoiceCommandOutputBehavior = .statusOnly
  ) {
    self.sourceMode = sourceMode
    self.scriptBody = scriptBody
    self.scriptFilePath = scriptFilePath
    self.scriptFileModifiedAt = scriptFileModifiedAt
    self.arguments = arguments
    self.timeoutSeconds = timeoutSeconds
    self.waitForOutput = waitForOutput
    self.outputBehavior = outputBehavior
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    sourceMode = try c.decodeIfPresent(ScriptSourceMode.self, forKey: .sourceMode) ?? .inline
    scriptBody = try c.decodeIfPresent(String.self, forKey: .scriptBody) ?? ""
    scriptFilePath = try c.decodeIfPresent(String.self, forKey: .scriptFilePath) ?? ""
    scriptFileModifiedAt = try c.decodeIfPresent(Date.self, forKey: .scriptFileModifiedAt)
    arguments = try c.decodeIfPresent([VoiceCommandArgumentItem].self, forKey: .arguments) ?? []
    timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? 20
    waitForOutput = try c.decodeIfPresent(Bool.self, forKey: .waitForOutput) ?? true
    outputBehavior =
      try c.decodeIfPresent(VoiceCommandOutputBehavior.self, forKey: .outputBehavior) ?? .statusOnly
  }
}

public struct RunShellScriptConfig: Codable, Equatable, Sendable {
  public var sourceMode: ScriptSourceMode
  public var interpreter: ShellInterpreter
  public var scriptBody: String
  public var scriptFilePath: String
  public var scriptFileModifiedAt: Date?
  public var arguments: [VoiceCommandArgumentItem]
  public var stdinTemplate: String
  public var timeoutSeconds: Double
  public var waitForOutput: Bool
  public var outputBehavior: VoiceCommandOutputBehavior

  enum CodingKeys: String, CodingKey {
    case sourceMode, interpreter, scriptBody, scriptFilePath, scriptFileModifiedAt
    case arguments, stdinTemplate, timeoutSeconds, waitForOutput, outputBehavior
  }

  public init(
    sourceMode: ScriptSourceMode = .inline,
    interpreter: ShellInterpreter = .zsh,
    scriptBody: String = "# 参数通过 $1, $2 ... 传入\necho \"$1\"",
    scriptFilePath: String = "",
    scriptFileModifiedAt: Date? = nil,
    arguments: [VoiceCommandArgumentItem] = [],
    stdinTemplate: String = "",
    timeoutSeconds: Double = 20,
    waitForOutput: Bool = true,
    outputBehavior: VoiceCommandOutputBehavior = .showInHUD
  ) {
    self.sourceMode = sourceMode
    self.interpreter = interpreter
    self.scriptBody = scriptBody
    self.scriptFilePath = scriptFilePath
    self.scriptFileModifiedAt = scriptFileModifiedAt
    self.arguments = arguments
    self.stdinTemplate = stdinTemplate
    self.timeoutSeconds = timeoutSeconds
    self.waitForOutput = waitForOutput
    self.outputBehavior = outputBehavior
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    sourceMode = try c.decodeIfPresent(ScriptSourceMode.self, forKey: .sourceMode) ?? .inline
    interpreter = try c.decodeIfPresent(ShellInterpreter.self, forKey: .interpreter) ?? .zsh
    scriptBody = try c.decodeIfPresent(String.self, forKey: .scriptBody) ?? ""
    scriptFilePath = try c.decodeIfPresent(String.self, forKey: .scriptFilePath) ?? ""
    scriptFileModifiedAt = try c.decodeIfPresent(Date.self, forKey: .scriptFileModifiedAt)
    arguments = try c.decodeIfPresent([VoiceCommandArgumentItem].self, forKey: .arguments) ?? []
    stdinTemplate = try c.decodeIfPresent(String.self, forKey: .stdinTemplate) ?? ""
    timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? 20
    waitForOutput = try c.decodeIfPresent(Bool.self, forKey: .waitForOutput) ?? true
    outputBehavior =
      try c.decodeIfPresent(VoiceCommandOutputBehavior.self, forKey: .outputBehavior) ?? .showInHUD
  }
}

public struct SimulateKeystrokeConfig: Codable, Equatable, Sendable {
  public var keyDisplay: String
  public var keyCode: Int
  public var modifiers: [KeystrokeModifier]
  public var targetAppBundleID: String
  public var targetAppName: String

  enum CodingKeys: String, CodingKey {
    case keyDisplay, keyCode, modifiers, targetAppBundleID, targetAppName
  }

  public init(
    keyDisplay: String = "",
    keyCode: Int = -1,
    modifiers: [KeystrokeModifier] = [],
    targetAppBundleID: String = "",
    targetAppName: String = ""
  ) {
    self.keyDisplay = keyDisplay
    self.keyCode = keyCode
    self.modifiers = modifiers
    self.targetAppBundleID = targetAppBundleID
    self.targetAppName = targetAppName
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    keyDisplay = try c.decodeIfPresent(String.self, forKey: .keyDisplay) ?? ""
    keyCode = try c.decodeIfPresent(Int.self, forKey: .keyCode) ?? -1
    modifiers = try c.decodeIfPresent([KeystrokeModifier].self, forKey: .modifiers) ?? []
    targetAppBundleID = try c.decodeIfPresent(String.self, forKey: .targetAppBundleID) ?? ""
    targetAppName = try c.decodeIfPresent(String.self, forKey: .targetAppName) ?? ""
  }

  /// 生成与 `HotKeys` 格式一致的快捷键字符串（例如 `⌘A`、`⌃⌥⇧K`），用于防循环递归检测。
  public var normalizedShortcutString: String {
    let trimmed = keyDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let modPrefix = KeystrokeModifier.allCases
      .filter { modifiers.contains($0) }
      .map(\.symbol)
      .joined()
    if !modPrefix.isEmpty && trimmed.hasPrefix(modPrefix) {
      return trimmed
    }
    return modPrefix + trimmed
  }
}

public struct InsertTextConfig: Codable, Equatable, Sendable {
  public var textTemplate: String

  enum CodingKeys: String, CodingKey {
    case textTemplate
  }

  public init(textTemplate: String = "") {
    self.textTemplate = textTemplate
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    textTemplate = try c.decodeIfPresent(String.self, forKey: .textTemplate) ?? ""
  }
}

public enum BuiltInActionKind: String, CaseIterable, Codable, Identifiable, Sendable {
  case addReminder
  case addCalendarEvent
  case saveToGetNote

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .addReminder: "添加到苹果提醒事项"
    case .addCalendarEvent: "添加到苹果日历行程"
    case .saveToGetNote: "记录到得到大脑"
    }
  }

  public var symbol: String {
    switch self {
    case .addReminder: "checklist"
    case .addCalendarEvent: "calendar.badge.plus"
    case .saveToGetNote: "note.text.badge.plus"
    }
  }

  public var targetFieldLabel: String {
    switch self {
    case .addReminder: "目标列表名称（留空使用默认列表）"
    case .addCalendarEvent: "目标日历名称（留空使用默认日历）"
    case .saveToGetNote: "知识库 ID（选填，留空保存到个人笔记）"
    }
  }

  public var targetPlaceholder: String {
    switch self {
    case .addReminder: "例如：提醒事项、工作、购物清单"
    case .addCalendarEvent: "例如：工作、个人、家庭"
    case .saveToGetNote: "留空保存到默认笔记"
    }
  }
}

public struct BuiltInActionConfig: Codable, Equatable, Sendable {
  public var kind: BuiltInActionKind
  public var assistSchedule = false
  /// 可选：指定提醒事项列表、日历名称或得到大脑知识库 ID；留空使用系统默认。
  public var targetName: String
  /// 日历行程默认时长（分钟），语音中未提及具体时长时使用。
  public var defaultDurationMinutes: Int
  /// 日历行程提前提醒分钟数；nil 表示不额外设置日程提醒。
  public var alertLeadMinutes: Int?
  /// 得到大脑 OpenAPI Key（`Authorization` 请求头，如 `gk_live_...`）。
  public var apiKey: String
  /// 得到大脑 OpenAPI Client ID（`X-Client-ID` 请求头，如 `cli_...`）。
  public var clientID: String
  /// 得到大脑笔记默认标签列表（选填）。
  public var defaultTags: [String]

  enum CodingKeys: String, CodingKey {
    case kind, targetName, defaultDurationMinutes, alertLeadMinutes, assistSchedule
    case apiKey, clientID, defaultTags
  }

  public init(
    kind: BuiltInActionKind = .addReminder,
    targetName: String = "",
    defaultDurationMinutes: Int = 60,
    alertLeadMinutes: Int? = 15,
    apiKey: String = "",
    clientID: String = "",
    defaultTags: [String] = []
  ) {
    self.kind = kind
    self.targetName = targetName
    self.defaultDurationMinutes = max(15, defaultDurationMinutes)
    self.alertLeadMinutes = alertLeadMinutes
    self.apiKey = apiKey
    self.clientID = clientID
    self.defaultTags = defaultTags
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    assistSchedule = try c.decodeIfPresent(Bool.self, forKey: .assistSchedule) ?? false
    kind = try c.decodeIfPresent(BuiltInActionKind.self, forKey: .kind) ?? .addReminder
    targetName = try c.decodeIfPresent(String.self, forKey: .targetName) ?? ""
    defaultDurationMinutes = max(
      15, try c.decodeIfPresent(Int.self, forKey: .defaultDurationMinutes) ?? 60)
    alertLeadMinutes = try c.decodeIfPresent(Int.self, forKey: .alertLeadMinutes)
    apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
    clientID = try c.decodeIfPresent(String.self, forKey: .clientID) ?? ""
    defaultTags = try c.decodeIfPresent([String].self, forKey: .defaultTags) ?? []
  }
}

public struct VoiceCommandActionConfig: Codable, Equatable, Sendable {
  public var builtIn: BuiltInActionConfig
  public var openURL: OpenURLConfig
  public var openApp: OpenAppConfig
  public var openPath: OpenPathConfig
  public var runShortcut: RunShortcutConfig
  public var runAppleScript: RunAppleScriptConfig
  public var runShellScript: RunShellScriptConfig
  public var simulateKeystroke: SimulateKeystrokeConfig
  public var insertText: InsertTextConfig

  enum CodingKeys: String, CodingKey {
    case builtIn, openURL, openApp, openPath, runShortcut
    case runAppleScript, runShellScript, simulateKeystroke, insertText
  }

  public init(
    builtIn: BuiltInActionConfig = BuiltInActionConfig(),
    openURL: OpenURLConfig = OpenURLConfig(),
    openApp: OpenAppConfig = OpenAppConfig(),
    openPath: OpenPathConfig = OpenPathConfig(),
    runShortcut: RunShortcutConfig = RunShortcutConfig(),
    runAppleScript: RunAppleScriptConfig = RunAppleScriptConfig(),
    runShellScript: RunShellScriptConfig = RunShellScriptConfig(),
    simulateKeystroke: SimulateKeystrokeConfig = SimulateKeystrokeConfig(),
    insertText: InsertTextConfig = InsertTextConfig()
  ) {
    self.builtIn = builtIn
    self.openURL = openURL
    self.openApp = openApp
    self.openPath = openPath
    self.runShortcut = runShortcut
    self.runAppleScript = runAppleScript
    self.runShellScript = runShellScript
    self.simulateKeystroke = simulateKeystroke
    self.insertText = insertText
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    builtIn =
      try c.decodeIfPresent(BuiltInActionConfig.self, forKey: .builtIn) ?? BuiltInActionConfig()
    openURL = try c.decodeIfPresent(OpenURLConfig.self, forKey: .openURL) ?? OpenURLConfig()
    openApp = try c.decodeIfPresent(OpenAppConfig.self, forKey: .openApp) ?? OpenAppConfig()
    openPath = try c.decodeIfPresent(OpenPathConfig.self, forKey: .openPath) ?? OpenPathConfig()
    runShortcut =
      try c.decodeIfPresent(RunShortcutConfig.self, forKey: .runShortcut) ?? RunShortcutConfig()
    runAppleScript =
      try c.decodeIfPresent(RunAppleScriptConfig.self, forKey: .runAppleScript)
      ?? RunAppleScriptConfig()
    runShellScript =
      try c.decodeIfPresent(RunShellScriptConfig.self, forKey: .runShellScript)
      ?? RunShellScriptConfig()
    simulateKeystroke =
      try c.decodeIfPresent(SimulateKeystrokeConfig.self, forKey: .simulateKeystroke)
      ?? SimulateKeystrokeConfig()
    insertText =
      try c.decodeIfPresent(InsertTextConfig.self, forKey: .insertText) ?? InsertTextConfig()
  }
}

// MARK: - VoiceCommand

public struct VoiceCommand: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var sourcePresetID: String?
  public var name: String
  public var symbol: String
  public var enabled: Bool
  public var triggers: [String]
  public var matchMode: VoiceCommandMatchMode
  public var aiMatchingEnabled: Bool
  public var aiDescription: String
  public var parameters: [VoiceCommandParameter]
  public var actionType: VoiceCommandActionType
  public var actionConfig: VoiceCommandActionConfig
  public var confirmationPolicy: VoiceCommandConfirmationPolicy
  public var confirmationPolicyCustomized: Bool
  /// 保留未知动作类型原文，防止未来版本配置被静默替换为默认动作或自动执行。
  public var unknownActionTypeRaw: String?

  enum CodingKeys: String, CodingKey {
    case id, sourcePresetID, name, symbol, enabled, triggers, matchMode
    case aiMatchingEnabled, aiDescription, parameters
    case actionType, actionConfig
    case confirmationPolicy, confirmationPolicyCustomized
  }

  public init(
    id: UUID = UUID(),
    sourcePresetID: String? = nil,
    name: String = "",
    symbol: String? = nil,
    enabled: Bool = true,
    triggers: [String] = [],
    matchMode: VoiceCommandMatchMode? = nil,
    aiMatchingEnabled: Bool = true,
    aiDescription: String = "",
    parameters: [VoiceCommandParameter] = [],
    actionType: VoiceCommandActionType = .openURL,
    actionConfig: VoiceCommandActionConfig = VoiceCommandActionConfig(),
    confirmationPolicy: VoiceCommandConfirmationPolicy? = nil,
    confirmationPolicyCustomized: Bool = false,
    unknownActionTypeRaw: String? = nil
  ) {
    self.id = id
    self.sourcePresetID = sourcePresetID
    self.name = name
    self.symbol = symbol ?? actionType.symbol
    self.enabled = enabled
    self.triggers = triggers
    self.matchMode = matchMode ?? actionType.defaultMatchMode
    self.aiMatchingEnabled = aiMatchingEnabled
    self.aiDescription = aiDescription
    self.parameters = parameters
    self.actionType = actionType
    self.actionConfig = actionConfig
    self.confirmationPolicy =
      confirmationPolicy
      ?? actionType.defaultConfirmationPolicy(
        isURLScheme: actionType == .openURL && actionConfig.openURL.isURLScheme
      )
    self.confirmationPolicyCustomized = confirmationPolicyCustomized
    self.unknownActionTypeRaw = unknownActionTypeRaw
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    sourcePresetID = try c.decodeIfPresent(String.self, forKey: .sourcePresetID)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    triggers = try c.decodeIfPresent([String].self, forKey: .triggers) ?? []
    aiMatchingEnabled = try c.decodeIfPresent(Bool.self, forKey: .aiMatchingEnabled) ?? true
    aiDescription = try c.decodeIfPresent(String.self, forKey: .aiDescription) ?? ""
    parameters = try c.decodeIfPresent([VoiceCommandParameter].self, forKey: .parameters) ?? []
    actionConfig =
      try c.decodeIfPresent(VoiceCommandActionConfig.self, forKey: .actionConfig)
      ?? VoiceCommandActionConfig()

    let rawAction = try c.decodeIfPresent(String.self, forKey: .actionType)
    if let rawAction, let known = VoiceCommandActionType(rawValue: rawAction) {
      actionType = known
      unknownActionTypeRaw = nil
    } else if let rawAction, !rawAction.isEmpty {
      actionType = .openURL
      unknownActionTypeRaw = rawAction
    } else {
      actionType = .openURL
      unknownActionTypeRaw = nil
    }

    symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? actionType.symbol
    matchMode =
      try c.decodeIfPresent(VoiceCommandMatchMode.self, forKey: .matchMode)
      ?? actionType.defaultMatchMode
    let defaultPolicy = actionType.defaultConfirmationPolicy(
      isURLScheme: actionType == .openURL && actionConfig.openURL.isURLScheme
    )
    confirmationPolicy =
      try c.decodeIfPresent(VoiceCommandConfirmationPolicy.self, forKey: .confirmationPolicy)
      ?? defaultPolicy
    confirmationPolicyCustomized =
      try c.decodeIfPresent(Bool.self, forKey: .confirmationPolicyCustomized) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encodeIfPresent(sourcePresetID, forKey: .sourcePresetID)
    try c.encode(name, forKey: .name)
    try c.encode(symbol, forKey: .symbol)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(triggers, forKey: .triggers)
    try c.encode(matchMode, forKey: .matchMode)
    try c.encode(aiMatchingEnabled, forKey: .aiMatchingEnabled)
    try c.encode(aiDescription, forKey: .aiDescription)
    try c.encode(parameters, forKey: .parameters)
    try c.encode(unknownActionTypeRaw ?? actionType.rawValue, forKey: .actionType)
    try c.encode(actionConfig, forKey: .actionConfig)
    try c.encode(confirmationPolicy, forKey: .confirmationPolicy)
    try c.encode(confirmationPolicyCustomized, forKey: .confirmationPolicyCustomized)
  }

  public var hasUnknownAction: Bool {
    unknownActionTypeRaw != nil
  }

  public var requiresLiteralTrigger: Bool {
    switch actionType {
    case .runShortcut, .runAppleScript, .runShellScript, .simulateKeystroke, .openPath, .insertText:
      return true
    case .openURL: return actionConfig.openURL.isURLScheme
    case .builtIn, .openApp: return false
    }
  }

  public var savesGetNote: Bool {
    actionType == .builtIn && actionConfig.builtIn.kind == .saveToGetNote
  }

  public var isExecutable: Bool {
    enabled && !hasUnknownAction
  }

  public var isEligibleForAIMatching: Bool {
    isExecutable && aiMatchingEnabled
  }

  public var effectiveDefaultConfirmationPolicy: VoiceCommandConfirmationPolicy {
    actionType.defaultConfirmationPolicy(
      isURLScheme: actionType == .openURL && actionConfig.openURL.isURLScheme
    )
  }

  public var needsAIParameterExtraction: Bool {
    parameters.contains { $0.source == .aiExtract }
  }

  public var effectiveAIDescription: String {
    let trimmed = aiDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    let triggerText = cleanedTriggers.joined(separator: "、")
    let base = "\(name.isEmpty ? "未命名指令" : name)（\(actionType.title)）"
    return triggerText.isEmpty ? base : "\(base)，常用说法：\(triggerText)"
  }

  public var cleanedTriggers: [String] {
    triggers
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  /// 返回该指令在渲染参数/模板时实际引用到的动态上下文变量，按需采集。
  public var requiredContextVariables: Set<VoiceCommandVariable> {
    var result: Set<VoiceCommandVariable> = []
    for param in parameters where param.source == .variable {
      if param.variable.requiresDynamicContext {
        result.insert(param.variable)
      }
    }
    switch actionType {
    case .openURL:
      result.formUnion(
        VoiceCommandTemplateRenderer.referencedVariables(in: actionConfig.openURL.urlTemplate)
          .filter(\.requiresDynamicContext))
    case .builtIn, .openApp, .openPath, .simulateKeystroke:
      break
    case .runShortcut:
      if actionConfig.runShortcut.inputMode == .template {
        result.formUnion(
          VoiceCommandTemplateRenderer.referencedVariables(
            in: actionConfig.runShortcut.inputTemplate
          ).filter(\.requiresDynamicContext))
      }
    case .runAppleScript:
      for arg in actionConfig.runAppleScript.arguments {
        collectContextVariables(from: arg, into: &result)
      }
    case .runShellScript:
      for arg in actionConfig.runShellScript.arguments {
        collectContextVariables(from: arg, into: &result)
      }
      result.formUnion(
        VoiceCommandTemplateRenderer.referencedVariables(in: actionConfig.runShellScript.stdinTemplate)
          .filter(\.requiresDynamicContext))
    case .insertText:
      result.formUnion(
        VoiceCommandTemplateRenderer.referencedVariables(in: actionConfig.insertText.textTemplate)
          .filter(\.requiresDynamicContext))
    }
    return result
  }

  private func collectContextVariables(
    from arg: VoiceCommandArgumentItem,
    into result: inout Set<VoiceCommandVariable>
  ) {
    switch arg.kind {
    case .variable:
      if arg.variable.requiresDynamicContext { result.insert(arg.variable) }
    case .template:
      result.formUnion(
        VoiceCommandTemplateRenderer.referencedVariables(in: arg.value)
          .filter(\.requiresDynamicContext))
    case .content, .parameter, .fixed:
      break
    }
  }

  /// 复制指令：生成新 UUID，默认停用副本，避免与原指令触发词直接冲突。
  public func duplicated() -> VoiceCommand {
    var copy = self
    copy.id = UUID()
    let baseName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    copy.name = baseName.isEmpty ? "新指令（副本）" : "\(baseName)（副本）"
    copy.enabled = false
    copy.parameters = parameters.map {
      var p = $0
      p.id = UUID()
      return p
    }
    copy.actionConfig.runAppleScript.arguments = actionConfig.runAppleScript.arguments.map {
      var a = $0
      a.id = UUID()
      return a
    }
    copy.actionConfig.runShellScript.arguments = actionConfig.runShellScript.arguments.map {
      var a = $0
      a.id = UUID()
      return a
    }
    return copy
  }

  /// 文档第 3 节提供的三个可编辑示例（用户保存并启用后生效，不自动写入启用列表）。
  public static func starterExamples() -> [VoiceCommand] {
    let google = VoiceCommand(
      name: "谷歌搜索",
      symbol: "magnifyingglass",
      enabled: true,
      triggers: ["谷歌", "Google", "谷歌搜索", "帮我谷歌一下"],
      matchMode: .prefix,
      aiMatchingEnabled: true,
      aiDescription: "用户明确希望通过 Google 查找网页信息时使用",
      parameters: [],
      actionType: .openURL,
      actionConfig: VoiceCommandActionConfig(
        openURL: OpenURLConfig(
          urlTemplate: "https://www.google.com/search?q={{content}}",
          requireContent: true,
          missingContentHint: "还缺少搜索内容"
        )
      )
    )

    let shortcut = VoiceCommand(
      name: "保存灵感",
      symbol: "square.stack.3d.up",
      enabled: true,
      triggers: ["记一下", "记录灵感", "保存灵感"],
      matchMode: .prefix,
      aiMatchingEnabled: true,
      aiDescription: "用户希望把一个想法保存到灵感库或快捷指令工作流时使用",
      parameters: [],
      actionType: .runShortcut,
      actionConfig: VoiceCommandActionConfig(
        runShortcut: RunShortcutConfig(
          shortcutIdentifier: "",
          shortcutName: "",
          inputMode: .template,
          inputTemplate: "{{content}}\n{{browser_url}}",
          omitEmptyLines: true,
          requireContent: true,
          timeoutSeconds: 30,
          waitForOutput: true,
          outputBehavior: .showInHUD
        )
      )
    )

    let volumeParam = VoiceCommandParameter(
      name: "volume",
      label: "音量",
      description: "目标系统音量百分比，0 到 100 的整数",
      type: .integer,
      required: true,
      source: .aiExtract,
      minValue: 0,
      maxValue: 100
    )
    let volumeScript = VoiceCommand(
      name: "调整音量",
      symbol: "speaker.wave.2",
      enabled: true,
      triggers: ["调整音量", "把音量调到", "音量调到"],
      matchMode: .prefix,
      aiMatchingEnabled: true,
      aiDescription: "用户想要把电脑系统音量调节到指定百分比（0 到 100）时使用",
      parameters: [volumeParam],
      actionType: .runAppleScript,
      actionConfig: VoiceCommandActionConfig(
        runAppleScript: RunAppleScriptConfig(
          sourceMode: .inline,
          scriptBody: """
            on run argv
              if (count of argv) is 0 then error "缺少音量参数"
              set targetVolume to (item 1 of argv) as integer
              set volume output volume targetVolume
              return "已将音量调整为 " & targetVolume & "%"
            end run
            """,
          arguments: [
            VoiceCommandArgumentItem(
              label: "目标音量",
              kind: .parameter,
              value: "volume"
            )
          ],
          timeoutSeconds: 10,
          waitForOutput: true,
          outputBehavior: .statusOnly
        )
      )
    )

    return [google, shortcut, volumeScript]
  }
}

public struct VoiceCommandRouting: Equatable, Sendable {
  public static let matchingKey = "voiceCommand.enableAIMatching"
  public static let answerKey = "voiceCommand.enableQuickAsk"
  public let matching: Bool
  public let answer: Bool

  public init(matching: Bool, answer: Bool) {
    self.matching = matching
    self.answer = answer
  }

  public static func current(in defaults: UserDefaults = .standard) -> Self {
    let legacy = defaults.string(forKey: "voiceCommand.unmatchedBehavior") != "notifyOnly"
    return Self(matching: defaults.object(forKey: matchingKey) as? Bool ?? legacy,
      answer: defaults.object(forKey: answerKey) as? Bool ?? legacy)
  }

  public var summary: String {
    switch (matching, answer) {
    case (true, true): "本地未命中时由 AI 匹配指令，仍未命中则进入快速问答。"
    case (true, false): "本地未命中时由 AI 匹配指令，仍未命中则仅提示。"
    case (false, true): "本地未命中时直接进入快速问答，不由 AI 选择指令。"
    case (false, false): "本地未命中时仅提示，不调用 AI 兜底。"
    }
  }
}

public struct VoiceCommandStoreDocument: Codable, Equatable, Sendable {
  public var version: Int
  public var commands: [VoiceCommand]

  enum CodingKeys: String, CodingKey {
    case version, commands
  }

  public init(version: Int = voiceCommandSchemaVersion, commands: [VoiceCommand] = []) {
    self.version = version
    self.commands = commands
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    commands = try c.decodeIfPresent([VoiceCommand].self, forKey: .commands) ?? []
  }
}
