import AppKit
import Observation

struct HistoryEntry: Codable, Identifiable, Sendable {
  var id = UUID()
  var date = Date()
  var action: VoiceAction
  var original = ""
  var output = ""
  // 新字段均可缺省，旧记录没有性能数据。
  var duration: Double?
  var audioSaved: Bool?
  var speechModel: String?
  var textModel: String?
  var skill: String?
  var target: String?
  var speechTime: Double?
  var textTime: Double?
  var insertTime: Double?
  var total: Double?
  var insertion: String?
  var failure: String?
  var skipped: Bool?
  var retryTime: Double?

  var audioURL: URL {
    URL.applicationSupportDirectory.appending(path: "VoxKey/Recordings/\(id.uuidString).wav")
  }
  var needsRecovery: Bool {
    failure != nil || output.isEmpty || insertion == "未能确认" || insertion == "未上屏"
  }
  var status: String {
    if failure != nil {
      if !output.isEmpty { return "重试失败，已保留原结果" }
      return original.isEmpty ? "转写失败" : "文本处理失败"
    }
    if output.isEmpty { return original.isEmpty ? "待转写" : "待处理" }
    if insertion == "未能确认" || insertion == "未上屏" { return insertion! }
    if skipped == true { return "未润色" }
    return ""
  }
}

extension SpeechService {
  var historyName: String {
    let mode =
      UserDefaults.standard.bool(forKey: DoubaoSpeechProviderAdapter.accuracyKey) ? "准确率优先" : "速度优先"
    return
      "\(name) · \(resourceID == provider.defaultResourceID ? "Seed ASR 2.0" : resourceID) · \(mode)"
  }
}

enum RecordingFile {
  static func save(_ pcm: Data, to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    var data = Data("RIFF".utf8)
    func append<T: FixedWidthInteger>(_ number: T) {
      withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
    }
    append(UInt32(36 + pcm.count))
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(1))
    append(UInt32(16000))
    append(UInt32(32000))
    append(UInt16(2))
    append(UInt16(16))
    data.append(contentsOf: "data".utf8)
    append(UInt32(pcm.count))
    data.append(pcm)
    try data.write(to: url, options: .atomic)
  }

  static func read(_ url: URL) async throws -> Data {
    try await Task.detached {
      let data = try Data(contentsOf: url)
      guard data.count > 44, data.starts(with: "RIFF".utf8),
        data[8..<16].elementsEqual("WAVEfmt ".utf8), data[36..<40].elementsEqual("data".utf8),
        data.count.isMultiple(of: 2), data.count <= 6_000_000
      else { throw VoxError("录音文件无效") }
      return Data(data.dropFirst(44))
    }.value
  }
}

@MainActor @Observable final class HistoryStore {
  static let shared = HistoryStore()
  private(set) var entries: [HistoryEntry] = []
  var warning: String?
  var busy = Set<UUID>()
  private let writer = DispatchQueue(label: "com.geekmai.VoxKey.history", qos: .utility)
  private var canSave = true
  private let url = URL.applicationSupportDirectory.appending(path: "VoxKey/history.json")
  private var cleanup: Task<Void, Never>?

