import AppKit
import Foundation
import SwiftUI

struct GitHubReleaseInfo: Equatable, Sendable {
  let version: String
  let tagName: String
  let name: String
  let notes: String
  let downloadURL: URL
  let assetName: String
  let assetSize: Int64
  let htmlURL: URL
}

@MainActor @Observable final class AppUpdater {
  static let shared = AppUpdater()
  static let repository = "GeekMai90/VoxKey"

  enum State: Equatable {
    case idle
    case checking
    case upToDate(Date)
    case available(GitHubReleaseInfo)
    case downloading(GitHubReleaseInfo, progress: Double)
    case readyToInstall(GitHubReleaseInfo, stagedAppURL: URL)
    case installing
    case failed(String)
  }

  var state: State = .idle
  private var activeTask: Task<Void, Never>?

  private init() {}

  var currentVersion: String {
    let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    return raw.isEmpty ? "1.0.0" : raw
  }

  var currentBuild: String {
    let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    return raw.isEmpty ? "1" : raw
  }

  var displayVersion: String {
    "v\(currentVersion) (\(currentBuild))"
  }

  func checkForUpdates() {
    activeTask?.cancel()
    state = .checking
    let current = currentVersion
    activeTask = Task {
      do {
        let release = try await Self.fetchLatestRelease()
        try Task.checkCancellation()
        if Self.compareVersions(release.version, current) > 0 {
          state = .available(release)
        } else {
          state = .upToDate(Date())
        }
      } catch is CancellationError {
        state = .idle
      } catch {
        state = .failed(error.localizedDescription)
      }
    }
  }

  func downloadUpdate(_ release: GitHubReleaseInfo) {
    activeTask?.cancel()
    state = .downloading(release, progress: 0)
    activeTask = Task {
      do {
        let stagedAppURL = try await Self.downloadAndExtract(release: release) { [weak self] pct in
          Task { @MainActor [weak self] in
            guard let self else { return }
            if case .downloading(let info, _) = self.state, info == release {
              self.state = .downloading(release, progress: pct)
            }
          }
        }
        try Task.checkCancellation()
        state = .readyToInstall(release, stagedAppURL: stagedAppURL)
      } catch is CancellationError {
        state = .available(release)
      } catch {
        state = .failed(error.localizedDescription)
      }
    }
  }

  func installAndRelaunch(stagedAppURL: URL) {
    state = .installing
    let targetAppURL = resolveTargetAppURL()
    let pid = ProcessInfo.processInfo.processIdentifier
    let stagingRoot = stagedAppURL.deletingLastPathComponent().path

    let script = """
      #!/bin/sh
      PID=\(pid)
      SOURCE=\(shellQuote(stagedAppURL.path))
      TARGET=\(shellQuote(targetAppURL.path))
      STAGING=\(shellQuote(stagingRoot))

      i=0
      while kill -0 "$PID" 2>/dev/null && [ $i -lt 50 ]; do
        sleep 0.2
        i=$((i + 1))
      done

      rm -rf "$TARGET"
      /usr/bin/ditto "$SOURCE" "$TARGET"
      /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
      /usr/bin/open -n "$TARGET"
      rm -rf "$STAGING"
      rm -f "$0"
      """

    let scriptURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("voxkey-update-\(UUID().uuidString).sh")
    do {
      try script.write(to: scriptURL, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = [scriptURL.path]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()

      NSApp.terminate(nil)
    } catch {
      state = .failed("启动安装脚本失败：\(error.localizedDescription)")
    }
  }

  private func resolveTargetAppURL() -> URL {
    let currentBundle = Bundle.main.bundleURL
    if currentBundle.pathExtension == "app",
      FileManager.default.isWritableFile(atPath: currentBundle.deletingLastPathComponent().path)
    {
      return currentBundle
    }
    return URL(fileURLWithPath: "/Applications/VoxKey.app")
  }

  private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  private struct APIRelease: Decodable {
    struct Asset: Decodable {
      let name: String
      let size: Int64
      let browserDownloadURL: URL

      enum CodingKeys: String, CodingKey {
        case name, size
        case browserDownloadURL = "browser_download_url"
      }
    }

    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: URL
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
      case tagName = "tag_name"
      case name, body, assets
      case htmlURL = "html_url"
    }
  }

  private static func fetchLatestRelease() async throws -> GitHubReleaseInfo {
    let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("VoxKey", forHTTPHeaderField: "User-Agent")

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw VoxError("无法连接到 GitHub 更新服务")
    }
    if http.statusCode == 404 {
      throw VoxError("GitHub 仓库暂未发布正式 Release 版本")
    }
    guard (200..<300).contains(http.statusCode) else {
      throw VoxError("检查更新失败（HTTP \(http.statusCode)）")
    }

    let decoded = try JSONDecoder().decode(APIRelease.self, from: data)
    guard let asset = selectPackageAsset(from: decoded.assets) else {
      throw VoxError("最新 Release（\(decoded.tagName)）未包含可用的 macOS 安装包（.zip / .dmg）")
    }

