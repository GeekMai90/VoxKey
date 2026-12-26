import Foundation

public struct VoiceCommandRuntimeContext: Equatable, Sendable {
  public var transcript: String
  public var triggerWord: String
  public var content: String
  public var selectedText: String
  public var clipboard: String
  public var appName: String
  public var windowTitle: String
  public var browserURL: String
  public var currentDate: String
  public var currentTime: String

  public init(
    transcript: String = "",
    triggerWord: String = "",
    content: String = "",
    selectedText: String = "",
    clipboard: String = "",
    appName: String = "",
    windowTitle: String = "",
    browserURL: String = "",
    currentDate: String? = nil,
    currentTime: String? = nil,
    now: Date = Date()
  ) {
    self.transcript = transcript
    self.triggerWord = triggerWord
    self.content = content
    self.selectedText = selectedText
    self.clipboard = clipboard
    self.appName = appName
    self.windowTitle = windowTitle
    self.browserURL = browserURL

    let dateFmt = DateFormatter()
    dateFmt.locale = Locale(identifier: "zh_CN")
    dateFmt.dateFormat = "yyyy-MM-dd"
    let timeFmt = DateFormatter()
    timeFmt.locale = Locale(identifier: "zh_CN")
    timeFmt.dateFormat = "HH:mm"

    self.currentDate = currentDate ?? dateFmt.string(from: now)
    self.currentTime = currentTime ?? timeFmt.string(from: now)
  }

  public func value(for variable: VoiceCommandVariable) -> String {
    switch variable {
    case .transcript: transcript
    case .triggerWord: triggerWord
    case .content: content
    case .selectedText: selectedText
    case .clipboard: clipboard
    case .appName: appName
    case .windowTitle: windowTitle
    case .browserURL: browserURL
    case .currentDate: currentDate
    case .currentTime: currentTime
    }
  }
}

public enum VoiceCommandValidationError: Error, Equatable, Sendable, LocalizedError {
  case missingParameter(name: String, message: String)
  case invalidParameterType(name: String, expected: VoiceCommandParameterType, rawValue: String)
  case outOfRange(name: String, min: Double?, max: Double?, value: Double)
  case invalidURLTemplate(String)
  case invalidCommandConfig(String)

  public var errorDescription: String? {
    switch self {
    case .missingParameter(_, let message):
      return message
    case .invalidParameterType(let name, let expected, let rawValue):
      return "参数「\(name)」需要\(expected.title)类型，但收到「\(rawValue)」"
    case .outOfRange(let name, let min, let max, _):
      switch (min, max) {
      case (let lo?, let hi?):
        return "参数「\(name)」超出范围（\(Self.formatBound(lo)) ~ \(Self.formatBound(hi))）"
      case (let lo?, nil):
        return "参数「\(name)」不能小于 \(Self.formatBound(lo))"
      case (nil, let hi?):
        return "参数「\(name)」不能大于 \(Self.formatBound(hi))"
      case (nil, nil):
        return "参数「\(name)」超出允许范围"
      }
    case .invalidURLTemplate(let msg):
      return msg
    case .invalidCommandConfig(let msg):
      return msg
    }
  }

  private static func formatBound(_ v: Double) -> String {
    v.rounded() == v ? String(Int(v)) : String(v)
  }
}

public enum VoiceCommandResolvedParamValue: Equatable, Sendable {
  case text(String)
  case integer(Int)
  case number(Double)
  case boolean(Bool)

  public var stringValue: String {
    switch self {
    case .text(let s): s
    case .integer(let i): String(i)
    case .number(let d): d.rounded() == d ? String(Int(d)) : String(d)
    case .boolean(let b): b ? "true" : "false"
    }
  }

  public var jsonValue: Any {
    switch self {
    case .text(let s): s
    case .integer(let i): i
    case .number(let d): d
    case .boolean(let b): b
    }
  }
}

public enum VoiceCommandTemplateRenderer {
  // 匹配 {{token}} 或 {中文变量名}，单遍扫描绝不二次展开用户数据中的占位符。
  private static let tokenRegex: NSRegularExpression = {
    let pattern = #"\{\{([^{}\s]+)\}\}|\{([^{}\s]+)\}"#
    return try! NSRegularExpression(pattern: pattern, options: [])
  }()

