import Combine
import Foundation

@MainActor
final class CodexAuthentication: ObservableObject {
  @Published private(set) var status = "正在检查登录状态…"
  @Published private(set) var isBusy = false
  @Published private(set) var isSignedIn = false

  func refresh() {
    guard let executable = Self.executableURL() else {
      status = "未找到 Codex CLI"
      isSignedIn = false
      return
    }
    Task {
      isSignedIn = await Self.signedIn(executable)
      status = isSignedIn ? "已通过 ChatGPT 登录" : "未通过 ChatGPT 登录"
    }
  }

  nonisolated static func signedIn(_ executable: URL) async -> Bool {
    await Task.detached {
      let child = Process()
      child.executableURL = executable
      child.arguments = ["login", "status"]
      child.environment = environment
      let output = Pipe()
      child.standardOutput = output
      child.standardError = output
      do { try child.run() } catch { return false }
      let data = output.fileHandleForReading.readDataToEndOfFile()
      child.waitUntilExit()
      return child.terminationStatus == 0
        && String(decoding: data, as: UTF8.self).localizedCaseInsensitiveContains("using ChatGPT")
    }.value
  }

  func signIn() {
    guard !isBusy else { return }
    guard let executable = Self.executableURL() else {
      status = "未找到 Codex CLI。请先安装 Codex。"
      return
    }
    isBusy = true
    status = "正在打开 ChatGPT 登录…"
    let process = Process()
    process.executableURL = executable
    process.arguments = ["login"]
    process.environment = Self.environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { [weak self] _ in
      Task { @MainActor in
        self?.isBusy = false
        self?.refresh()
      }
    }
    do { try process.run() } catch {
      isBusy = false
      status = "无法启动 ChatGPT 登录：\(error.localizedDescription)"
    }
  }

  nonisolated static let environment: [String: String] = {
    var values = ProcessInfo.processInfo.environment.filter {
      !["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN"].contains($0.key)
    }
    values["PATH"] = [
      "/opt/homebrew/bin", "/usr/local/bin", "/Users/\(NSUserName())/.local/bin",
      values["PATH"] ?? "",
    ].joined(separator: ":")
    return values
  }()

  nonisolated static func executableURL() -> URL? {
    ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "/Users/\(NSUserName())/.local/bin/codex"]
      .map(URL.init(fileURLWithPath:))
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
  }
}
