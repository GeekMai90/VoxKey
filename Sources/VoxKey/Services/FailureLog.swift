import Foundation
import Observation

enum FailureLog {
  private static let lock = NSLock()
  private static var fileURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("VoxKey", isDirectory: true)
      .appendingPathComponent("failures.log")
  }

  static func record(_ stage: String, error: Error) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) [\(stage)] \(error.localizedDescription)\n"
    lock.lock(); defer { lock.unlock() }
    do {
      let url = fileURL
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
      let handle = try FileHandle(forWritingTo: url)
      try handle.seekToEnd(); try handle.write(contentsOf: Data(line.utf8)); try handle.close()
    } catch { }
  }

  static func read() -> String {
    (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "暂无错误日志"
  }
}

// 转写可能包含私人笔记，单独存放，避免进入可复制的通用错误日志和诊断报告。
@MainActor
struct VoiceCommandMissLog {
  static let shared = VoiceCommandMissLog(
    url: URL.applicationSupportDirectory.appending(path: "VoxKey/voice-command-misses.json"))
  let url: URL

  private struct Entry: Codable {
    let date: Date
    let reason: String
    let transcript: String
  }

  private func entries() throws -> [Entry] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
  }

  func record(_ transcript: String, reason: String) {
    do {
      var recent = try entries()
      recent.insert(Entry(date: Date(), reason: reason, transcript: transcript), at: 0)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let data = try JSONEncoder().encode(Array(recent.prefix(20)))
      try data.write(to: url, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    } catch {
      FailureLog.record("语音指令诊断写入", error: error)
    }
  }

  func read() -> String {
    do {
      let recent = try entries()
      if recent.isEmpty { return "暂无未命中的语音指令" }
      return recent.map {
        "\($0.date.formatted(date: .numeric, time: .standard))  \($0.reason)\n\($0.transcript)"
      }.joined(separator: "\n\n")
    } catch {
      return "读取失败：\(error.localizedDescription)"
    }
  }

  func clear() throws {
    if FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.removeItem(at: url)
    }
  }
}

/// 只保存执行元数据。错误消息、脚本输出、目标 URL 和转写都可能含有私人内容。
@MainActor @Observable final class VoiceCommandActivity {
  static let shared = VoiceCommandActivity(
    file: URL.applicationSupportDirectory.appending(path: "VoxKey/voice-command-activity.json"))

  struct Entry: Codable, Identifiable {
    let id: UUID
    let date: Date
    let name: String
    let source: String
    var status: String
  }

  private let file: URL
  private(set) var entries: [Entry] = []
  private(set) var warning: String?
  private var unreadable = false

  init(file: URL) {
    self.file = file
    guard FileManager.default.fileExists(atPath: file.path) else { return }
    do {
      entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))
    } catch {
      unreadable = true
      warning = "无法读取执行记录，已保留原文件。"
    }
  }

  func record(id: UUID = UUID(), name: String, source: String, status: String) {
    let entry = Entry(id: id, date: Date(), name: name, source: source, status: status)
    save([entry] + entries.prefix(99))
  }

  func update(_ id: UUID, status: String) {
    guard let i = entries.firstIndex(where: { $0.id == id }), entries[i].status != status else { return }
    var next = entries
    next[i].status = status
    save(next)
  }

  func clear() {
    do {
      if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
      entries = []
      unreadable = false
      warning = nil
    } catch { warning = "无法清除执行记录，请检查文件权限。" }
  }

  private func save(_ next: [Entry]) {
    guard !unreadable else { return }
    do {
      let fm = FileManager.default
      let dir = file.deletingLastPathComponent()
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let temp = dir.appending(path: ".activity-\(UUID().uuidString)")
      defer { try? fm.removeItem(at: temp) }
      let data = try JSONEncoder().encode(next)
      guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
        rename(temp.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
      entries = next
      warning = nil
    } catch { warning = "执行记录写入失败，请检查磁盘空间和权限。" }
  }
}