  private static let queryValueAllowed: CharacterSet = {
    var set = CharacterSet.urlQueryAllowed
    set.remove(charactersIn: "&=+#?%;/@:")
    return set
  }()

  private static let pathSegmentAllowed: CharacterSet = {
    var set = CharacterSet.urlPathAllowed
    set.remove(charactersIn: "/?#%+")
    return set
  }()

  public static func referencedVariables(in template: String) -> Set<VoiceCommandVariable> {
    let ns = template as NSString
    let matches = tokenRegex.matches(in: template, range: NSRange(location: 0, length: ns.length))
    var vars: Set<VoiceCommandVariable> = []
    for match in matches {
      guard let rawKey = extractTokenKey(from: match, in: ns) else { continue }
      if let v = VoiceCommandVariable.fromToken(rawKey) {
        vars.insert(v)
      }
    }
    return vars
  }

  public static func referencedParameterNames(in template: String) -> Set<String> {
    let ns = template as NSString
    let matches = tokenRegex.matches(in: template, range: NSRange(location: 0, length: ns.length))
    var names: Set<String> = []
    for match in matches {
      guard let rawKey = extractTokenKey(from: match, in: ns) else { continue }
      if rawKey.hasPrefix("param:") {
        let paramName = String(rawKey.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !paramName.isEmpty { names.insert(paramName) }
      } else if rawKey.hasPrefix("参数:") {
        let paramName = String(rawKey.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !paramName.isEmpty { names.insert(paramName) }
      }
    }
    return names
  }

  /// 单遍渲染文本模板：支持 `{{content}}`、`{指令内容}`、`{{param:name}}`，
  /// 用户语音里即使出现 `{{clipboard}}` 也不会被二次展开。
  public static func render(
    template: String,
    context: VoiceCommandRuntimeContext,
    parameters: [String: VoiceCommandResolvedParamValue] = [:],
    omitEmptyLines: Bool = false
  ) -> String {
    if omitEmptyLines {
      let lines = template.components(separatedBy: "\n")
      var renderedLines: [String] = []
      for line in lines {
        let hadTokens =
          !tokenRegex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
          .isEmpty
        let rendered = renderSinglePass(line, context: context, parameters: parameters)
        if hadTokens && rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          continue
        }
        renderedLines.append(rendered)
      }
      return renderedLines.joined(separator: "\n")
    }
    return renderSinglePass(template, context: context, parameters: parameters)
  }

  private static func renderSinglePass(
    _ template: String,
    context: VoiceCommandRuntimeContext,
    parameters: [String: VoiceCommandResolvedParamValue]
  ) -> String {
    let ns = template as NSString
    let matches = tokenRegex.matches(in: template, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return template }

    var output = ""
    var cursor = 0
    for match in matches {
      let range = match.range
      if range.location > cursor {
        output += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
      }
      if let key = extractTokenKey(from: match, in: ns),
        let resolved = resolveToken(key, context: context, parameters: parameters)
      {
        output += resolved
      } else {
        output += ns.substring(with: range)
      }
      cursor = range.location + range.length
    }
    if cursor < ns.length {
      output += ns.substring(from: cursor)
    }
    return output
  }

  /// 构造安全 URL：
  /// 1. 协议必须固定且非动态（拒绝模板协议含占位符，拒绝 javascript:/data:/file: 等高危协议）；
  /// 2. http/https 必须有固定非空主机名（主机部分不允许占位符）；
  /// 3. 变量仅在路径段或查询值位置编码一次，保留模板分隔符 `? & = /` 和用户查询中的 `+ # &` 等字符。
  public static func buildURL(
    template rawTemplate: String,
    context: VoiceCommandRuntimeContext,
    parameters: [String: VoiceCommandResolvedParamValue] = [:]
  ) throws -> URL {
    let template = rawTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !template.isEmpty else {
      throw VoiceCommandValidationError.invalidURLTemplate("请填写有效的网址模板")
    }
    guard let colonIdx = template.firstIndex(of: ":") else {
      throw VoiceCommandValidationError.invalidURLTemplate("网址必须包含固定协议（例如 https:// 或应用 URL Scheme）")
    }
    let rawScheme = String(template[..<colonIdx])
    guard !rawScheme.contains("{"), !rawScheme.contains("}") else {
      throw VoiceCommandValidationError.invalidURLTemplate("不允许由语音或变量动态决定网址协议")
    }
    let scheme = rawScheme.lowercased()
    guard let firstScalar = scheme.unicodeScalars.first,
      CharacterSet.letters.contains(firstScalar),
      scheme.unicodeScalars.allSatisfy({
        CharacterSet.alphanumerics.contains($0) || $0 == "+" || $0 == "-" || $0 == "."
      })
    else {
      throw VoiceCommandValidationError.invalidURLTemplate("网址协议格式无效：「\(rawScheme)」")
    }

    let disallowedSchemes: Set<String> = ["javascript", "vbscript", "data", "file"]
    if disallowedSchemes.contains(scheme) {
      throw VoiceCommandValidationError.invalidURLTemplate("不支持协议「\(scheme):」，请改用安全网址或专门动作")
    }

    if scheme == "http" || scheme == "https" {
      let afterScheme = template[template.index(after: colonIdx)...]
      guard afterScheme.hasPrefix("//") else {
        throw VoiceCommandValidationError.invalidURLTemplate("HTTP/HTTPS 网址需以 \(scheme):// 开头")
      }
      let rest = afterScheme.dropFirst(2)
      let hostEnd =
        rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
      let hostPart = String(rest[..<hostEnd])
      guard !hostPart.isEmpty else {
        throw VoiceCommandValidationError.invalidURLTemplate("网址缺少主机名")
      }
      guard !hostPart.contains("{"), !hostPart.contains("}") else {
        throw VoiceCommandValidationError.invalidURLTemplate("不允许由语音或变量动态决定目标域名")
      }
    }

    let ns = template as NSString
    let matches = tokenRegex.matches(in: template, range: NSRange(location: 0, length: ns.length))
    let queryStartLocation: Int? = {
      let r = ns.range(of: "?")
      return r.location == NSNotFound ? nil : r.location
    }()

    var built = ""
    var cursor = 0
    for match in matches {
      let range = match.range
      if range.location > cursor {
        built += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
      }
      if let key = extractTokenKey(from: match, in: ns),
        let resolved = resolveToken(key, context: context, parameters: parameters)
      {
        let inQuery = queryStartLocation.map { range.location > $0 } ?? false
        let allowed = inQuery ? queryValueAllowed : pathSegmentAllowed
        built += resolved.addingPercentEncoding(withAllowedCharacters: allowed) ?? resolved
      } else {
        built += ns.substring(with: range)
      }
      cursor = range.location + range.length
    }
    if cursor < ns.length {
      built += ns.substring(from: cursor)
    }

    guard let url = URL(string: built) else {
      throw VoiceCommandValidationError.invalidURLTemplate("生成的网址格式无效，请检查模板配置")
    }
    return url
  }

  private static func extractTokenKey(from match: NSTextCheckingResult, in ns: NSString) -> String?
  {
    if match.range(at: 1).location != NSNotFound {
      return ns.substring(with: match.range(at: 1))
    }
    if match.range(at: 2).location != NSNotFound {
      return ns.substring(with: match.range(at: 2))
    }
    return nil
  }

  private static func resolveToken(
    _ rawKey: String,
    context: VoiceCommandRuntimeContext,
    parameters: [String: VoiceCommandResolvedParamValue]
  ) -> String? {
    if rawKey.hasPrefix("param:") {
      let name = String(rawKey.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
      return parameters[name]?.stringValue ?? ""
    }
    if rawKey.hasPrefix("参数:") {
      let name = String(rawKey.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
      return parameters[name]?.stringValue ?? ""
    }
    if let variable = VoiceCommandVariable.fromToken(rawKey) {
      return context.value(for: variable)
    }
    return nil
  }
}

public enum VoiceCommandParameterValidator {
  /// 合并固定值、变量、指令内容与 AI 提取结果，并进行类型与范围校验。
  public static func resolveAndValidate(
    parameters: [VoiceCommandParameter],
    context: VoiceCommandRuntimeContext,
    extractedValues: [String: String]
  ) throws -> [String: VoiceCommandResolvedParamValue] {
    var resolved: [String: VoiceCommandResolvedParamValue] = [:]

    for param in parameters {
      let key = param.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty else { continue }

      let rawValue: String
      switch param.source {
      case .content:
        rawValue = context.content
      case .variable:
        rawValue = context.value(for: param.variable)
      case .fixed:
        rawValue = param.fixedValue
      case .aiExtract:
        rawValue = extractedValues[key] ?? ""
      }

      let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
      let effective =
        trimmed.isEmpty
        ? param.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed

      if effective.isEmpty {
        if param.required {
          throw VoiceCommandValidationError.missingParameter(
            name: key,
            message: "还缺少必填参数「\(param.displayName)」"
          )
        }
        continue
      }

      let typed = try parseAndCheckBounds(raw: effective, parameter: param)
      resolved[key] = typed
    }

    return resolved
  }

  public static func encodeJSON(
    parameters: [VoiceCommandParameter],
    values: [String: VoiceCommandResolvedParamValue]
  ) throws -> String {
    var dict: [String: Any] = [:]
    for param in parameters {
      let key = param.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty, let val = values[key] else { continue }
      dict[key] = val.jsonValue
    }
    // 保留未在 schema 顺序里但已校验的键
    for (key, val) in values where dict[key] == nil {
      dict[key] = val.jsonValue
    }
    let data = try JSONSerialization.data(
      withJSONObject: dict,
      options: [.sortedKeys]
    )
    return String(decoding: data, as: UTF8.self)
  }

  private static func parseAndCheckBounds(
    raw: String,
    parameter: VoiceCommandParameter
  ) throws -> VoiceCommandResolvedParamValue {
    let display = parameter.displayName
    switch parameter.type {
    case .text:
      return .text(raw)

    case .integer:
      let cleaned = normalizeNumericString(raw)
      guard let doubleVal = Double(cleaned), doubleVal.isFinite,
        let integer = Int(cleaned) ?? Int(exactly: doubleVal)
      else {
        throw VoiceCommandValidationError.invalidParameterType(
          name: display, expected: .integer, rawValue: raw)
      }
      if let min = parameter.minValue, doubleVal < min {
        throw VoiceCommandValidationError.outOfRange(
          name: display, min: parameter.minValue, max: parameter.maxValue, value: doubleVal)
      }
      if let max = parameter.maxValue, doubleVal > max {
        throw VoiceCommandValidationError.outOfRange(
          name: display, min: parameter.minValue, max: parameter.maxValue, value: doubleVal)
      }
      return .integer(integer)

    case .number:
      let cleaned = normalizeNumericString(raw)
      guard let doubleVal = Double(cleaned), doubleVal.isFinite else {
        throw VoiceCommandValidationError.invalidParameterType(
          name: display, expected: .number, rawValue: raw)
      }
      if let min = parameter.minValue, doubleVal < min {
        throw VoiceCommandValidationError.outOfRange(
          name: display, min: parameter.minValue, max: parameter.maxValue, value: doubleVal)
      }
      if let max = parameter.maxValue, doubleVal > max {
        throw VoiceCommandValidationError.outOfRange(
          name: display, min: parameter.minValue, max: parameter.maxValue, value: doubleVal)
      }
      return .number(doubleVal)

    case .boolean:
      let lower = raw.lowercased()
      if ["true", "1", "yes", "y", "是", "开", "开启", "打开"].contains(lower) {
        return .boolean(true)
      }
      if ["false", "0", "no", "n", "否", "关", "关闭"].contains(lower) {
        return .boolean(false)
      }
      throw VoiceCommandValidationError.invalidParameterType(
        name: display, expected: .boolean, rawValue: raw)
    }
  }

  private static func normalizeNumericString(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasSuffix("%") {
      s.removeLast()
    }
    return s.replacingOccurrences(of: ",", with: "")
  }
}

public struct VoiceCommandConfigIssue: Equatable, Identifiable, Sendable {
  public let id: String
  public let field: String
  public let message: String

  public init(field: String, message: String) {
    self.id = "\(field):\(message)"
    self.field = field
    self.message = message
  }
}

public enum VoiceCommandConfigValidator {
  public static func triggerConflicts(
    _ command: VoiceCommand, against existing: [VoiceCommand]
  ) -> [VoiceCommandConfigIssue] {
    var issues: [VoiceCommandConfigIssue] = []
    let triggers = command.cleanedTriggers
    // 检查与其他已启用指令的同级触发词冲突
    if command.enabled {
      for other in existing where other.id != command.id && other.enabled && !other.hasUnknownAction {
        guard other.matchMode == command.matchMode else { continue }
        for t in triggers {
          if other.cleanedTriggers.contains(where: { VoiceCommandMatcher.equalsIgnoringWhitespace($0, t) })
          {
            let otherName = other.name.isEmpty ? "其他指令" : other.name
            issues.append(
              VoiceCommandConfigIssue(
                field: "triggers",
                message: "触发词「\(t)」与已启用的指令「\(otherName)」冲突"
              )
            )
          }
        }
      }
    }
    return issues
  }

  /// 保存前静态校验：名称、触发词、重复触发词、参数名唯一性、数值上下限、变量引用和动作目标。
  public static func validate(
    _ command: VoiceCommand,
    against existing: [VoiceCommand]
  ) -> [VoiceCommandConfigIssue] {
    var issues: [VoiceCommandConfigIssue] = []

    if command.hasUnknownAction {
      issues.append(
        VoiceCommandConfigIssue(
          field: "actionType",
          message: "该指令使用未知动作类型（\(command.unknownActionTypeRaw ?? "")），无法编辑保存"
        )
      )
      return issues
    }

    let trimmedName = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedName.isEmpty {
      issues.append(VoiceCommandConfigIssue(field: "name", message: "请填写指令名称"))
    }

    let triggers = command.cleanedTriggers
    if triggers.isEmpty && !command.aiMatchingEnabled {
      issues.append(
        VoiceCommandConfigIssue(field: "triggers", message: "请至少添加一个触发词，或开启 AI 智能匹配"))
    }

    // 检查本条指令内重复触发词
    var localSeen = Set<String>()
    for t in triggers {
      let norm = t.lowercased()
      if !localSeen.insert(norm).inserted {
        issues.append(VoiceCommandConfigIssue(field: "triggers", message: "触发词「\(t)」重复"))
      }
    }

    issues += triggerConflicts(command, against: existing)

    // 参数名唯一性与上下限校验
    var paramNames = Set<String>()
    for param in command.parameters {
      let pName = param.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if pName.isEmpty {
        issues.append(VoiceCommandConfigIssue(field: "parameters", message: "存在未填写字段名的结构化参数"))
      } else if !paramNames.insert(pName).inserted {
        issues.append(VoiceCommandConfigIssue(field: "parameters", message: "参数字段名「\(pName)」重复"))
      }
      if let lo = param.minValue, let hi = param.maxValue, lo > hi {
        issues.append(
          VoiceCommandConfigIssue(
            field: "parameters",
            message: "参数「\(param.displayName)」的最小值大于最大值"
          )
        )
      }
    }

    // 校验各动作必填目标与模板引用
    switch command.actionType {
    case .openURL:
      let urlTemplate = command.actionConfig.openURL.urlTemplate
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if urlTemplate.isEmpty {
        issues.append(VoiceCommandConfigIssue(field: "openURL", message: "请填写网址或 URL Scheme"))
      } else {
        do {
          _ = try VoiceCommandTemplateRenderer.buildURL(
            template: urlTemplate,
            context: VoiceCommandRuntimeContext(content: "test"),
            parameters: Dictionary(
              uniqueKeysWithValues: paramNames.map { ($0, VoiceCommandResolvedParamValue.text("1")) }
            )
          )
        } catch {
          issues.append(
            VoiceCommandConfigIssue(field: "openURL", message: error.localizedDescription))
        }
        checkParamReferences(in: urlTemplate, defined: paramNames, field: "openURL", issues: &issues)
      }

    case .openApp:
      let cfg = command.actionConfig.openApp
      if cfg.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && cfg.appPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        issues.append(VoiceCommandConfigIssue(field: "openApp", message: "请选择要打开的应用"))
      }

    case .openPath:
      if command.actionConfig.openPath.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        issues.append(VoiceCommandConfigIssue(field: "openPath", message: "请选择要打开的文件或文件夹"))
      }

    case .runShortcut:
      let cfg = command.actionConfig.runShortcut
      if cfg.shortcutIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        issues.append(
          VoiceCommandConfigIssue(field: "runShortcut", message: "请从本机列表中选择一个苹果快捷指令"))
      }
      if cfg.inputMode == .template {
        checkParamReferences(
          in: cfg.inputTemplate, defined: paramNames, field: "runShortcut", issues: &issues)
      }
      if cfg.inputMode == .jsonParameters && command.parameters.isEmpty {
        issues.append(
          VoiceCommandConfigIssue(
            field: "runShortcut",
            message: "选择“多字段 JSON”输入时，请至少添加一个结构化参数"
          )
        )
      }

    case .runAppleScript:
      let cfg = command.actionConfig.runAppleScript
      switch cfg.sourceMode {
      case .inline:
        if cfg.scriptBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          issues.append(
            VoiceCommandConfigIssue(field: "runAppleScript", message: "请编写 AppleScript 脚本内容"))
        }
      case .file:
        if cfg.scriptFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          issues.append(
            VoiceCommandConfigIssue(field: "runAppleScript", message: "请选择 AppleScript 脚本文件"))
        }
      }
      checkArgumentParamReferences(cfg.arguments, defined: paramNames, field: "runAppleScript", issues: &issues)

