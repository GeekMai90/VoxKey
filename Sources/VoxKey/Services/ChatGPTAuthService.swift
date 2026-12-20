import AppKit
import CryptoKit
import Foundation
import Network
import Security

enum ChatGPTAuthService {
  static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
  static let authorizeURL = URL(string: "https://auth.openai.com/oauth/authorize")!
  static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!
  static let callbackPort: UInt16 = 1455
  static let callbackPath = "/auth/callback"
  static let redirectURI = "http://localhost:\(callbackPort)\(callbackPath)"
  static let scope = "openid profile email offline_access"
  static let originator = "codex_cli_rs"

  private static let session = URLSession(configuration: .ephemeral)

  private struct TokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    let expiresIn: Int?

    enum CodingKeys: String, CodingKey {
      case accessToken = "access_token"
      case refreshToken = "refresh_token"
      case idToken = "id_token"
      case expiresIn = "expires_in"
    }
  }

  private struct TokenErrorResponse: Decodable {
    let error: String?
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
      case error
      case errorDescription = "error_description"
    }
  }

  static func signIn() async throws -> ChatGPTAuthSession {
    let verifier = generateCodeVerifier()
    let challenge = codeChallenge(for: verifier)
    let state = randomBase64URL(byteCount: 24)

    var components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
    components.queryItems = [
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "client_id", value: clientID),
      URLQueryItem(name: "redirect_uri", value: redirectURI),
      URLQueryItem(name: "scope", value: scope),
      URLQueryItem(name: "code_challenge", value: challenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "id_token_add_organizations", value: "true"),
      URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "originator", value: originator),
    ]
    guard let url = components.url else {
      throw VoxError("无法构造 ChatGPT 登录地址")
    }

    let callbackServer = LoopbackCallbackServer(port: callbackPort, expectedPath: callbackPath)
    let code = try await callbackServer.waitForCode(expectedState: state) {
      await MainActor.run {
        _ = NSWorkspace.shared.open(url)
      }
    }

    return try await exchangeCode(code, verifier: verifier)
  }

  static func refreshIfNeeded(
    session: ChatGPTAuthSession,
    serviceID: UUID?
  ) async throws -> ChatGPTAuthSession {
    guard session.needsRefresh else { return session }
    return try await refresh(session: session, serviceID: serviceID)
  }

  static func refresh(
    session: ChatGPTAuthSession,
    serviceID: UUID?
  ) async throws -> ChatGPTAuthSession {
    let refreshToken = session.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !refreshToken.isEmpty else {
      throw VoxError("ChatGPT 登录已过期，请在模型服务中重新登录")
    }

    let updated = try await requestToken(params: [
      ("grant_type", "refresh_token"),
      ("refresh_token", refreshToken),
      ("client_id", clientID),
    ], fallbackRefreshToken: refreshToken, fallbackEmail: session.email,
      fallbackAccountID: session.accountID, fallbackPlanType: session.planType)

    if let serviceID {
      AIServiceStore.updateQuickAskAuth(serviceID: serviceID, session: updated)
    }
    return updated
  }

  private static func exchangeCode(_ code: String, verifier: String) async throws
    -> ChatGPTAuthSession
  {
    try await requestToken(params: [
      ("grant_type", "authorization_code"),
      ("code", code),
      ("redirect_uri", redirectURI),
      ("client_id", clientID),
      ("code_verifier", verifier),
    ])
  }

  private static func requestToken(
    params: [(String, String)],
    fallbackRefreshToken: String? = nil,
    fallbackEmail: String? = nil,
    fallbackAccountID: String? = nil,
    fallbackPlanType: String? = nil
  ) async throws -> ChatGPTAuthSession {
    var request = URLRequest(url: tokenURL, timeoutInterval: 30)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = formEncodedBody(params)

    try Task.checkCancellation()
    let (data, response) = try await Self.session.data(for: request)
    try Task.checkCancellation()

    guard let http = response as? HTTPURLResponse else {
      throw VoxError("ChatGPT 鉴权服务返回了无效响应")
    }
    guard (200..<300).contains(http.statusCode) else {
      let err = try? JSONDecoder().decode(TokenErrorResponse.self, from: data)
      let detail = err?.errorDescription ?? err?.error
      throw VoxError("ChatGPT 鉴权失败（\(http.statusCode)）" + (detail.map { "：\($0)" } ?? ""))
    }

    let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
    let expiresIn = TimeInterval(decoded.expiresIn ?? 3600)
    let accessClaims = decodeJWTClaims(decoded.accessToken)
    let idClaims = decoded.idToken.flatMap(decodeJWTClaims)

    let authObject =
      (accessClaims?["https://api.openai.com/auth"] as? [String: Any])
      ?? (idClaims?["https://api.openai.com/auth"] as? [String: Any])
    let profileObject =
      (accessClaims?["https://api.openai.com/profile"] as? [String: Any])
      ?? (idClaims?["https://api.openai.com/profile"] as? [String: Any])

    let accountID =
      (authObject?["chatgpt_account_id"] as? String)
      ?? fallbackAccountID
    let planType =
      (authObject?["chatgpt_plan_type"] as? String)
      ?? fallbackPlanType
    let email =
      (idClaims?["email"] as? String)
      ?? (profileObject?["email"] as? String)
      ?? (accessClaims?["email"] as? String)
      ?? fallbackEmail

    return ChatGPTAuthSession(
      accessToken: decoded.accessToken,
      refreshToken: decoded.refreshToken ?? fallbackRefreshToken ?? "",
      expiresAt: Date().addingTimeInterval(expiresIn),
      accountID: accountID,
      email: email,
      planType: planType
    )
  }

  private static func formEncodedBody(_ params: [(String, String)]) -> Data {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "+&=/?#")
    let body = params.map { key, value in
      let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
      let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
      return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(body.utf8)
  }

  private static func generateCodeVerifier() -> String {
    randomBase64URL(byteCount: 32)
  }

  private static func codeChallenge(for verifier: String) -> String {
    let digest = SHA256.hash(data: Data(verifier.utf8))
    return base64URL(Data(digest))
  }

  private static func randomBase64URL(byteCount: Int) -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    return base64URL(Data(bytes))
  }

  private static func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  static func decodeJWTClaims(_ jwt: String) -> [String: Any]? {
    let parts = jwt.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var base64 = String(parts[1])
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = base64.count % 4
    if remainder != 0 {
      base64 += String(repeating: "=", count: 4 - remainder)
    }
    guard let data = Data(base64Encoded: base64),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return json
  }
}

