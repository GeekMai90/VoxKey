import AppKit
import Observation
import VoxKeyKit

struct HistoryEntry: Codable, Identifiable, Sendable {
  var id = UUID()
  var date = Date()
  var action: VoiceAction
  var original = ""
  var selectedSource: String?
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
  // 仅供人工核对，不能用作润色、上屏或统计的原文。
  var boundaryDraft: String?

  // attempts 为空的旧记录无法推断首次结果。后续重试只追加明细，绝不反推首次成功。
  struct Attempt: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case live, replay, original, speech, text }
    let kind: Kind
    let ended: Date
    let seconds: Double
    let recognized: Bool
    let produced: Bool
    let inserted: Bool?
    let speechSeconds: Double?
    let textSeconds: Double?
    let metrics: SpeechDiagnostics.Metrics?
  }
  var attempts: [Attempt]?

  mutating func record(_ kind: Attempt.Kind, elapsed: Double, succeeded: Bool,
                       inserted: Bool? = nil, trace: SpeechDiagnostics? = nil) {
    guard action == .dictation else { return }
    let recognized = kind == .speech ? succeeded : !original.isEmpty
    let attempt = Attempt(kind: kind, ended: Date(), seconds: max(0, elapsed),
      recognized: recognized, produced: succeeded && !output.isEmpty, inserted: inserted,
      speechSeconds: kind == .text || kind == .original ? nil : kind == .speech ? elapsed : speechTime,
      textSeconds: kind == .speech ? nil : kind == .text ? elapsed : textTime, metrics: trace?.metrics)
    if attempts == nil { attempts = [] }
    attempts?.append(attempt)
  }

  var audioURL: URL {
    URL.applicationSupportDirectory.appending(path: "VoxKey/Recordings/\(id.uuidString).wav")
  }
  private var isUnconfirmedOrNotInserted: Bool {
    insertion?.hasPrefix("未能确认") == true || insertion?.hasPrefix("未上屏") == true
  }

  var needsRecovery: Bool {
    failure != nil || output.isEmpty || isUnconfirmedOrNotInserted
  }
  var status: String {
    if boundaryDraft != nil { return "分段待核对" }
    if failure != nil {
      if !output.isEmpty { return "重试失败，已保留原结果" }
      return original.isEmpty ? "转写失败" : "文本处理失败"
    }
    if output.isEmpty { return original.isEmpty ? "待转写" : "待处理" }
    if isUnconfirmedOrNotInserted, let insertion { return insertion }
    if skipped == true { return "未润色" }
    return ""
  }
}

extension SpeechService {
  var historyName: String {
    provider.makeAdapter().historyDisplayName(for: self)
  }
}

enum RecordingFile {
  static func save(
    _ pcm: Data, sampleRate: Double = SpeechAudio.defaultSampleRate, to url: URL
  ) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let wav = SpeechAudio.encodeWAV(pcm: pcm, sampleRate: sampleRate)
    try wav.write(to: url, options: .atomic)
  }

  static func read(
    _ url: URL, targetSampleRate: Double = SpeechAudio.defaultSampleRate
  ) async throws -> Data {
    try await Task.detached {
      try SpeechAudio.readWAV(url, targetSampleRate: targetSampleRate)
    }.value
  }
}

@MainActor @Observable final class HistoryStore {
  static let shared = HistoryStore()
  private static let saveDebounce: Duration = .milliseconds(300)
  private(set) var entries: [HistoryEntry] = []
  var warning: String?
  var busy = Set<UUID>()
  private let writer = DispatchQueue(label: "com.geekmai.VoxKey.history", qos: .utility)
  @ObservationIgnored private var canSave = true
  @ObservationIgnored private var isLoaded = false
  @ObservationIgnored private var hasPendingSave = false
  @ObservationIgnored private var pendingFilesToRemove: [URL] = []
  @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?
  @ObservationIgnored private var cachedOverviewStats: OverviewStats?
  @ObservationIgnored private var cachedOverviewDay: Date?
  private let url = URL.applicationSupportDirectory.appending(path: "VoxKey/history.json")
  @ObservationIgnored private var cleanup: Task<Void, Never>?

  var overviewStats: OverviewStats {
    let currentEntries = entries
    let today = Calendar.current.startOfDay(for: Date())
    if let cached = cachedOverviewStats, cachedOverviewDay == today {
      return cached
    }
    let computed = OverviewStats(entries: currentEntries, today: today)
    cachedOverviewStats = computed
    cachedOverviewDay = today
    return computed
  }

  private func invalidateOverviewStats() {
    cachedOverviewStats = nil
    cachedOverviewDay = nil
  }

