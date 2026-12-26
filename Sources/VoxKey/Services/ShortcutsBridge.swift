import Foundation
import OSLog

private let shortcutsLogger = Logger(
  subsystem: "com.geekmai.VoxKey", category: "voice-commands")

struct ShortcutItem: Identifiable, Hashable, Sendable {
  let id: String  // Apple Shortcuts UUID identifier
  let name: String
  let folder: String  // 空字符串表示未归类/全部
}

struct ShortcutsCatalogSnapshot: Equatable, Sendable {
  let folders: [String]
  let items: [ShortcutItem]
  let fetchedAt: Date
}

enum SubprocessOutcome: Equatable, Sendable {
  case exited(exitCode: Int32, stdout: String, stderr: String, truncated: Bool)
  case timedOut(stdout: String, stderr: String)
  case cancelled
  case launchFailed(String)
}

/// 线程安全、支持超时、取消与输出大小限制的后台子进程执行器。
/// 持续排空 stdout 与 stderr 管道，避免大输出触发管道写满死锁。
enum SubprocessRunner {
  static let maxCapturedBytes = 256 * 1024

  // 使用非阻塞管道。即使脚本主进程退出，孙进程仍可能持有输出端，不能调用 readToEnd。
  private struct Output {
    let handle: FileHandle
    var data = Data()
    var eof = false
    var truncated = false

    mutating func drain(_ buffer: inout [UInt8]) throws -> Bool {
      guard !eof else { return false }
      let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
      if count == 0 { eof = true; return false }
      if count < 0 {
        if errno == EAGAIN || errno == EINTR { return false }
        throw POSIXError(.EIO)
      }
      let kept = min(maxCapturedBytes - data.count, count)
      data.append(contentsOf: buffer.prefix(kept))
      if kept < count { truncated = true }
      return true
    }
    var text: String { String(decoding: data, as: UTF8.self) }
  }

  static func run(
    executablePath: String,
    arguments: [String],
    stdinText: String? = nil,
    timeoutSeconds: Double = 30
  ) async -> SubprocessOutcome {
    guard !Task.isCancelled else { return .cancelled }
    let deadline = ContinuousClock.now + .seconds(max(1, min(timeoutSeconds, 300)))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    let input = stdinText == nil ? nil : Pipe()
    if let input { process.standardInput = input } else { process.standardInput = FileHandle.nullDevice }
    let writer = input?.fileHandleForWriting
    var stdout = Output(handle: out.fileHandleForReading)
    var stderr = Output(handle: err.fileHandleForReading)
    defer {
      try? writer?.close()
      try? stdout.handle.close()
      try? stderr.handle.close()
    }
    for handle in [stdout.handle, stderr.handle, writer].compactMap({ $0 }) {
      let fd = handle.fileDescriptor
      guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) != -1 else {
        return .launchFailed("无法设置脚本管道")
      }
    }
    if let writer { _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) }
    do { try process.run() } catch { return .launchFailed("无法启动进程：\\(error.localizedDescription)") }
    let bytes = Data((stdinText ?? "").utf8)
    var sent = 0
    var closed = writer == nil
    var buffer = [UInt8](repeating: 0, count: 32768)
    do {
      while !Task.isCancelled && ContinuousClock.now < deadline {
        let gotOut = try stdout.drain(&buffer)
        let gotErr = try stderr.drain(&buffer)
        if stdout.eof && stderr.eof && !process.isRunning {
          return .exited(exitCode: process.terminationStatus, stdout: stdout.text, stderr: stderr.text,
            truncated: stdout.truncated || stderr.truncated)
        }
        if !closed, let writer {
          if sent < bytes.count {
            let n = bytes.withUnsafeBytes { raw in
              Darwin.write(writer.fileDescriptor, raw.baseAddress!.advanced(by: sent), min(4096, bytes.count - sent))
            }
            if n > 0 { sent += n }
            if n < 0 && errno != EAGAIN && errno != EINTR { closed = true }
          }
          if sent == bytes.count || closed { try? writer.close(); closed = true }
        }
        if !gotOut && !gotErr { try await Task.sleep(for: .milliseconds(8)) }
      }
    } catch {
      if process.isRunning { process.terminate() }
      if !Task.isCancelled { return .launchFailed("读取脚本输出失败") }
    }
    if process.isRunning {
      process.terminate()
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      }
    }
    return Task.isCancelled ? .cancelled : .timedOut(stdout: stdout.text, stderr: stderr.text)
  }
}