private final class LoopbackCallbackServer: @unchecked Sendable {
  private let port: UInt16
  private let expectedPath: String
  private let queue = DispatchQueue(label: "com.geekmai.VoxKey.chatgpt-oauth")
  private let lock = NSLock()
  private var listener: NWListener?
  private var continuation: CheckedContinuation<String, Error>?
  private var finished = false
  private var expectedState = ""

  init(port: UInt16, expectedPath: String) {
    self.port = port
    self.expectedPath = expectedPath
  }

  func waitForCode(
    expectedState: String,
    onReady: @escaping @Sendable () async -> Void
  ) async throws -> String {
    self.expectedState = expectedState
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        startListener(onReady: onReady)
      }
    } onCancel: {
      self.finish(with: .failure(CancellationError()))
    }
  }

  private func startListener(onReady: @escaping @Sendable () async -> Void) {
    do {
      guard let nwPort = NWEndpoint.Port(rawValue: port) else {
        finish(with: .failure(VoxError("本地回调端口 \(port) 无效")))
        return
      }
      let params = NWParameters.tcp
      params.allowLocalEndpointReuse = true
      let listener = try NWListener(using: params, on: nwPort)
      lock.lock()
      self.listener = listener
      lock.unlock()

      listener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          Task { await onReady() }
        case .failed(let error):
          self.finish(
            with: .failure(
              VoxError(
                "本地登录回调端口 \(self.port) 启动失败（可能被其他程序占用）：\(error.localizedDescription)")))
        default:
          break
        }
      }

      listener.newConnectionHandler = { [weak self] connection in
        self?.handle(connection)
      }

      listener.start(queue: queue)

      queue.asyncAfter(deadline: .now() + 300) { [weak self] in
        self?.finish(with: .failure(VoxError("ChatGPT 登录超时，请重试")))
      }
    } catch {
      finish(
        with: .failure(
          VoxError("无法启动本地登录回调服务（端口 \(port)）：\(error.localizedDescription)")))
    }
  }

  private func handle(_ connection: NWConnection) {
    connection.start(queue: queue)
    connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
      [weak self] data, _, _, error in
      guard let self else {
        connection.cancel()
        return
      }
      guard error == nil, let data, let raw = String(data: data, encoding: .utf8) else {
        connection.cancel()
        return
      }

      let requestLine = raw.components(separatedBy: "\r\n").first ?? ""
      let parts = requestLine.split(separator: " ")
      guard parts.count >= 2 else {
        self.sendHTML(connection, status: "400 Bad Request", title: "无效请求", body: "请返回 VoxKey 重试。")
        return
      }

      let target = String(parts[1])
      guard let components = URLComponents(string: "http://localhost\(target)"),
        components.path == self.expectedPath
      else {
        self.sendHTML(connection, status: "404 Not Found", title: "未找到回调路径", body: "请返回 VoxKey。")
        return
      }

      let items = Dictionary(
        uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })

      if let oauthError = items["error"], !oauthError.isEmpty {
        let description = items["error_description"] ?? oauthError
        self.sendHTML(
          connection, status: "400 Bad Request", title: "登录未完成",
          body: "授权返回错误：\(description)。请关闭此页面并返回 VoxKey。")
        self.finish(with: .failure(VoxError("ChatGPT 授权失败：\(description)")))
        return
      }

      guard items["state"] == self.expectedState else {
        self.sendHTML(
          connection, status: "400 Bad Request", title: "状态校验失败",
          body: "安全校验不匹配，请关闭此页面并在 VoxKey 中重新发起登录。")
        self.finish(with: .failure(VoxError("ChatGPT 登录状态校验失败，请重试")))
        return
      }

      guard let code = items["code"], !code.isEmpty else {
        self.sendHTML(
          connection, status: "400 Bad Request", title: "缺少授权码",
          body: "未收到授权码，请关闭此页面并在 VoxKey 中重试。")
        self.finish(with: .failure(VoxError("未收到 ChatGPT 授权码")))
        return
      }

      self.sendHTML(
        connection, status: "200 OK", title: "登录成功",
        body: "ChatGPT 订阅账号已完成授权，现在可以关闭此标签页并返回 VoxKey。")
      self.finish(with: .success(code))
    }
  }

  private func sendHTML(_ connection: NWConnection, status: String, title: String, body: String) {
    let html = """
      <!doctype html>
      <html lang="zh-CN">
      <head>
        <meta charset="utf-8" />
        <title>VoxKey · \(title)</title>
        <style>
          body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; display: flex; align-items: center; justify-content: center; min-height: 100vh; margin: 0; background: #f5f5f7; color: #1d1d1f; }
          .card { background: #fff; padding: 32px 36px; border-radius: 16px; box-shadow: 0 8px 28px rgba(0,0,0,0.08); max-width: 420px; text-align: center; }
          h1 { font-size: 20px; margin: 0 0 10px; }
          p { font-size: 14px; color: #515154; line-height: 1.6; margin: 0; }
        </style>
      </head>
      <body>
        <div class="card">
          <h1>\(title)</h1>
          <p>\(body)</p>
        </div>
      </body>
      </html>
      """
    let bodyData = Data(html.utf8)
    let header =
      "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
    var payload = Data(header.utf8)
    payload.append(bodyData)
    connection.send(
      content: payload,
      completion: .contentProcessed { _ in
        connection.cancel()
      })
  }

  private func finish(with result: Result<String, Error>) {
    lock.lock()
    guard !finished else {
      lock.unlock()
      return
    }
    finished = true
    let cont = continuation
    continuation = nil
    let activeListener = listener
    listener = nil
    lock.unlock()

    activeListener?.cancel()
    cont?.resume(with: result)
  }
}