    let normalizedVersion = decoded.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)

    return GitHubReleaseInfo(
      version: normalizedVersion.isEmpty ? decoded.tagName : normalizedVersion,
      tagName: decoded.tagName,
      name: (decoded.name?.isEmpty == false ? decoded.name! : decoded.tagName),
      notes: (decoded.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
      downloadURL: asset.browserDownloadURL,
      assetName: asset.name,
      assetSize: asset.size,
      htmlURL: decoded.htmlURL
    )
  }

  private static func selectPackageAsset(from assets: [APIRelease.Asset]) -> APIRelease.Asset? {
    let zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
    if let preferred = zips.first(where: {
      let lower = $0.name.lowercased()
      return lower.contains("voxkey") || lower.contains("macos") || lower.contains("mac")
    }) {
      return preferred
    }
    if let anyZip = zips.first { return anyZip }

    let dmgs = assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
    return dmgs.first
  }

  private static func downloadAndExtract(
    release: GitHubReleaseInfo,
    onProgress: @escaping @Sendable (Double) -> Void
  ) async throws -> URL {
    let fileManager = FileManager.default
    let workDir = fileManager.temporaryDirectory
      .appendingPathComponent("VoxKeyUpdate-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)

    let archiveURL = workDir.appendingPathComponent(release.assetName)
    var request = URLRequest(url: release.downloadURL, timeoutInterval: 300)
    request.setValue("VoxKey", forHTTPHeaderField: "User-Agent")

    let (bytes, response) = try await URLSession.shared.bytes(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw VoxError("下载更新包失败")
    }

    let expectedLength =
      http.expectedContentLength > 0 ? http.expectedContentLength : release.assetSize
    fileManager.createFile(atPath: archiveURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: archiveURL)
    defer { try? handle.close() }

    var buffer = Data()
    buffer.reserveCapacity(65_536)
    var downloaded: Int64 = 0
    var lastReported = -1.0

    for try await byte in bytes {
      try Task.checkCancellation()
      buffer.append(byte)
      if buffer.count >= 65_536 {
        try handle.write(contentsOf: buffer)
        downloaded += Int64(buffer.count)
        buffer.removeAll(keepingCapacity: true)
        if expectedLength > 0 {
          let pct = min(0.95, Double(downloaded) / Double(expectedLength))
          if pct - lastReported >= 0.02 {
            lastReported = pct
            onProgress(pct)
          }
        }
      }
    }
    if !buffer.isEmpty {
      try handle.write(contentsOf: buffer)
      downloaded += Int64(buffer.count)
    }
    try handle.close()
    onProgress(0.96)

    let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
    try fileManager.createDirectory(at: extractDir, withIntermediateDirectories: true)

    let lowerName = release.assetName.lowercased()
    if lowerName.hasSuffix(".zip") {
      try runProcess("/usr/bin/ditto", arguments: ["-x", "-k", archiveURL.path, extractDir.path])
    } else if lowerName.hasSuffix(".dmg") {
      try extractAppFromDMG(dmgURL: archiveURL, destinationDir: extractDir)
    } else {
      throw VoxError("不支持的安装包格式：\(release.assetName)")
    }

    guard let appURL = findAppBundle(in: extractDir) else {
      throw VoxError("更新包中未找到 VoxKey.app")
    }
    let stagedAppURL = workDir.appendingPathComponent("VoxKey.app", isDirectory: true)
    if appURL != stagedAppURL {
      if fileManager.fileExists(atPath: stagedAppURL.path) {
        try fileManager.removeItem(at: stagedAppURL)
      }
      try fileManager.moveItem(at: appURL, to: stagedAppURL)
    }
    onProgress(1.0)
    return stagedAppURL
  }

  private static func extractAppFromDMG(dmgURL: URL, destinationDir: URL) throws {
    let mountPoint = destinationDir.deletingLastPathComponent()
      .appendingPathComponent("mount-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
    try runProcess(
      "/usr/bin/hdiutil",
      arguments: ["attach", dmgURL.path, "-nobrowse", "-readonly", "-mountpoint", mountPoint.path])
    defer {
      _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"])
    }
    guard let appInDMG = findAppBundle(in: mountPoint) else {
      throw VoxError("DMG 镜像中未找到 VoxKey.app")
    }
    let destApp = destinationDir.appendingPathComponent("VoxKey.app", isDirectory: true)
    try runProcess("/usr/bin/ditto", arguments: [appInDMG.path, destApp.path])
  }

  private static func findAppBundle(in directory: URL) -> URL? {
    let fileManager = FileManager.default
    guard
      let enumerator = fileManager.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles, .skipsPackageDescendants])
    else { return nil }
    for case let url as URL in enumerator {
      if url.pathExtension == "app" {
        return url
      }
    }
    return nil
  }

  private static func runProcess(_ executable: String, arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let stderr = Pipe()
    process.standardError = stderr
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      let errData = stderr.fileHandleForReading.readDataToEndOfFile()
      let message = String(data: errData, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw VoxError(message?.isEmpty == false ? message! : "解压安装包失败")
    }
  }

  static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
    let a = lhs.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    let b = rhs.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    let count = max(a.count, b.count)
    for i in 0..<count {
      let av = i < a.count ? a[i] : 0
      let bv = i < b.count ? b[i] : 0
      if av != bv { return av < bv ? -1 : 1 }
    }
    return 0
  }
}
