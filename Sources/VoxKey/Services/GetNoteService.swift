import Foundation
import VoxKeyKit

/// 得到大脑（Get 笔记）OpenAPI 原生直连客户端：
/// `POST https://openapi.biji.com/open/api/v1/resource/note/save`
enum GetNoteService {
  private static let saveEndpoint = URL(
    string: "https://openapi.biji.com/open/api/v1/resource/note/save")!

  /// 国内服务直连，绕过本地 HTTP 代理，避免代理干扰。
  private static let directSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 30
    return URLSession(configuration: config)
  }()

  static func deriveTitle(from content: String) -> String {
    let firstLine =
      content
      .split(whereSeparator: \.isNewline)
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty } ?? content.trimmingCharacters(in: .whitespacesAndNewlines)
    if firstLine.count <= 18 {
      return firstLine
    }
    return String(firstLine.prefix(18)) + "…"
  }

  /// 调用已配置的 AI 大模型，根据笔记正文提炼一个简短清晰的标题（6～16 字）。
  /// 若正文很短（≤10 字）、未配置模型或请求超时/失败，则自动回退到本地截取，绝不阻塞笔记保存。
  static func generateSmartTitle(for content: String) async -> String {
    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > 10 else {
      return deriveTitle(from: trimmed)
    }

    let settings = (try? AIServiceStore.load()) ?? .defaults
    let systemPrompt = """
      你是一个笔记标题提炼助手。请根据用户口述的笔记正文，提炼一个简短、准确、自然的中文标题。
      要求：
      1. 长度严格控制在 6 到 16 个字之间，概括核心主题，不要写成一整句话。
      2. 直接输出标题本身，不要加引号、书名号、序号、“标题：”前缀或句末标点。
      3. 忠实于原文内容，不要编造正文中没有的信息。
      """

    do {
      let rawTitle: String? = try await withThrowingTaskGroup(of: String?.self) { group in
        group.addTask {
          try await requestTitleFromAI(
            settings: settings, systemPrompt: systemPrompt, content: trimmed)
        }
        group.addTask {
          try await Task.sleep(for: .seconds(8))
          return nil
        }
        let first = try await group.next() ?? nil
        group.cancelAll()
        return first
      }
      if let rawTitle, let cleaned = sanitizeTitle(rawTitle) {
        return cleaned
      }
    } catch {
      // 标题生成失败或超时时静默回退到本地截取，确保笔记仍能成功保存。
    }
    return deriveTitle(from: trimmed)
  }

  private static func requestTitleFromAI(
    settings: AIServiceSettings,
    systemPrompt: String,
    content: String
  ) async throws -> String? {
    // 优先使用快速文本润色模型（如 DeepSeek / 火山方舟），延迟低且不触发联网搜索；
    // 若未配置文本模型，再回退到语音指令模型 / 快速问答模型。
    if let textService = settings.activeTextService {
      let hasKey =
        !textService.requiresAPIKey
        || !textService.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      if hasKey {
        return try await textService.provider.makeAdapter().complete(
          service: textService,
          systemPrompt: systemPrompt,
          userText: content,
          options: TextCompletionOptions(temperature: 0.2, maxTokens: 48, jsonObject: false)
        )
      }
    }

    switch settings.resolvedVoiceCommandModel() {
    case .text(let textService):
      return try await textService.provider.makeAdapter().complete(
        service: textService,
        systemPrompt: systemPrompt,
        userText: content,
        options: TextCompletionOptions(temperature: 0.2, maxTokens: 48, jsonObject: false)
      )
    case .quickAsk(var qaService):
      qaService.enableWebSearch = false
      let prompt = """
        \(systemPrompt)

        笔记正文：
        \(content)
        """
      return try await qaService.provider.makeAdapter().ask(
        service: qaService,
        messages: [QuickAskMessage(role: .user, text: prompt)],
        onDelta: nil
      )
    case .unavailable:
      return nil
    }
  }

  private static func sanitizeTitle(_ raw: String) -> String? {
    let firstLine =
      raw
      .split(whereSeparator: \.isNewline)
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty } ?? ""
    var s = firstLine
    for prefix in ["标题：", "标题:", "主题：", "主题:", "Title:", "title:"] {
      if s.hasPrefix(prefix) {
        s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    let wrappers = CharacterSet(charactersIn: "\"'“”‘’《》【】[]「」『』` ")
    s = s.trimmingCharacters(in: wrappers)
    s = VoiceCommandMatcher.stripTrailingPunctuation(s)
    s = s.trimmingCharacters(in: wrappers)
    guard !s.isEmpty else { return nil }
    if s.count > 22 {
      return String(s.prefix(22))
    }
    return s
  }

  static func savePlainTextNote(
    content: String,
    title: String,
    apiKey: String,
    clientID: String,
    tags: [String],
    topicID: String
  ) async throws -> String {
    let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedContent.isEmpty else {
      throw VoxError("请说出要记录的笔记内容")
    }
    let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty, !trimmedClientID.isEmpty else {
      throw VoxError("请先在「记录到得到大脑」指令中填写 API Key 和 X-Client-ID")
    }

    var body: [String: Any] = [
      "note_type": "plain_text",
      "title": title,
      "content": trimmedContent,
    ]
    let cleanedTags = tags
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    if !cleanedTags.isEmpty {
      body["tags"] = cleanedTags
    }
    let trimmedTopic = topicID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedTopic.isEmpty {
      body["topic_id"] = trimmedTopic
    }

    var request = URLRequest(url: saveEndpoint, timeoutInterval: 20)
    request.httpMethod = "POST"
    request.setValue(trimmedKey, forHTTPHeaderField: "Authorization")
    request.setValue(trimmedClientID, forHTTPHeaderField: "X-Client-ID")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    try Task.checkCancellation()
    let (data, response) = try await directSession.data(for: request)
    try Task.checkCancellation()

    guard let http = response as? HTTPURLResponse else { throw SaveError.uncertain }
    return try validatedNoteID(status: http.statusCode, data: data)
  }

  enum SaveError: Error, Equatable {
    case rejected, credentials, rateLimited, uncertain
  }

  // 文字笔记是同步接口。只认明确成功的笔记 ID，不把网关 HTML 或异步任务当成成功。
  static func validatedNoteID(status: Int, data: Data) throws -> String {
    switch status {
    case 401, 403: throw SaveError.credentials
    case 429: throw SaveError.rateLimited
    case 408: throw SaveError.uncertain
    case 400..<500: throw SaveError.rejected
    case 200..<300: break
    default: throw SaveError.uncertain
    }
    struct Receipt: Decodable {
      let success: Bool
      struct Payload: Decodable {
        let note_id: String
        enum CodingKeys: CodingKey { case note_id }
        init(from decoder: Decoder) throws {
          let c = try decoder.container(keyedBy: CodingKeys.self)
          if let string = try? c.decode(String.self, forKey: .note_id) {
            note_id = string
          } else {
            note_id = String(try c.decode(Int64.self, forKey: .note_id))
          }
        }
      }
      let data: Payload?
    }
    guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else {
      throw SaveError.uncertain
    }
    guard receipt.success else { throw SaveError.rejected }
    guard let id = receipt.data?.note_id, let value = Int64(id), value > 0 else {
      throw SaveError.uncertain
    }
    return id
  }
}
