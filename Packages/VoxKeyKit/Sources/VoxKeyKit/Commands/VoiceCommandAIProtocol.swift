import Foundation

public struct VoiceCommandAICandidate: Equatable, Sendable {
  public let id: UUID
  public let name: String
  public let actionType: VoiceCommandActionType
  public let description: String
  public let triggers: [String]
  public let requiresContent: Bool
  public let parameters: [VoiceCommandParameter]

  public init(command: VoiceCommand) {
    self.id = command.id
    self.name = command.name
    self.actionType = command.actionType
    self.description = command.effectiveAIDescription
    self.triggers = command.cleanedTriggers
    self.requiresContent =
      (command.actionType == .openURL && command.actionConfig.openURL.requireContent)
      || (command.actionType == .runShortcut && command.actionConfig.runShortcut.requireContent)
    self.parameters = command.parameters
  }
}

public enum VoiceCommandAIDecision: Equatable, Sendable {
  case selectCommand(commandID: UUID, content: String, parameters: [String: String])
  case clarify(candidateIDs: [UUID], reason: String)
  case missingParameter(commandID: UUID, missingFields: [String], prompt: String)
  case directAnswer(String)
  case noMatch
  case protocolError(String)
}

public struct VoiceCommandToolInvocation: Equatable, Sendable {
  public let name: String
  public let argumentsJSON: String

  public init(name: String, argumentsJSON: String) {
    self.name = name
    self.argumentsJSON = argumentsJSON
  }
}

public enum VoiceCommandAIProtocol {
  public static let executeToolName = "execute_voice_command"
  public static let clarifyToolName = "clarify_voice_command"
  public static let missingParamToolName = "missing_command_parameter"

  /// 构建仅包含已启用且开启 AI 智能匹配的候选列表（停用或关闭 AI 匹配的指令绝不发送给模型）。
  public static func eligibleCandidates(from commands: [VoiceCommand]) -> [VoiceCommandAICandidate]
  {
    commands.filter(\.isEligibleForAIMatching).map(VoiceCommandAICandidate.init(command:))
  }

  /// 生成用于 Function Calling 融合模式（一次请求：调用指令工具或直接回答）的系统提示词。
  public static func fusedSystemPrompt(
    candidates: [VoiceCommandAICandidate],
    localTimeContext: String,
    webSearchEnabled: Bool
  ) -> String {
    let catalog = renderCandidateCatalog(candidates)
    let answerRule =
      webSearchEnabled
      ? "如果没有匹配的指令，请直接用简体中文简明准确地回答用户问题（涉及实时信息可联网检索）；如果用户要求执行某项电脑操作但候选列表中没有对应指令，请直接说明目前没有配置该指令并给出简短建议，绝不声称已执行。"
      : "如果没有匹配的指令，请直接用简体中文简明准确地回答用户问题；如果用户要求执行某项电脑操作但候选列表中没有对应指令，请直接说明目前没有配置该指令并给出简短建议，绝不声称已执行。"

    return """
      你是 VoxKey 语音指令路由器兼快速问答助手。\(localTimeContext)

      下面是用户已经配置并允许 AI 匹配的候选指令列表（仅能从中选择，绝不能编造列表外的指令 ID，绝不能自行生成并运行脚本）：
      \(catalog)

      决策规则（必须严格遵守）：
      1. 识别用户的真实意图。如果用户表达了否定或取消意图（例如“不要打开微信”“别搜索”“取消”），或只是询问概念/方法（例如“打开微信的方法有哪些”“什么是谷歌搜索”），绝对不要调用任何指令工具，直接用文字正常回答。
      2. 仅当用户明确要求执行候选列表中的某一条指令且目标清晰时，调用 `\(executeToolName)`，并严格传入该指令的 `command_id`、去掉意图引导语后的 `content`（如有）以及 `parameters`（严格按该指令声明的参数名提取）。
      3. 如果用户的请求明显指向某一条指令，但缺少该指令必须的内容或必填参数（例如只说了“帮我谷歌一下”却没说搜什么），请调用 `\(missingParamToolName)`，不要猜测或编造参数值。
      4. 如果用户请求在多条候选指令之间存在真实歧义（例如同时配置了谷歌搜索和京东搜索，用户只说“搜一下耳机”），请调用 `\(clarifyToolName)` 并列出 2 到 4 个候选 `command_id`。
      5. 调用工具时只输出单个工具调用，不要同时调用多个工具，也不要输出多余正文。
      6. \(answerRule)
      """
  }