    case .runShellScript:
      let cfg = command.actionConfig.runShellScript
      switch cfg.sourceMode {
      case .inline:
        if cfg.scriptBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          issues.append(
            VoiceCommandConfigIssue(field: "runShellScript", message: "请编写 Shell 脚本内容"))
        }
      case .file:
        if cfg.scriptFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          issues.append(
            VoiceCommandConfigIssue(field: "runShellScript", message: "请选择 Shell 脚本文件"))
        }
      }
      checkArgumentParamReferences(cfg.arguments, defined: paramNames, field: "runShellScript", issues: &issues)
      checkParamReferences(
        in: cfg.stdinTemplate, defined: paramNames, field: "runShellScript", issues: &issues)

    case .simulateKeystroke:
      let cfg = command.actionConfig.simulateKeystroke
      if cfg.keyCode < 0 || cfg.keyDisplay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        issues.append(
          VoiceCommandConfigIssue(field: "simulateKeystroke", message: "请录制一组要模拟的快捷键"))
      }

    case .builtIn:
      let cfg = command.actionConfig.builtIn
      if cfg.kind == .saveToGetNote {
        if cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          issues.append(
            VoiceCommandConfigIssue(field: "builtIn", message: "请填写得到大脑 API Key（Authorization）"))
        }
        if cfg.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          issues.append(
            VoiceCommandConfigIssue(field: "builtIn", message: "请填写得到大脑 Client ID（X-Client-ID）"))
        }
      }

    case .insertText:
      let template = command.actionConfig.insertText.textTemplate
      if template.isEmpty {
        issues.append(VoiceCommandConfigIssue(field: "insertText", message: "请填写要输入的文字或模板"))
      }
      checkParamReferences(
        in: template, defined: paramNames, field: "insertText", issues: &issues)
    }

    return issues
  }

  private static func checkParamReferences(
    in template: String,
    defined: Set<String>,
    field: String,
    issues: inout [VoiceCommandConfigIssue]
  ) {
    for ref in VoiceCommandTemplateRenderer.referencedParameterNames(in: template) {
      if !defined.contains(ref) {
        issues.append(
          VoiceCommandConfigIssue(field: field, message: "模板引用了未定义的参数「\(ref)」"))
      }
    }
  }

  private static func checkArgumentParamReferences(
    _ args: [VoiceCommandArgumentItem],
    defined: Set<String>,
    field: String,
    issues: inout [VoiceCommandConfigIssue]
  ) {
    for arg in args {
      switch arg.kind {
      case .parameter:
        let name = arg.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || !defined.contains(name) {
          issues.append(
            VoiceCommandConfigIssue(field: field, message: "脚本参数引用了未定义的结构化参数「\(name)」"))
        }
      case .template:
        checkParamReferences(in: arg.value, defined: defined, field: field, issues: &issues)
      case .content, .variable, .fixed:
        break
      }
    }
  }
}
