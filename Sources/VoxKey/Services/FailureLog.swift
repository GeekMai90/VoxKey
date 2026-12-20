import Foundation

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