  /// 生成用于不支持 Function Calling 服务的 JSON 分类提示词（分类失败/协议错误与 no_match 严格分离）。
  public static func classificationSystemPrompt(
    candidates: [VoiceCommandAICandidate],
    localTimeContext: String
  ) -> String {
    let catalog = renderCandidateCatalog(candidates)
    return """
      你是 VoxKey 语音指令分类器。\(localTimeContext)

      以下是用户已配置并允许 AI 匹配的候选指令列表（仅能从中选择）：
      \(catalog)

      你必须仅返回一个合法的 JSON 对象，不要包含 Markdown 代码块或任何解释文字。允许的四种输出格式：
      1. 命中单条指令：
         {"decision":"select","command_id":"<候选UUID>","content":"<提取的指令内容，无则空字符串>","parameters":{"<参数名>":"<值>"}}
      2. 命中指令但缺少必填内容或参数（绝不猜测或编造）：
         {"decision":"missing_parameter","command_id":"<候选UUID>","missing_fields":["<字段名>"],"prompt":"<简短中文提示>"}
      3. 多条候选指令存在真实歧义：
         {"decision":"clarify","candidate_ids":["<UUID1>","<UUID2>"],"reason":"<简短说明>"}
      4. 没有合适指令（含普通提问、否定句如“不要打开微信”、询问操作方法如“怎么打开微信”）：
         {"decision":"no_match"}
      """
  }

  /// 仅做参数提取（用于本地触发词已选定指令，但包含 AI 提取参数的情况，绝不重新选指令）。
  public static func parameterExtractionSystemPrompt(
    command: VoiceCommand,
    localTimeContext: String
  ) -> String {
    let aiParams = command.parameters.filter { $0.source == .aiExtract }
    let schemaLines = aiParams.map { p -> String in
      var rangeNote = ""
      if let lo = p.minValue, let hi = p.maxValue {
        rangeNote = "，范围 \(lo)~\(hi)"
      } else if let lo = p.minValue {
        rangeNote = "，最小值 \(lo)"
      } else if let hi = p.maxValue {
        rangeNote = "，最大值 \(hi)"
      }
      let desc = p.description.trimmingCharacters(in: .whitespacesAndNewlines)
      let descPart = desc.isEmpty ? "" : "，说明：\(desc)"
      return
        "- `\(p.name)`（\(p.displayName)）：类型 \(p.type.title)，\(p.required ? "必填" : "可选")\(rangeNote)\(descPart)"
    }.joined(separator: "\n")

    return """
      你是精准的参数提取助手。\(localTimeContext)
      用户已经选定指令「\(command.name)」，请你只从用户语音转写中提取以下声明的参数，严禁猜测或编造未提及的值。

      需要提取的参数：
      \(schemaLines)

      仅输出合法 JSON 对象，格式为：
      {"parameters":{"<参数名>":"<提取到的值>"},"missing_fields":["<确实未提供的必填参数名>"]}
      数字请转为阿拉伯数字（例如“百分之三十”提取为 "30"）。如果用户未提供某参数，不要编造，放进 missing_fields 即可。
      """
  }