enum ShortcutRunResult: Equatable, Sendable {
  case completed(output: String?)
  case failed(message: String)
  case timedOut
  case cancelled
}

/// 苹果快捷指令（`/usr/bin/shortcuts`）原生桥接层：枚举、文件夹筛选、标识符校验与文件传参执行。
enum ShortcutsBridge {
  static let executablePath = "/usr/bin/shortcuts"
  private static let cacheLock = NSLock()
  private nonisolated(unsafe) static var cachedCatalog: ShortcutsCatalogSnapshot?

  /// 解析 `shortcuts list --show-identifiers` 的单行输出（格式：`名称 (UUID)`）。
  /// 即使快捷指令名称自身包含括号，也严格匹配末尾括号内的标识。
  static func parseShortcutLine(_ line: String, folder: String = "") -> ShortcutItem? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard trimmed.hasSuffix(")"), let openIdx = trimmed.lastIndex(of: "(") else {
      return nil
    }
    let idStart = trimmed.index(after: openIdx)
    let idEnd = trimmed.index(before: trimmed.endIndex)
    guard idStart < idEnd else { return nil }
    let identifier = String(trimmed[idStart..<idEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
    let name = String(trimmed[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !identifier.isEmpty, !name.isEmpty else { return nil }
    return ShortcutItem(id: identifier, name: name, folder: folder)
  }

  static func fetchCatalog(forceRefresh: Bool = false) async throws -> ShortcutsCatalogSnapshot {
    if !forceRefresh,
      let cached = cacheLock.withLock({ cachedCatalog }),
      Date().timeIntervalSince(cached.fetchedAt) < 30
    {
      return cached
    }

    let allOutcome = await SubprocessRunner.run(
      executablePath: executablePath,
      arguments: ["list", "--show-identifiers"],
      timeoutSeconds: 12
    )
    guard case .exited(let code, let stdout, let stderr, _) = allOutcome else {
      throw VoxError("读取本机快捷指令列表超时或失败，请检查系统「快捷指令」状态")
    }
    guard code == 0 else {
      let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw VoxError("无法获取本机快捷指令列表" + (detail.isEmpty ? "" : "：\(detail)"))
    }

    let foldersOutcome = await SubprocessRunner.run(
      executablePath: executablePath,
      arguments: ["list", "--folders"],
      timeoutSeconds: 10
    )
    var folders: [String] = []
    var seenFolders = Set<String>()
    if case .exited(0, let fOut, _, _) = foldersOutcome {
      for raw in fOut.components(separatedBy: .newlines) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty && seenFolders.insert(name).inserted {
          folders.append(name)
        }
      }
    }

    // 按文件夹补齐快捷指令所属文件夹（限制并发数避免同时拉起过多进程）
    var folderByID: [String: String] = [:]
    if !folders.isEmpty {
      for folder in folders.prefix(24) {
        let folderOutcome = await SubprocessRunner.run(
          executablePath: executablePath,
          arguments: ["list", "--folder-name", folder, "--show-identifiers"],
          timeoutSeconds: 8
        )
        if case .exited(0, let out, _, _) = folderOutcome {
          for line in out.components(separatedBy: .newlines) {
            if let parsed = parseShortcutLine(line, folder: folder) {
              folderByID[parsed.id] = folder
            }
          }
        }
      }
    }

    var seen = Set<String>()
    var items: [ShortcutItem] = []
    for line in stdout.components(separatedBy: .newlines) {
      if let parsed = parseShortcutLine(line) {
        guard seen.insert(parsed.id).inserted else { continue }
        let folder = folderByID[parsed.id] ?? ""
        items.append(ShortcutItem(id: parsed.id, name: parsed.name, folder: folder))
      }
    }

    let snapshot = ShortcutsCatalogSnapshot(
      folders: folders,
      items: items,
      fetchedAt: Date()
    )
    cacheLock.withLock { cachedCatalog = snapshot }
    return snapshot
  }

  /// 按唯一标识符核对目标快捷指令是否仍存在；改名后仍可按 ID 定位，已删除则拒绝静默运行同名快捷指令。
  static func resolveByIdentifier(_ identifier: String) async -> ShortcutItem? {
    let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let snapshot = try? await fetchCatalog(forceRefresh: true) {
      return snapshot.items.first { $0.id == trimmed }
    }
    return nil
  }

  /// 通过会话隔离临时文件执行苹果快捷指令，不依赖剪贴板中转。
  static func run(
    identifier: String,
    fallbackDisplayName: String,
    inputText: String?,
    waitForOutput: Bool,
    timeoutSeconds: Double
  ) async -> ShortcutRunResult {
    let trimmedID = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedID.isEmpty else {
      return .failed(message: "未选择目标苹果快捷指令")
    }

    // 执行前核验标识符仍存在（允许改名，但绝不静默调用同名替代品）
    let resolved = await resolveByIdentifier(trimmedID)
    guard resolved != nil else {
      let label = fallbackDisplayName.isEmpty ? trimmedID : "「\(fallbackDisplayName)」"
      return .failed(message: "苹果快捷指令\(label)已不存在或已被删除，请在指令设置中重新选择")
    }

    let fm = FileManager.default
    let sessionDir = fm.temporaryDirectory.appendingPathComponent(
      "voxkey-shortcut-\(UUID().uuidString)", isDirectory: true)
    do {
      try fm.createDirectory(
        at: sessionDir, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    } catch {
      return .failed(message: "无法创建快捷指令临时运行目录：\(error.localizedDescription)")
    }
    defer {
      try? fm.removeItem(at: sessionDir)
    }

    var args = ["run", trimmedID]
    if let inputText {
      let inputURL = sessionDir.appendingPathComponent("input.txt")
      do {
        try Data(inputText.utf8).write(to: inputURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inputURL.path)
      } catch {
        return .failed(message: "无法写入快捷指令输入数据：\(error.localizedDescription)")
      }
      args.append(contentsOf: ["-i", inputURL.path])
    }

    let outputURL = sessionDir.appendingPathComponent("output.txt")
    if waitForOutput {
      args.append(contentsOf: ["-o", outputURL.path, "--output-type", "public.utf8-plain-text"])
    }

    shortcutsLogger.info(
      "Running Apple Shortcut id=\(trimmedID, privacy: .public) hasInput=\(inputText != nil) waitForOutput=\(waitForOutput)"
    )

    let outcome = await SubprocessRunner.run(
      executablePath: executablePath,
      arguments: args,
      timeoutSeconds: timeoutSeconds
    )

    switch outcome {
    case .cancelled:
      return .cancelled
    case .timedOut:
      return .timedOut
    case .launchFailed(let msg):
      return .failed(message: msg)
    case .exited(let exitCode, let stdout, let stderr, _):
      if exitCode != 0 {
        let detail = Self.friendlyShortcutError(stderr: stderr, exitCode: exitCode)
        return .failed(message: detail)
      }
      guard waitForOutput else {
        return .completed(output: nil)
      }
      if fm.fileExists(atPath: outputURL.path),
        let data = try? Data(contentsOf: outputURL)
      {
        let text = String(decoding: data.prefix(SubprocessRunner.maxCapturedBytes), as: UTF8.self)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        return .completed(output: text.isEmpty ? nil : text)
      }
      let trimmedStdout = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      return .completed(output: trimmedStdout.isEmpty ? nil : trimmedStdout)
    }
  }

  private static func friendlyShortcutError(stderr: String, exitCode: Int32) -> String {
    let cleaned = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = cleaned.lowercased()
    if lower.contains("not authorized") || lower.contains("permission")
      || lower.contains("privacy") || lower.contains("denied")
    {
      return "快捷指令权限不足或被拒绝，请检查系统设置 → 隐私与安全性中的相关授权"
    }
    if lower.contains("couldn’t find") || lower.contains("could not find")
      || lower.contains("not found")
    {
      return "找不到指定的苹果快捷指令，请刷新列表后重新选择"
    }
    if lower.contains("cancel") {
      return "快捷指令已在系统弹窗中取消"
    }
    if cleaned.isEmpty {
      return "快捷指令执行失败（退出码 \(exitCode)）"
    }
    return "快捷指令执行失败：\(cleaned)"
  }
}