  private init() {
    let targetURL = url
    writer.async { [weak self] in
      let result: Result<[HistoryEntry], Error>
      do {
        let data = try Data(contentsOf: targetURL)
        let decoded = try JSONDecoder().decode([HistoryEntry].self, from: data)
        result = .success(decoded)
      } catch CocoaError.fileReadNoSuchFile {
        result = .success([])
      } catch {
        result = .failure(error)
      }
      Task { @MainActor [weak self] in
        self?.finishInitialLoad(result)
      }
    }
    _ = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.flushAndWaitForTermination()
      }
    }
    cleanup = Task {
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3600))
        expire()
      }
    }
  }

  private func finishInitialLoad(_ result: Result<[HistoryEntry], Error>) {
    switch result {
    case .success(let loaded):
      if entries.isEmpty {
        entries = loaded
      } else {
        let existingIDs = Set(entries.map(\.id))
        entries.append(contentsOf: loaded.filter { !existingIDs.contains($0.id) })
      }
      invalidateOverviewStats()
      isLoaded = true
      trimOverflow()
      expire()
      if hasPendingSave || !pendingFilesToRemove.isEmpty {
        flushPendingSave()
      }
    case .failure:
      canSave = false
      isLoaded = true
      hasPendingSave = false
      pendingFilesToRemove.removeAll()
      pendingSaveTask?.cancel()
      pendingSaveTask = nil
      warning = "历史文件读取失败，已暂停保存以保护原文件。"
    }
  }

  private func trimOverflow() {
    while entries.count > 5000,
      let index = entries.lastIndex(where: { !$0.needsRecovery && !busy.contains($0.id) })
    {
      let old = entries.remove(at: index)
      if old.audioSaved == true { pendingFilesToRemove.append(old.audioURL) }
      hasPendingSave = true
    }
  }

  private func flushAndWaitForTermination() {
    flushPendingSave()
    writer.sync {}
  }

  func entry(_ id: UUID) -> HistoryEntry? { entries.first { $0.id == id } }

  func begin(_ entry: HistoryEntry, pcm: Data, sampleRate: Double = SpeechAudio.defaultSampleRate) {
    var item = entry
    let bytesPerSecond = max(2.0, sampleRate * 2.0)
    item.duration = Double(pcm.count) / bytesPerSecond
    item.audioSaved =
      canSave && (UserDefaults.standard.object(forKey: "saveRecordings") as? Bool ?? true)
    if item.audioSaved == true {
      let file = item.audioURL
      writer.async {
        do { try RecordingFile.save(pcm, sampleRate: sampleRate, to: file) } catch {
          DispatchQueue.main.async {
            self.warning = "录音保存失败：" + error.localizedDescription
            self.update(entry.id) { $0.audioSaved = false }
          }
        }
      }
    }
    busy.insert(item.id)
    entries.insert(item, at: 0)
    trimOverflow()
    invalidateOverviewStats()
    save(immediate: true)
  }

  func update(_ id: UUID, _ edit: (inout HistoryEntry) -> Void) {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
    edit(&entries[index])
    invalidateOverviewStats()
    save(immediate: entries[index].failure != nil)
  }

  private static let maxRecordingsBytes: Int64 = 500 * 1024 * 1024

  func expire() {
    guard isLoaded else { return }
    let days = UserDefaults.standard.object(forKey: "recordingDays") as? Int ?? 7
    if days > 0 {
      let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
      removeAudio(entries.filter { $0.date < cutoff && !$0.needsRecovery })
    }
    enforceStorageCapAndCleanOrphans()
  }

  /// 限制录音目录总磁盘占用（默认 500 MB），并清理没有对应历史记录的孤立 `.wav` 文件。
  private func enforceStorageCapAndCleanOrphans() {
    guard canSave else { return }
    let recordingsDir = URL.applicationSupportDirectory.appending(path: "VoxKey/Recordings")
    let validNames = Set(entries.map { "\($0.id.uuidString).wav" })
    let busyNames = Set(busy.map { "\($0.uuidString).wav" })
    let candidates = entries.filter { $0.audioSaved == true && !$0.needsRecovery && !busy.contains($0.id) }
      .sorted { $0.date < $1.date }
    let candidateNames = Set(candidates.map { "\($0.id.uuidString).wav" })
    let cap = Self.maxRecordingsBytes

    writer.async { [weak self] in
      let fm = FileManager.default
      guard
        let urls = try? fm.contentsOfDirectory(
          at: recordingsDir, includingPropertiesForKeys: [.fileSizeKey],
          options: [.skipsHiddenFiles])
      else { return }

      var sizeByName: [String: Int64] = [:]
      var totalBytes: Int64 = 0
      for url in urls where url.pathExtension.lowercased() == "wav" {
        let name = url.lastPathComponent
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if !validNames.contains(name) && !busyNames.contains(name) {
          try? fm.removeItem(at: url)
          continue
        }
        sizeByName[name] = size
        totalBytes += size
      }

      guard totalBytes > cap else { return }
      var toEvictIDs: [UUID] = []
      for item in candidates {
        guard totalBytes > cap else { break }
        let name = "\(item.id.uuidString).wav"
        guard candidateNames.contains(name), let size = sizeByName[name] else { continue }
        toEvictIDs.append(item.id)
        totalBytes -= size
      }
      guard !toEvictIDs.isEmpty else { return }
      let evictSet = Set(toEvictIDs)
      DispatchQueue.main.async {
        guard let self else { return }
        let evictEntries = self.entries.filter { evictSet.contains($0.id) && !$0.needsRecovery }
        self.removeAudio(evictEntries)
      }
    }
  }

  func removeAudio(_ items: [HistoryEntry], clear: Bool = false) {
    guard canSave else { return }
    let ids = Set(items.filter { $0.audioSaved == true }.map(\.id)).subtracting(busy)
    guard !ids.isEmpty || clear else { return }
    let files = entries.filter { ids.contains($0.id) }.map(\.audioURL)
    for i in entries.indices where ids.contains(entries[i].id) { entries[i].audioSaved = false }
    if clear {
      entries.removeAll { !busy.contains($0.id) }
      invalidateOverviewStats()
    }
    save(removing: files, immediate: true)
  }

  private func save(removing files: [URL] = [], immediate: Bool = false) {
    guard canSave else { return }
    if !files.isEmpty {
      pendingFilesToRemove.append(contentsOf: files)
    }
    hasPendingSave = true
    guard isLoaded else { return }
    if immediate {
      flushPendingSave()
      return
    }
    pendingSaveTask?.cancel()
    pendingSaveTask = Task { [weak self] in
      try? await Task.sleep(for: Self.saveDebounce)
      guard !Task.isCancelled else { return }
      self?.flushPendingSave()
    }
  }

  private func flushPendingSave() {
    pendingSaveTask?.cancel()
    pendingSaveTask = nil
    guard canSave, isLoaded, hasPendingSave || !pendingFilesToRemove.isEmpty else { return }
    hasPendingSave = false
    let snapshot = entries
    let files = pendingFilesToRemove
    pendingFilesToRemove.removeAll()
    let targetURL = url
    writer.async {
      do {
        try FileManager.default.createDirectory(
          at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(snapshot).write(to: targetURL, options: .atomic)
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
    let trace = entry.action == .dictation ? SpeechDiagnostics() : nil
    var kind = HistoryEntry.Attempt.Kind.text
    do {
      switch choice {
      case .speech(let service):
        kind = .speech
        let adapter = service.provider.makeAdapter()
        let capabilities = adapter.capabilities(for: service)
        if capabilities.requiresAPIKey,
          service.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
          throw VoxError("请先配置语音服务密钥")
        }
        let data = try await RecordingFile.read(
          entry.audioURL, targetSampleRate: capabilities.sampleRate)
        let words =
          capabilities.supportsHotwords ? (UserDefaults.standard.stringArray(forKey: "words") ?? []) : []
        let name = service.historyName
        var context = SpeechContext(hotwords: words)
        context.protectLiveDictation = entry.action == .dictation
        let input = context
        let text = try await SpeechDiagnostics.$current.withValue(trace) {
          try await adapter.recognize(
            service: service, words: words, context: input,
            audio: AsyncStream { $0.yield(data); $0.finish() }, onPartial: nil)
        }
        if entry.action == .dictation && MoneyGuard.isBroken(text) { throw SpeechReview.amount }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw VoxError("没有识别到语音")
        }
        let formattedOutput =
          entry.action == .dictation
          ? CJKSpacing.apply(DictionaryStore.shared.applyReplacements(to: text)) : ""
        update(id) {
          $0.original = text
          $0.boundaryDraft = nil
          $0.output = formattedOutput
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
          $0.record(.speech, elapsed: $0.speechTime ?? 0, succeeded: true, trace: trace)
        }
      case .text(let service, let skill, let prompt):
        let words = DictionaryStore.shared.prioritizedWords()
        let protectedTerms = entry.action == .dictation ? words : []
        let promptContext: PromptContextSnapshot? =
          entry.action == .editSelection
          ? PromptContextSnapshot(selectedText: entry.selectedSource ?? "", vocabulary: words)
          : nil
        let result = try await entry.action.process(
          entry.original,
          promptText: prompt,
          service: service,
          promptContext: promptContext,
          protectedTerms: protectedTerms
        )
        let formattedOutput =
          entry.action == .dictation
          ? CJKSpacing.apply(DictionaryStore.shared.applyReplacements(to: result)) : result
        update(id) {
          $0.output = formattedOutput
          $0.textModel = service.model
          $0.skill = skill
          $0.skipped = false
          $0.textTime = Date().timeIntervalSince(start)
          $0.failure = nil
          $0.insertion = nil
          $0.insertTime = nil
          $0.total = nil
          $0.retryTime = $0.textTime
          $0.record(.text, elapsed: $0.textTime ?? 0, succeeded: true)
        }
      case .quickAsk(let service):
        let messages = QuickAskPrompts.conversationMessages(
          history: [],
          currentQuestion: entry.original,
          selectedText: entry.selectedSource,
          currentFromVoice: true
        )
        let result = try await service.provider.makeAdapter().ask(
          service: service, messages: messages, onDelta: nil)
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
        if $0.original.isEmpty, let draft = (error as? SpeechReview)?.boundaryDraft { $0.boundaryDraft = draft }
        $0.record(kind, elapsed: $0.retryTime ?? 0, succeeded: false, trace: trace)
      }
    }
  }
}