  /// 构建 OpenAI Chat Completions 兼容 `tools` JSON 定义（可直接编码进请求体）。
  public static func openAIToolsJSON(candidates: [VoiceCommandAICandidate]) -> [[String: Any]] {
    let allowedIDs = candidates.map(\.id.uuidString)
    return [
      [
        "type": "function",
        "function": [
          "name": executeToolName,
          "description": "当用户明确要求执行候选列表中的某一条语音指令且必填参数完整时调用。仅能选择允许列表内的 command_id。",
          "parameters": [
            "type": "object",
            "properties": [
              "command_id": [
                "type": "string",
                "enum": allowedIDs,
                "description": "命中的指令 UUID",
              ],
              "content": [
                "type": "string",
                "description": "去掉意图引导语后的核心指令内容（例如搜索关键词、要保存的灵感正文）；无内容时传空字符串",
              ],
              "parameters": [
                "type": "object",
                "description": "按指令声明的参数名提取的键值对（值统一转为字符串，数字转为阿拉伯数字）",
                "additionalProperties": ["type": "string"],
              ],
            ],
            "required": ["command_id"],
          ],
        ],
      ],
      [
        "type": "function",
        "function": [
          "name": clarifyToolName,
          "description": "当用户请求在多条候选指令之间存在真实歧义时调用，让用户选择。",
          "parameters": [
            "type": "object",
            "properties": [
              "candidate_ids": [
                "type": "array",
                "items": ["type": "string", "enum": allowedIDs],
                "minItems": 2,
                "description": "存在歧义的候选指令 UUID 列表",
              ],
              "reason": [
                "type": "string",
                "description": "简短说明为什么需要用户确认",
              ],
            ],
            "required": ["candidate_ids"],
          ],
        ],
      ],
      [
        "type": "function",
        "function": [
          "name": missingParamToolName,
          "description": "当用户明确指向某条指令，但缺少必填内容或必填参数时调用；绝不猜测参数。",
          "parameters": [
            "type": "object",
            "properties": [
              "command_id": [
                "type": "string",
                "enum": allowedIDs,
                "description": "命中的指令 UUID",
              ],
              "missing_fields": [
                "type": "array",
                "items": ["type": "string"],
                "description": "缺失的必填字段名称",
              ],
              "prompt": [
                "type": "string",
                "description": "给用户的简短中文补充提示，例如“还缺少搜索内容”",
              ],
            ],
            "required": ["command_id", "prompt"],
          ],
        ],
      ],
    ]
  }

  /// 构建 ChatGPT Responses API 兼容的函数工具定义（扁平结构）。
  public static func responsesAPIToolsJSON(
    candidates: [VoiceCommandAICandidate],
    includeWebSearch: Bool
  ) -> [[String: Any]] {
    let allowedIDs = candidates.map(\.id.uuidString)
    var tools: [[String: Any]] = []
    if includeWebSearch {
      tools.append([
        "type": "web_search",
        "external_web_access": true,
      ])
    }
    tools.append(contentsOf: [
      [
        "type": "function",
        "name": executeToolName,
        "description": "当用户明确要求执行候选列表中的某一条语音指令且必填参数完整时调用。仅能选择允许列表内的 command_id。",
        "parameters": [
          "type": "object",
          "properties": [
            "command_id": [
              "type": "string",
              "enum": allowedIDs,
              "description": "命中的指令 UUID",
            ],
            "content": [
              "type": "string",
              "description": "去掉意图引导语后的核心指令内容",
            ],
            "parameters": [
              "type": "object",
              "description": "按指令声明的参数名提取的键值对",
              "additionalProperties": ["type": "string"],
            ],
          ],
          "required": ["command_id"],
        ],
      ],
      [
        "type": "function",
        "name": clarifyToolName,
        "description": "当用户请求在多条候选指令之间存在真实歧义时调用。",
        "parameters": [
          "type": "object",
          "properties": [
            "candidate_ids": [
              "type": "array",
              "items": ["type": "string", "enum": allowedIDs],
              "description": "存在歧义的候选指令 UUID 列表",
            ],
            "reason": [
              "type": "string",
              "description": "简短说明",
            ],
          ],
          "required": ["candidate_ids"],
        ],
      ],
      [
        "type": "function",
        "name": missingParamToolName,
        "description": "当用户明确指向某条指令，但缺少必填内容或必填参数时调用。",
        "parameters": [
          "type": "object",
          "properties": [
            "command_id": [
              "type": "string",
              "enum": allowedIDs,
              "description": "命中的指令 UUID",
            ],
            "missing_fields": [
              "type": "array",
              "items": ["type": "string"],
              "description": "缺失的必填字段名称",
            ],
            "prompt": [
              "type": "string",
              "description": "给用户的简短中文补充提示",
            ],
          ],
          "required": ["command_id", "prompt"],
        ],
      ],
    ])
    return tools
  }