  private init() {
    do {
      entries = try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: url))
    } catch CocoaError.fileReadNoSuchFile {
    } catch {
      canSave = false
      warning = "历史文件读取失败，已暂停保存以保护原文件。"
    }
    _ = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [writer] _ in writer.sync {} }
    expire()
    cleanup = Task {
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3600))
        expire()
      }
    }
  }

  func entry(_ id: UUID) -> HistoryEntry? { entries.first { $0.id == id } }

  func begin(_ entry: HistoryEntry, pcm: Data) {
    var item = entry
    item.duration = Double(pcm.count) / 32000
    item.audioSaved =
      canSave && (UserDefaults.standard.object(forKey: "saveRecordings") as? Bool ?? true)
    if item.audioSaved == true {
      let file = item.audioURL
      writer.async {
        do { try RecordingFile.save(pcm, to: file) } catch {
          DispatchQueue.main.async {
            self.warning = "录音保存失败：" + error.localizedDescription
            self.update(entry.id) { $0.audioSaved = false }
          }
        }
      }
    }
    busy.insert(item.id)
    entries.insert(item, at: 0)
    var removed = [URL]()
    while entries.count > 5000,
      let index = entries.lastIndex(where: { !$0.needsRecovery && !busy.contains($0.id) })
    {
      let old = entries.remove(at: index)
      if old.audioSaved == true { removed.append(old.audioURL) }
    }
    save(removing: removed)
  }

  func update(_ id: UUID, _ edit: (inout HistoryEntry) -> Void) {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
    edit(&entries[index])
    save()
  }

  func expire() {
    let days = UserDefaults.standard.object(forKey: "recordingDays") as? Int ?? 7
    guard days > 0 else { return }
    let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
    removeAudio(entries.filter { $0.date < cutoff && !$0.needsRecovery })
  }

  func removeAudio(_ items: [HistoryEntry], clear: Bool = false) {
    guard canSave else { return }
    let ids = Set(items.filter { $0.audioSaved == true }.map(\.id)).subtracting(busy)
    guard !ids.isEmpty || clear else { return }
    let files = entries.filter { ids.contains($0.id) }.map(\.audioURL)
    for i in entries.indices where ids.contains(entries[i].id) { entries[i].audioSaved = false }
    if clear { entries.removeAll { !busy.contains($0.id) } }
    save(removing: files)
  }

  private func save(removing files: [URL] = []) {
    guard canSave else { return }
    writer.async { [entries, url] in
      do {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        for file in files where FileManager.default.fileExists(atPath: file.path) {
          try FileManager.default.removeItem(at: file)
        }
      } catch {
        DispatchQueue.main.async { self.warning = "历史存储操作失败：" + error.localizedDescription }
      }
    }
  }
}

extension HistoryStore {
  enum Retry {
    case speech(SpeechService)
    case text(TextModelService, String, String)
    case quickAsk(QuickAskService)
  }

  func retry(_ entry: HistoryEntry, using choice: Retry) async {
    let id = entry.id
    guard self.entry(id) != nil, busy.insert(id).inserted else { return }
    defer { busy.remove(id) }
    let start = Date()
    do {
      switch choice {
      case .speech(let service):
        guard !service.apiKey.isEmpty else { throw VoxError("请先配置语音服务密钥") }
        let data = try await RecordingFile.read(entry.audioURL)
        let words = UserDefaults.standard.stringArray(forKey: "words") ?? []
        let name = service.historyName
        let text = try await service.provider.makeAdapter().recognize(
          service: service, words: words,
          audio: AsyncStream {
            $0.yield(data)
            $0.finish()
          })
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw VoxError("没有识别到语音")
        }
        update(id) {
          $0.original = text
          $0.output = entry.action == .dictation ? text : ""
          $0.speechModel = name
          $0.speechTime = Date().timeIntervalSince(start)
          $0.textTime = nil
          $0.textModel = nil
          $0.skill = nil
          $0.skipped = entry.action == .dictation
          $0.failure = nil
          $0.insertion = nil
          $0.insertTime = nil
          $0.total = nil
          $0.retryTime = $0.speechTime
        }
      case .text(let service, let skill, let prompt):
        let result = try await entry.action.process(
          entry.original, promptText: prompt, service: service)
        update(id) {
          $0.output = result
          $0.textModel = service.model
          $0.skill = skill
          $0.skipped = false
          $0.textTime = Date().timeIntervalSince(start)
          $0.failure = nil
          $0.insertion = nil
          $0.insertTime = nil
          $0.total = nil
          $0.retryTime = $0.textTime
        }
      case .quickAsk(let service):
        let result = try await service.provider.makeAdapter().ask(
          service: service, question: entry.original)
        update(id) {
          $0.output = result
          $0.textModel = service.historyModelName
          $0.skill = VoiceAction.ask.title
          $0.skipped = false
          $0.textTime = Date().timeIntervalSince(start)
          $0.failure = nil
          $0.insertion = nil
          $0.insertTime = nil
          $0.total = nil
          $0.retryTime = $0.textTime
        }
      }
    } catch {
      update(id) {
        $0.failure = error.localizedDescription
        $0.retryTime = Date().timeIntervalSince(start)
      }
    }
  }
}
