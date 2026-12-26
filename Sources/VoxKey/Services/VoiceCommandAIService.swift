import Foundation
import OSLog
import VoxKeyKit

private let aiRouterLogger = Logger(
  subsystem: "com.geekmai.VoxKey", category: "voice-commands")

protocol VoiceCommandAIRouting: Sendable {
  /// 当本地规则未命中时调用：支持工具调用的服务在一次请求中决策「调用指令 / 澄清歧义 / 缺参提示 / 直接流式回答」；
  /// 不支持工具调用的服务自动降级为 JSON 分类 + 按需流式回答。
  func routeOrAnswer(
    transcript: String,
    candidates: [VoiceCommandAICandidate],
    model: ResolvedVoiceCommandModel,
    allowDirectAnswerStream: Bool,
    onAnswerDelta: (@Sendable (String) -> Void)?
  ) async throws -> VoiceCommandAIDecision

  /// 本地规则已选定指令，仅提取该指令声明的 AI 参数（绝不重新分类或切换指令）。
  func extractParameters(
    transcript: String,
    command: VoiceCommand,
    model: ResolvedVoiceCommandModel
  ) async throws -> (parameters: [String: String], missingFields: [String])

  /// 直接走流式问答（用于无 AI 候选指令、歧义界面手动转问答、以及语音指令进入问答后的多轮追问）。
  func streamDirectAnswer(
    messages: [QuickAskMessage],
    model: ResolvedVoiceCommandModel,
    onDelta: (@Sendable (String) -> Void)?
  ) async throws -> String
}

struct LiveVoiceCommandAIRouter: VoiceCommandAIRouting {
  private static let toolsUnsupportedLock = NSLock()
  private nonisolated(unsafe) static var toolsUnsupportedKeys: Set<String> = []