  /// 严格校验来自工具调用的模型结果：多工具调用、未知 ID、禁用/非 AI 候选、畸形 JSON 一律拒绝。
  public static func parseToolInvocations(
    _ invocations: [VoiceCommandToolInvocation],
    allowedCandidates: [VoiceCommandAICandidate]
  ) -> VoiceCommandAIDecision {
    guard !invocations.isEmpty else { return .noMatch }
    guard invocations.count == 1 else {
      return .protocolError("模型一次返回了多个指令调用，已出于安全拦截")
    }
    let allowedMap = Dictionary(allowedCandidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    guard allowedMap.count == allowedCandidates.count else {
      return .protocolError("候选指令标识重复，请检查指令配置")
    }
    let call = invocations[0]
    guard let data = call.argumentsJSON.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return .protocolError("无法解析模型返回的参数格式")
    }

    switch call.name {
    case executeToolName:
      guard let rawID = obj["command_id"] as? String,
        let uuid = UUID(uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines)),
        let candidate = allowedMap[uuid]
      else {
        return .protocolError("模型选择了不在允许列表中的指令，已拦截")
      }
      let content = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let rawParams = coerceStringDictionary(obj["parameters"])
      let declaredNames = Set(candidate.parameters.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) })
      let filteredParams = rawParams.filter { declaredNames.contains($0.key) }
      return .selectCommand(commandID: uuid, content: content, parameters: filteredParams)

    case clarifyToolName:
      let rawIDs = obj["candidate_ids"] as? [String] ?? []
      var validIDs: [UUID] = []
      var seen = Set<UUID>()
      for raw in rawIDs {
        if let uuid = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
          allowedMap[uuid] != nil,
          seen.insert(uuid).inserted
        {
          validIDs.append(uuid)
        }
      }
      guard validIDs.count >= 2 else {
        return .protocolError("模型返回了无效的候选指令歧义列表")
      }
      let reason = (obj["reason"] as? String ?? "有多条相近的语音指令，请选择要执行哪一条")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return .clarify(candidateIDs: validIDs, reason: reason.isEmpty ? "请选择要执行的指令" : reason)

    case missingParamToolName:
      guard let rawID = obj["command_id"] as? String,
        let uuid = UUID(uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines)),
        allowedMap[uuid] != nil
      else {
        return .protocolError("模型返回了未知指令的缺参提示")
      }
      let missing = (obj["missing_fields"] as? [String] ?? [])
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      let prompt = (obj["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return .missingParameter(
        commandID: uuid,
        missingFields: missing,
        prompt: prompt.isEmpty ? "指令缺少必要参数，请补充后再试" : prompt
      )

    default:
      return .protocolError("模型调用了未声明的工具「\(call.name)」")
    }
  }

  /// 解析兼容模式（无 Function Calling）下的受约束 JSON 分类响应。
  public static func parseClassificationJSON(
    _ rawText: String,
    allowedCandidates: [VoiceCommandAICandidate]
  ) -> VoiceCommandAIDecision {
    guard let obj = extractJSONObject(from: rawText) else {
      return .protocolError("指令匹配返回格式异常，请稍后重试")
    }
    guard let decision = (obj["decision"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    else {
      return .protocolError("指令匹配响应缺少 decision 字段")
    }
    let allowedMap = Dictionary(allowedCandidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    guard allowedMap.count == allowedCandidates.count else {
      return .protocolError("候选指令标识重复，请检查指令配置")
    }

    switch decision {
    case "no_match":
      return .noMatch

    case "select":
      guard let rawID = obj["command_id"] as? String,
        let uuid = UUID(uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines)),
        let candidate = allowedMap[uuid]
      else {
        return .protocolError("模型返回了不在允许范围内的指令标识")
      }
      let content = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let rawParams = coerceStringDictionary(obj["parameters"])
      let declaredNames = Set(candidate.parameters.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) })
      let filteredParams = rawParams.filter { declaredNames.contains($0.key) }
      return .selectCommand(commandID: uuid, content: content, parameters: filteredParams)

    case "clarify":
      let rawIDs = obj["candidate_ids"] as? [String] ?? []
      var validIDs: [UUID] = []
      var seen = Set<UUID>()
      for raw in rawIDs {
        if let uuid = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
          allowedMap[uuid] != nil,
          seen.insert(uuid).inserted
        {
          validIDs.append(uuid)
        }
      }
      guard validIDs.count >= 2 else {
        return .protocolError("模型返回的歧义候选数量不足或不在允许列表内")
      }
      let reason = (obj["reason"] as? String ?? "有多条相近指令，请选择")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return .clarify(candidateIDs: validIDs, reason: reason)

    case "missing_parameter":
      guard let rawID = obj["command_id"] as? String,
        let uuid = UUID(uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines)),
        allowedMap[uuid] != nil
      else {
        return .protocolError("模型返回了未知指令的缺参结果")
      }
      let missing = (obj["missing_fields"] as? [String] ?? [])
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      let prompt = (obj["prompt"] as? String ?? "缺少必要参数").trimmingCharacters(
        in: .whitespacesAndNewlines)
      return .missingParameter(commandID: uuid, missingFields: missing, prompt: prompt)

    default:
      return .protocolError("无法识别的指令匹配结果：\(decision)")
    }
  }

  /// 解析独立参数提取 JSON。
  public static func parseParameterExtractionJSON(
    _ rawText: String,
    allowedParameterNames: Set<String>
  ) -> Result<(parameters: [String: String], missingFields: [String]), VoiceCommandValidationError> {
    guard let obj = extractJSONObject(from: rawText) else {
      return .failure(.invalidCommandConfig("参数提取返回格式异常，请重试"))
    }
    let extracted = coerceStringDictionary(obj["parameters"]).filter {
      allowedParameterNames.contains($0.key)
    }
    let missing = (obj["missing_fields"] as? [String] ?? [])
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    return .success((extracted, missing))
  }

  private static func renderCandidateCatalog(_ candidates: [VoiceCommandAICandidate]) -> String {
    candidates.map { item -> String in
      var lines: [String] = []
      lines.append("- command_id: \(item.id.uuidString)")
      lines.append("  名称: \(item.name)")
      lines.append("  动作: \(item.actionType.title)")
      if !item.triggers.isEmpty {
        lines.append("  触发词: \(item.triggers.joined(separator: " / "))")
      }
      lines.append("  用途说明: \(item.description)")
      if item.requiresContent {
        lines.append("  必填内容: content（不能为空）")
      }
      if !item.parameters.isEmpty {
        let paramText = item.parameters.map { p -> String in
          let req = p.required ? "必填" : "可选"
          var bounds = ""
          if let lo = p.minValue, let hi = p.maxValue {
            bounds = "[\(lo)~\(hi)]"
          }
          return "\(p.name)(\(p.displayName),\(p.type.title),\(req)\(bounds))"
        }.joined(separator: "; ")
        lines.append("  声明参数: \(paramText)")
      }
      return lines.joined(separator: "\n")
    }.joined(separator: "\n")
  }

  private static func extractJSONObject(from raw: String) -> [String: Any]? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let direct = trimmed.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: direct) as? [String: Any]
    {
      return obj
    }
    guard let first = trimmed.firstIndex(of: "{"),
      let last = trimmed.lastIndex(of: "}"),
      first <= last
    else { return nil }
    let slice = String(trimmed[first...last])
    guard let data = slice.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return obj
  }

  private static func coerceStringDictionary(_ value: Any?) -> [String: String] {
    guard let dict = value as? [String: Any] else { return [:] }
    var out: [String: String] = [:]
    for (k, v) in dict {
      let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty else { continue }
      if let s = v as? String {
        out[key] = s
      } else if let b = v as? Bool {
        out[key] = b ? "true" : "false"
      } else if let n = v as? NSNumber {
        // Bool 在 Objective-C 中可能桥接为 NSNumber
        if CFGetTypeID(n) == CFBooleanGetTypeID() {
          out[key] = n.boolValue ? "true" : "false"
        } else {
          out[key] = n.stringValue
        }
      }
    }
    return out
  }
}