  /// 国内服务直连 URLSession（绕过本地 HTTP 代理），严格保留 VoxKey 工程约定。
  private static let directSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    return URLSession(configuration: config)
  }()
  private static let proxiedSession = URLSession(configuration: .ephemeral)

  private static let deepSeekEndpoint = URL(string: "https://api.deepseek.com/chat/completions")!
  private static let chatGPTResponsesEndpoint = URL(
    string: "https://chatgpt.com/backend-api/codex/responses")!

  private static func isToolsUnsupported(_ cacheKey: String) -> Bool {
    toolsUnsupportedLock.withLock { toolsUnsupportedKeys.contains(cacheKey) }
  }

  private static func markToolsUnsupported(_ cacheKey: String) {
    toolsUnsupportedLock.withLock { _ = toolsUnsupportedKeys.insert(cacheKey) }
  }

  private static func session(for service: TextModelService) -> URLSession {
    switch service.provider {
    case .deepSeek, .doubaoArk:
      return directSession
    case .openAICompatible:
      return service.isLocalEndpoint ? directSession : proxiedSession
    }
  }

  func routeOrAnswer(
    transcript: String,
    candidates: [VoiceCommandAICandidate],
    model: ResolvedVoiceCommandModel,
    allowDirectAnswerStream: Bool,
    onAnswerDelta: (@Sendable (String) -> Void)?
  ) async throws -> VoiceCommandAIDecision {
    guard !candidates.isEmpty else {
      guard allowDirectAnswerStream else { return .noMatch }
      let answer = try await streamDirectAnswer(
        messages: QuickAskPrompts.conversationMessages(
          history: [], currentQuestion: transcript, currentFromVoice: true),
        model: model,
        onDelta: onAnswerDelta
      )
      return .directAnswer(answer)
    }

    switch model {
    case .unavailable(let reason):
      throw VoxError(reason)

    case .quickAsk(let service):
      switch service.provider {
      case .chatGPT:
        return try await routeWithChatGPT(
          service: service,
          transcript: transcript,
          candidates: candidates,
          allowDirectAnswerStream: allowDirectAnswerStream,
          onAnswerDelta: onAnswerDelta
        )
      case .deepSeek:
        let endpoint = Self.deepSeekEndpoint
        return try await routeWithOpenAIChatCompletions(
          url: endpoint,
          apiKey: service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
          requiresAPIKey: true,
          modelName: service.model.trimmingCharacters(in: .whitespacesAndNewlines),
          providerTitle: service.provider.title,
          session: Self.directSession,
          sendDisabledThinking: true,
          webSearchEnabled: service.enableWebSearch,
          transcript: transcript,
          candidates: candidates,
          allowDirectAnswerStream: allowDirectAnswerStream,
          onAnswerDelta: onAnswerDelta
        )
      }

    case .text(let service):
      let url = try Self.textServiceCompletionsURL(service)
      return try await routeWithOpenAIChatCompletions(
        url: url,
        apiKey: service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
        requiresAPIKey: service.requiresAPIKey,
        modelName: service.model.trimmingCharacters(in: .whitespacesAndNewlines),
        providerTitle: service.provider.title,
        session: Self.session(for: service),
        sendDisabledThinking: service.provider.sendsDisabledThinking,
        webSearchEnabled: false,
        transcript: transcript,
        candidates: candidates,
        allowDirectAnswerStream: allowDirectAnswerStream,
        onAnswerDelta: onAnswerDelta
      )
    }
  }

  func extractParameters(
    transcript: String,
    command: VoiceCommand,
    model: ResolvedVoiceCommandModel
  ) async throws -> (parameters: [String: String], missingFields: [String]) {
    let aiParams = command.parameters.filter { $0.source == .aiExtract }
    guard !aiParams.isEmpty else { return ([:], []) }
    let allowedNames = Set(aiParams.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) })
    let systemPrompt = VoiceCommandAIProtocol.parameterExtractionSystemPrompt(
      command: command,
      localTimeContext: QuickAskPrompts.localContext()
    )
    let userText = "用户语音转写：\n\(transcript)"

    let rawJSON = try await completeJSON(systemPrompt: systemPrompt, userText: userText, model: model)
    switch VoiceCommandAIProtocol.parseParameterExtractionJSON(
      rawJSON, allowedParameterNames: allowedNames)
    {
    case .success(let result):
      return result
    case .failure(let error):
      throw error
    }
  }

  func streamDirectAnswer(
    messages: [QuickAskMessage],
    model: ResolvedVoiceCommandModel,
    onDelta: (@Sendable (String) -> Void)?
  ) async throws -> String {
    switch model {
    case .unavailable(let reason):
      throw VoxError(reason)

    case .quickAsk(let service):
      return try await service.provider.makeAdapter().ask(
        service: service,
        messages: messages,
        onDelta: onDelta
      )

    case .text(let service):
      let url = try Self.textServiceCompletionsURL(service)
      return try await streamOpenAIChatAnswer(
        url: url,
        apiKey: service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
        requiresAPIKey: service.requiresAPIKey,
        modelName: service.model.trimmingCharacters(in: .whitespacesAndNewlines),
        providerTitle: service.provider.title,
        session: Self.session(for: service),
        sendDisabledThinking: service.provider.sendsDisabledThinking,
        systemPrompt: QuickAskPrompts.systemPrompt(webSearchEnabled: false),
        messages: messages,
        onDelta: onDelta
      )
    }
  }

  // MARK: - OpenAI-Compatible / DeepSeek Function Calling + Streaming Fusion

  private func routeWithOpenAIChatCompletions(
    url: URL,
    apiKey: String,
    requiresAPIKey: Bool,
    modelName: String,
    providerTitle: String,
    session: URLSession,
    sendDisabledThinking: Bool,
    webSearchEnabled: Bool,
    transcript: String,
    candidates: [VoiceCommandAICandidate],
    allowDirectAnswerStream: Bool,
    onAnswerDelta: (@Sendable (String) -> Void)?
  ) async throws -> VoiceCommandAIDecision {
    if requiresAPIKey && apiKey.isEmpty {
      throw VoxError("请先在模型服务中保存 \(providerTitle) API Key")
    }
    guard !modelName.isEmpty else {
      throw VoxError("请先填写 \(providerTitle) 模型名称")
    }

    let cacheKey = "\(url.absoluteString)|\(modelName)"
    if Self.isToolsUnsupported(cacheKey) || !allowDirectAnswerStream {
      return try await fallbackJSONClassification(
        url: url,
        apiKey: apiKey,
        modelName: modelName,
        providerTitle: providerTitle,
        session: session,
        sendDisabledThinking: sendDisabledThinking,
        transcript: transcript,
        candidates: candidates,
        allowDirectAnswerStream: allowDirectAnswerStream,
        onAnswerDelta: onAnswerDelta
      )
    }

    let systemPrompt = VoiceCommandAIProtocol.fusedSystemPrompt(
      candidates: candidates,
      localTimeContext: QuickAskPrompts.localContext(),
      webSearchEnabled: webSearchEnabled
    )
    let tools = VoiceCommandAIProtocol.openAIToolsJSON(candidates: candidates)

    func performToolStream(useDisabledThinking: Bool) async throws
      -> (URLSession.AsyncBytes, HTTPURLResponse)
    {
      var request = URLRequest(url: url, timeoutInterval: 90)
      request.httpMethod = "POST"
      if !apiKey.isEmpty {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
      }
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

      var payload: [String: Any] = [
        "model": modelName,
        "messages": [
          ["role": "system", "content": systemPrompt],
          ["role": "user", "content": transcript],
        ],
        "tools": tools,
        "tool_choice": "auto",
        "stream": true,
        "temperature": 0.1,
        "max_tokens": 4096,
      ]
      if useDisabledThinking {
        payload["thinking"] = ["type": "disabled"]
      }
      request.httpBody = try JSONSerialization.data(withJSONObject: payload)
      try Task.checkCancellation()
      let (bytes, response) = try await session.bytes(for: request)
      try Task.checkCancellation()
      guard let http = response as? HTTPURLResponse else {
        throw VoxError("\(providerTitle) 返回了无效响应")
      }
      return (bytes, http)
    }

    var (bytes, http) = try await performToolStream(useDisabledThinking: sendDisabledThinking)
    if http.statusCode == 400 && sendDisabledThinking {
      (bytes, http) = try await performToolStream(useDisabledThinking: false)
    }
    if http.statusCode == 400 {
      // 该端点或模型不支持 Function Calling，缓存降级标记并切换到兼容 JSON 分类路径。
      aiRouterLogger.info(
        "Model rejected Function Calling (HTTP 400); falling back to JSON classification for \(modelName, privacy: .public)"
      )
      Self.markToolsUnsupported(cacheKey)
      return try await fallbackJSONClassification(
        url: url,
        apiKey: apiKey,
        modelName: modelName,
        providerTitle: providerTitle,
        session: session,
        sendDisabledThinking: false,
        transcript: transcript,
        candidates: candidates,
        allowDirectAnswerStream: allowDirectAnswerStream,
        onAnswerDelta: onAnswerDelta
      )
    }
    guard (200..<300).contains(http.statusCode) else {
      var errData = Data()
      for try await b in bytes { errData.append(b) }
      throw Self.friendlyHTTPError(
        statusCode: http.statusCode, providerTitle: providerTitle, data: errData)
    }

    struct PartialToolCall {
      var name: String = ""
      var arguments: String = ""
    }

    var toolCallsByIndex: [Int: PartialToolCall] = [:]
    var answerText = ""

    for try await line in bytes.lines {
      try Task.checkCancellation()
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix("data:") else { continue }
      let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
      if payload.isEmpty || payload == "[DONE]" { continue }
      guard let data = payload.data(using: .utf8),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let choices = obj["choices"] as? [[String: Any]],
        let first = choices.first,
        let delta = first["delta"] as? [String: Any]
      else { continue }

      if let rawCalls = delta["tool_calls"] as? [[String: Any]] {
        for callObj in rawCalls {
          let idx = callObj["index"] as? Int ?? 0
          var existing = toolCallsByIndex[idx] ?? PartialToolCall()
          if let fn = callObj["function"] as? [String: Any] {
            if let namePiece = fn["name"] as? String {
              existing.name += namePiece
            }
            if let argPiece = fn["arguments"] as? String {
              existing.arguments += argPiece
            }
          }
          toolCallsByIndex[idx] = existing
        }
      }

      if toolCallsByIndex.isEmpty,
        let contentPiece = delta["content"] as? String, !contentPiece.isEmpty
      {
        answerText += contentPiece
        onAnswerDelta?(answerText)
      }
    }

    if !toolCallsByIndex.isEmpty {
      let ordered = toolCallsByIndex.keys.sorted().compactMap { idx -> VoiceCommandToolInvocation? in
        guard let item = toolCallsByIndex[idx], !item.name.isEmpty else { return nil }
        return VoiceCommandToolInvocation(name: item.name, argumentsJSON: item.arguments)
      }
      return VoiceCommandAIProtocol.parseToolInvocations(ordered, allowedCandidates: candidates)
    }

    let finalAnswer = answerText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !finalAnswer.isEmpty {
      return .directAnswer(finalAnswer)
    }
    return .noMatch
  }

  private func fallbackJSONClassification(
    url: URL,
    apiKey: String,
    modelName: String,
    providerTitle: String,
    session: URLSession,
    sendDisabledThinking: Bool,
    transcript: String,
    candidates: [VoiceCommandAICandidate],
    allowDirectAnswerStream: Bool,
    onAnswerDelta: (@Sendable (String) -> Void)?
  ) async throws -> VoiceCommandAIDecision {
    let systemPrompt = VoiceCommandAIProtocol.classificationSystemPrompt(
      candidates: candidates,
      localTimeContext: QuickAskPrompts.localContext()
    )

    func perform(useJSONFormat: Bool, useDisabledThinking: Bool) async throws
      -> (Data, HTTPURLResponse)
    {
      var request = URLRequest(url: url, timeoutInterval: 45)
      request.httpMethod = "POST"
      if !apiKey.isEmpty {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
      }
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      var payload: [String: Any] = [
        "model": modelName,
        "messages": [
          ["role": "system", "content": systemPrompt],
          ["role": "user", "content": transcript],
        ],
        "stream": false,
        "temperature": 0.0,
        "max_tokens": 512,
      ]
      if useDisabledThinking {
        payload["thinking"] = ["type": "disabled"]
      }
      if useJSONFormat {
        payload["response_format"] = ["type": "json_object"]
      }
      request.httpBody = try JSONSerialization.data(withJSONObject: payload)
      try Task.checkCancellation()
      let (data, response) = try await session.data(for: request)
      try Task.checkCancellation()
      guard let http = response as? HTTPURLResponse else {
        throw VoxError("\(providerTitle) 返回了无效响应")
      }
      return (data, http)
    }

    var (data, http) = try await perform(
      useJSONFormat: true, useDisabledThinking: sendDisabledThinking)
    if http.statusCode == 400 && sendDisabledThinking {
      (data, http) = try await perform(useJSONFormat: true, useDisabledThinking: false)
    }
    if http.statusCode == 400 {
      (data, http) = try await perform(useJSONFormat: false, useDisabledThinking: false)
    }
    guard (200..<300).contains(http.statusCode) else {
      throw Self.friendlyHTTPError(
        statusCode: http.statusCode, providerTitle: providerTitle, data: data)
    }

    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let choices = obj["choices"] as? [[String: Any]],
      let message = choices.first?["message"] as? [String: Any],
      let content = message["content"] as? String
    else {
      return .protocolError("\(providerTitle) 未返回可解析的匹配结果")
    }

    let decision = VoiceCommandAIProtocol.parseClassificationJSON(
      content, allowedCandidates: candidates)
    if case .noMatch = decision, allowDirectAnswerStream {
      let answer = try await streamOpenAIChatAnswer(
        url: url,
        apiKey: apiKey,
        requiresAPIKey: !apiKey.isEmpty,
        modelName: modelName,
        providerTitle: providerTitle,
        session: session,
        sendDisabledThinking: sendDisabledThinking,
        systemPrompt: QuickAskPrompts.systemPrompt(webSearchEnabled: false),
        messages: QuickAskPrompts.conversationMessages(
          history: [], currentQuestion: transcript, currentFromVoice: true),
        onDelta: onAnswerDelta
      )
      return .directAnswer(answer)
    }
    return decision
  }

  // MARK: - ChatGPT OAuth Responses API Function Calling + Streaming Fusion

  private func routeWithChatGPT(
    service: QuickAskService,
    transcript: String,
    candidates: [VoiceCommandAICandidate],
    allowDirectAnswerStream: Bool,
    onAnswerDelta: (@Sendable (String) -> Void)?
  ) async throws -> VoiceCommandAIDecision {
    let modelName = service.model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !modelName.isEmpty else { throw VoxError("请先选择 ChatGPT 模型") }
    guard let initialAuth = service.chatGPTAuth, initialAuth.isValid else {
      throw VoxError("请先在模型服务中登录 ChatGPT 订阅账号")
    }

    let auth = try await ChatGPTAuthService.refreshIfNeeded(
      session: initialAuth, serviceID: service.id)
    let cacheKey = "chatgpt-responses|\(modelName)"

    if !allowDirectAnswerStream || Self.isToolsUnsupported(cacheKey) {
      let sys = VoiceCommandAIProtocol.classificationSystemPrompt(
        candidates: candidates,
        localTimeContext: QuickAskPrompts.localContext()
      )
      let raw = try await completeJSONWithQuickAskService(
        service: service, systemPrompt: sys, userText: transcript)
      let decision = VoiceCommandAIProtocol.parseClassificationJSON(
        raw, allowedCandidates: candidates)
      if case .noMatch = decision, allowDirectAnswerStream {
        let answer = try await service.provider.makeAdapter().ask(
          service: service,
          messages: QuickAskPrompts.conversationMessages(
            history: [], currentQuestion: transcript, currentFromVoice: true),
          onDelta: onAnswerDelta
        )
        return .directAnswer(answer)
      }
      return decision
    }

    let instructions = VoiceCommandAIProtocol.fusedSystemPrompt(
      candidates: candidates,
      localTimeContext: QuickAskPrompts.localContext(),
      webSearchEnabled: service.enableWebSearch
    )
    let tools = VoiceCommandAIProtocol.responsesAPIToolsJSON(
      candidates: candidates,
      includeWebSearch: service.enableWebSearch
    )

    func perform(accessToken: String, accountID: String?, effort: String?, serviceTier: String?)
      async throws -> (URLSession.AsyncBytes, HTTPURLResponse)
    {
      var request = URLRequest(url: Self.chatGPTResponsesEndpoint, timeoutInterval: 120)
      request.httpMethod = "POST"
      request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
      request.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
      request.setValue(ChatGPTAuthService.originator, forHTTPHeaderField: "originator")
      if let accountID, !accountID.isEmpty {
        request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
      }
      var body: [String: Any] = [
        "model": modelName,
        "instructions": instructions,
        "input": ChatGPTQuickAskProviderAdapter.encodeResponsesInput([
          QuickAskMessage(role: .user, text: transcript)
        ]),
        "tools": tools,
        "store": false,
        "stream": true,
      ]
      if let effort {
        body["reasoning"] = ["effort": effort]
      }
      if let serviceTier {
        body["service_tier"] = serviceTier
      }
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
      try Task.checkCancellation()
      let (bytes, response) = try await Self.proxiedSession.bytes(for: request)
      try Task.checkCancellation()
      guard let http = response as? HTTPURLResponse else {
        throw VoxError("ChatGPT 返回了无效响应")
      }
      return (bytes, http)
    }

    func fallbackToJSONClassification() async throws -> VoiceCommandAIDecision {
      Self.markToolsUnsupported(cacheKey)
      let sys = VoiceCommandAIProtocol.classificationSystemPrompt(
        candidates: candidates,
        localTimeContext: QuickAskPrompts.localContext()
      )
      let raw = try await completeJSONWithQuickAskService(
        service: service, systemPrompt: sys, userText: transcript)
      let decision = VoiceCommandAIProtocol.parseClassificationJSON(
        raw, allowedCandidates: candidates)
      if case .noMatch = decision, allowDirectAnswerStream {
        let answer = try await service.provider.makeAdapter().ask(
          service: service,
          messages: QuickAskPrompts.conversationMessages(
            history: [], currentQuestion: transcript, currentFromVoice: true),
          onDelta: onAnswerDelta
        )
        return .directAnswer(answer)
      }
      return decision
    }

    var activeAuth = auth
    let initialTier: String? = service.enableFastMode ? "priority" : nil
    var (bytes, http) = try await perform(
      accessToken: activeAuth.accessToken,
      accountID: activeAuth.accountID,
      effort: service.reasoningEffort.rawValue,
      serviceTier: initialTier
    )
    if http.statusCode == 401,
      !activeAuth.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      activeAuth = try await ChatGPTAuthService.refresh(session: activeAuth, serviceID: service.id)
      (bytes, http) = try await perform(
        accessToken: activeAuth.accessToken,
        accountID: activeAuth.accountID,
        effort: service.reasoningEffort.rawValue,
        serviceTier: initialTier
      )
    }
    if http.statusCode == 400 {
      var errData = Data()
      for try await b in bytes { errData.append(b) }
      let errStr = String(decoding: errData, as: UTF8.self).lowercased()
      if errStr.contains("tool") || errStr.contains("function") || errStr.contains("schema")
        || errStr.contains("additionalproperties")
      {
        return try await fallbackToJSONClassification()
      }
      // 降级 reasoning / service_tier 重试一次
      (bytes, http) = try await perform(
        accessToken: activeAuth.accessToken,
        accountID: activeAuth.accountID,
        effort: nil,
        serviceTier: nil
      )
      if http.statusCode == 400 {
        return try await fallbackToJSONClassification()
      }
    }

    guard (200..<300).contains(http.statusCode) else {
      var errData = Data()
      for try await b in bytes { errData.append(b) }
      throw Self.friendlyHTTPError(
        statusCode: http.statusCode, providerTitle: "ChatGPT", data: errData)
    }

    var deltaText = ""
    var fallbackText = ""
    var invocations: [VoiceCommandToolInvocation] = []
    var inFlightCallNameByID: [String: String] = [:]
    var inFlightCallArgsByID: [String: String] = [:]

    for try await line in bytes.lines {
      try Task.checkCancellation()
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix("data:") else { continue }
      let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
      if payload.isEmpty || payload == "[DONE]" { continue }
      guard let jsonData = payload.data(using: .utf8),
        let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
      else { continue }

      let eventType = obj["type"] as? String ?? ""
      switch eventType {
      case "response.output_item.added":
        if let item = obj["item"] as? [String: Any],
          (item["type"] as? String) == "function_call"
        {
          let itemID = (item["id"] as? String) ?? (item["call_id"] as? String) ?? "0"
          if let name = item["name"] as? String {
            inFlightCallNameByID[itemID] = name
          }
        }
      case "response.function_call_arguments.delta":
        let itemID = (obj["item_id"] as? String) ?? "0"
        if let delta = obj["delta"] as? String {
          inFlightCallArgsByID[itemID, default: ""] += delta
        }
      case "response.output_item.done":
        if let item = obj["item"] as? [String: Any],
          (item["type"] as? String) == "function_call"
        {
          let itemID = (item["id"] as? String) ?? (item["call_id"] as? String) ?? "0"
          let name = (item["name"] as? String) ?? inFlightCallNameByID[itemID] ?? ""
          let args = (item["arguments"] as? String) ?? inFlightCallArgsByID[itemID] ?? ""
          if !name.isEmpty {
            invocations.append(VoiceCommandToolInvocation(name: name, argumentsJSON: args))
          }
        }
      case "response.output_text.delta":
        if invocations.isEmpty && inFlightCallNameByID.isEmpty,
          let piece = obj["delta"] as? String, !piece.isEmpty
        {
          deltaText += piece
          onAnswerDelta?(deltaText)
        }
      case "response.output_text.done":
        if let text = obj["text"] as? String, !text.isEmpty {
          fallbackText = text
        }
      case "response.completed":
        if let resp = obj["response"] as? [String: Any] {
          if let outputs = resp["output"] as? [[String: Any]] {
            if invocations.isEmpty {
              for item in outputs where (item["type"] as? String) == "function_call" {
                if let name = item["name"] as? String, !name.isEmpty {
                  let args = item["arguments"] as? String ?? "{}"
                  invocations.append(VoiceCommandToolInvocation(name: name, argumentsJSON: args))
                }
              }
            }
            if deltaText.isEmpty && fallbackText.isEmpty {
              let completedText = Self.extractCompletedResponseText(resp)
              if !completedText.isEmpty {
                fallbackText = completedText
              }
            }
          }
        }
      case "response.failed", "error":
        let errMsg =
          ((obj["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
          ?? (obj["error"] as? [String: Any])?["message"] as? String
          ?? (obj["message"] as? String)
          ?? "ChatGPT 请求失败"
        throw VoxError(errMsg)
      default:
        break
      }
    }

    if !invocations.isEmpty {
      return VoiceCommandAIProtocol.parseToolInvocations(invocations, allowedCandidates: candidates)
    }
    let finalAnswer = (deltaText.isEmpty ? fallbackText : deltaText).trimmingCharacters(
      in: .whitespacesAndNewlines)
    if !finalAnswer.isEmpty {
      return .directAnswer(finalAnswer)
    }
    return .noMatch
  }

  // MARK: - Helpers

  func completeJSON(systemPrompt: String, userText: String, model: ResolvedVoiceCommandModel) async throws -> String {
    switch model {
    case .unavailable(let reason):
      throw VoxError(reason)
    case .text(let service):
      return try await service.provider.makeAdapter().complete(
        service: service,
        systemPrompt: systemPrompt,
        userText: userText,
        options: TextCompletionOptions(temperature: 0.0, maxTokens: 512, jsonObject: true)
      )
    case .quickAsk(let service):
      return try await completeJSONWithQuickAskService(
        service: service,
        systemPrompt: systemPrompt,
        userText: userText
      )
    }
  }

  private func completeJSONWithQuickAskService(
    service: QuickAskService,
    systemPrompt: String,
    userText: String
  ) async throws -> String {
    switch service.provider {
    case .deepSeek:
      let tempTextService = TextModelService(
        name: service.displayTitle,
        provider: .deepSeek,
        apiKey: service.apiKey,
        model: service.model,
        baseURL: TextModelProvider.deepSeek.defaultBaseURL
      )
      return try await tempTextService.provider.makeAdapter().complete(
        service: tempTextService,
        systemPrompt: systemPrompt,
        userText: userText,
        options: TextCompletionOptions(temperature: 0.0, maxTokens: 512, jsonObject: true)
      )
    case .chatGPT:
      let combinedPrompt = """
        \(systemPrompt)

        ---
        \(userText)
        """
      var lightService = service
      lightService.enableWebSearch = false
      return try await lightService.provider.makeAdapter().ask(
        service: lightService,
        messages: [QuickAskMessage(role: .user, text: combinedPrompt)],
        onDelta: nil
      )
    }
  }

  private func streamOpenAIChatAnswer(
    url: URL,
    apiKey: String,
    requiresAPIKey: Bool,
    modelName: String,
    providerTitle: String,
    session: URLSession,
    sendDisabledThinking: Bool,
    systemPrompt: String,
    messages: [QuickAskMessage],
    onDelta: (@Sendable (String) -> Void)?
  ) async throws -> String {
    if requiresAPIKey && apiKey.isEmpty {
      throw VoxError("请先在模型服务中保存 \(providerTitle) API Key")
    }
    var payloadMessages: [[String: String]] = [["role": "system", "content": systemPrompt]]
    payloadMessages.append(
      contentsOf: messages.map { ["role": $0.role.rawValue, "content": $0.text] })

    func perform(useDisabledThinking: Bool) async throws
      -> (URLSession.AsyncBytes, HTTPURLResponse)
    {
      var request = URLRequest(url: url, timeoutInterval: 120)
      request.httpMethod = "POST"
      if !apiKey.isEmpty {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
      }
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
      var body: [String: Any] = [
        "model": modelName,
        "messages": payloadMessages,
        "stream": true,
        "temperature": 0.3,
        "max_tokens": 4096,
      ]
      if useDisabledThinking {
        body["thinking"] = ["type": "disabled"]
      }
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
      try Task.checkCancellation()
      let (bytes, response) = try await session.bytes(for: request)
      try Task.checkCancellation()
      guard let http = response as? HTTPURLResponse else {
        throw VoxError("\(providerTitle) 返回了无效响应")
      }
      return (bytes, http)
    }

    var (bytes, http) = try await perform(useDisabledThinking: sendDisabledThinking)
    if http.statusCode == 400 && sendDisabledThinking {
      (bytes, http) = try await perform(useDisabledThinking: false)
    }
    guard (200..<300).contains(http.statusCode) else {
      var errData = Data()
      for try await b in bytes { errData.append(b) }
      throw Self.friendlyHTTPError(
        statusCode: http.statusCode, providerTitle: providerTitle, data: errData)
    }

    var accumulated = ""
    for try await line in bytes.lines {
      try Task.checkCancellation()
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix("data:") else { continue }
      let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
      if payload.isEmpty || payload == "[DONE]" { continue }
      if let data = payload.data(using: .utf8),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let choices = obj["choices"] as? [[String: Any]],
        let delta = choices.first?["delta"] as? [String: Any],
        let piece = delta["content"] as? String, !piece.isEmpty
      {
        accumulated += piece
        onDelta?(accumulated)
      }
    }
    let final = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !final.isEmpty else {
      throw VoxError("\(providerTitle) 没有返回回答内容")
    }
    return final
  }

  private static func textServiceCompletionsURL(_ service: TextModelService) throws -> URL {
    guard let base = service.resolvedBaseURL else {
      throw VoxError("请填写有效的 \(service.provider.title) 接口地址")
    }
    let trimmedPath = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if trimmedPath.lowercased().hasSuffix("/chat/completions") {
      return base
    }
    guard let url = URL(string: "\(trimmedPath)/chat/completions") else {
      throw VoxError("无法构造 \(service.provider.title) 请求地址")
    }
    return url
  }

  private static func extractCompletedResponseText(_ response: [String: Any]) -> String {
    if let direct = response["output_text"] as? String {
      let trimmed = direct.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { return trimmed }
    }
    guard let outputs = response["output"] as? [[String: Any]] else { return "" }
    var parts: [String] = []
    for item in outputs {
      guard let contents = item["content"] as? [[String: Any]] else { continue }
      for content in contents {
        if let text = content["text"] as? String, !text.isEmpty {
          parts.append(text)
        }
      }
    }
    return parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func friendlyHTTPError(
    statusCode: Int,
    providerTitle: String,
    data: Data
  ) -> VoxError {
    let detail: String? = {
      guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
      }
      if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
        return msg
      }
      return (obj["detail"] as? String) ?? (obj["message"] as? String)
    }()
    switch statusCode {
    case 401:
      return VoxError("\(providerTitle) 登录凭证或 API Key 无效，请检查模型服务配置")
    case 403:
      return VoxError("\(providerTitle) 没有访问权限（403）" + (detail.map { "：\($0)" } ?? ""))
    case 429:
      return VoxError("\(providerTitle) 请求过于频繁，请稍后重试（429）")
    default:
      return VoxError(
        "\(providerTitle) 请求失败（\(statusCode)）" + (detail.map { "：\($0)" } ?? ""))
    }
  }
}
