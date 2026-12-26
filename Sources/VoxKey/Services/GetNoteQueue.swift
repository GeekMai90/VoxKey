import CryptoKit
import Foundation
import Observation
import VoxKeyKit

/// 只有尚未发出请求的任务可以在重启后继续。发送中的任务可能已经在服务端创建了笔记。
@MainActor @Observable final class GetNoteQueue {
  enum State: String, Codable { case queued, sending, failed, uncertain }

  struct Item: Codable, Identifiable {
    let id: UUID
    let created: Date
    let commandID: UUID
    let credentialFingerprint: Data
    let content: String
    let tags: [String]
    let topic: String
    var title: String?
    var state: State = .queued
    var attempts = 0
    var nextAttempt: Date?
    var reason: String?

    var status: String {
      switch state {
      case .queued: nextAttempt == nil ? "等待保存" : "等待自动重试"
      case .sending: "正在提交"
      case .failed: "保存失败"
      case .uncertain: "结果待确认"
      }
    }
  }

  struct Credentials {
    let key: String
    let client: String
    var fingerprint: Data {
      Data(SHA256.hash(data: Data((client + "\u{0}" + key).utf8)))
    }
  }

  static let shared = GetNoteQueue(
    file: URL.applicationSupportDirectory.appending(path: "VoxKey/getnote-pending.json"),
    resolve: { id in
      guard let cmd = VoiceCommandStore.shared.command(id: id), cmd.isExecutable, cmd.savesGetNote else {
        return nil
      }
      let config = cmd.actionConfig.builtIn
      return Credentials(key: config.apiKey, client: config.clientID)
    },
    title: { await GetNoteService.generateSmartTitle(for: $0) },
    send: { item, auth in
      _ = try await GetNoteService.savePlainTextNote(
        content: item.content, title: item.title ?? GetNoteService.deriveTitle(from: item.content),
        apiKey: auth.key, clientID: auth.client, tags: item.tags, topicID: item.topic)
    },
    activity: .shared, notify: { message in
      FailureLog.record("得到大脑待保存", error: VoxError(message))
      if Voice.shared.active == nil && !VoiceCommandCoordinator.shared.isBusy && !Voice.shared.isAskResult {
        Voice.shared.presentVoiceCommandNotice(message, isError: true, seconds: 6)
      }
    })

  private(set) var items: [Item] = []
  private(set) var warning: String?
  private let activity: VoiceCommandActivity?
  private let file: URL
  private let resolve: (UUID) -> Credentials?
  private let title: (String) async -> String
  private let send: (Item, Credentials) async throws -> Void
  private let notify: (String) -> Void
  private let retryDelays: [TimeInterval]
  private var worker: Task<Void, Never>?
  private var wake: Task<Void, Never>?
  private(set) var activeID: UUID?
  private var unreadable = false
  // 试运行可能使用尚未保存的草稿。凭据只在当前进程中暂存，绝不写入队列。
  private var draftAuth: [UUID: Credentials] = [:]

  init(file: URL, resolve: @escaping (UUID) -> Credentials?,
    title: @escaping (String) async -> String,
    send: @escaping (Item, Credentials) async throws -> Void,
    retryDelays: [TimeInterval] = [10, 60, 300], activity: VoiceCommandActivity? = nil, notify: @escaping (String) -> Void = { _ in }
  ) {
    self.activity = activity
    self.file = file
    self.resolve = resolve
    self.title = title
    self.send = send
    self.notify = notify
    self.retryDelays = retryDelays
    guard FileManager.default.fileExists(atPath: file.path) else { return }
    do {
      var saved = try JSONDecoder().decode([Item].self, from: Data(contentsOf: file))
      guard Set(saved.map(\.id)).count == saved.count,
        saved.allSatisfy({ (0...100).contains($0.attempts) && VoiceCommandMatcher.hasNoteBody($0.content) })
      else { throw VoxError("任务格式无效") }
      for i in saved.indices where saved[i].state == .sending {
        saved[i].state = .uncertain
        saved[i].reason = "上次提交中断，请先到得到大脑核实是否已有这条笔记。"
      }
      items = saved
      for item in saved { activity?.update(item.id, status: item.status) }
    } catch {
      unreadable = true
      warning = "无法读取待保存笔记，已保留原文件并暂停提交。"
    }
  }

  private func commit(_ updated: [Item]) throws {
    guard !unreadable else { throw VoxError("队列暂不可用，已保留原文件") }
    do {
      let fm = FileManager.default
      let dir = file.deletingLastPathComponent()
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let temp = dir.appending(path: ".pending-\(UUID().uuidString)")
      defer { try? fm.removeItem(at: temp) }
      let data = try JSONEncoder().encode(updated)
      guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
        rename(temp.path, file.path) == 0 else { throw VoxError("无法写入队列") }
      items = updated
      warning = nil
    } catch {
      warning = "待保存笔记写入失败，请检查磁盘空间及权限。"
      throw VoxError("待保存笔记写入失败，请检查磁盘空间及权限。")
    }
  }

  func enqueue(commandID: UUID, content: String, tags: [String], topic: String,
    credentials: Credentials, commandName: String? = nil, source: String = "语音指令",
    isDraftTrial: Bool = false) throws {
    guard VoiceCommandMatcher.hasNoteBody(content) else { throw VoxError("请说出笔记内容") }
    let item = Item(id: UUID(), created: Date(), commandID: commandID,
      credentialFingerprint: credentials.fingerprint, content: content, tags: tags, topic: topic)
    try commit(items + [item])
    if let commandName { activity?.record(id: item.id, name: commandName, source: source, status: item.status) }
    // 正式执行时凭据可能在入队前失效，不能把这种情况误当成草稿试运行。
    if isDraftTrial && resolve(commandID)?.fingerprint != credentials.fingerprint {
      draftAuth[item.id] = credentials
    }
    start()
  }

  func retry(_ id: UUID) throws {
    guard activeID != id, var item = items.first(where: { $0.id == id }) else { return }
    item.state = .queued
    item.reason = nil
    item.attempts = 0
    item.nextAttempt = nil
    try replace(item)
    start()
  }

  func remove(_ id: UUID) throws {
    guard activeID != id else { return }
    try commit(items.filter { $0.id != id })
    activity?.update(id, status: "已移除本地任务")
    draftAuth[id] = nil
  }

  private func replace(_ item: Item) throws {
    try commit(items.map { $0.id == item.id ? item : $0 })
    activity?.update(item.id, status: item.status)
  }

  func start() {
    guard worker == nil, !unreadable else { return }
    wake?.cancel()
    worker = Task { await self.drain() }
  }

  private func drain() async {
    defer { activeID = nil; worker = nil }
    while var item = items.first(where: { $0.state == .queued && ($0.nextAttempt ?? .distantPast) <= Date() }) {
      activeID = item.id
      do {
        guard let auth = draftAuth[item.id] ?? resolve(item.commandID),
          auth.fingerprint == item.credentialFingerprint else {
          item.state = .failed
          item.reason = "原指令已停用、删除或凭据变更，请核对后复制正文。"
          try replace(item)
          notify("得到大脑配置已更改，正文保留在语音指令中")
          continue
        }
        if item.title == nil { item.title = await title(item.content) }
        // 生成标题期间可能切换账号或停用指令，发送前再检查一次。
        guard (draftAuth[item.id] ?? resolve(item.commandID))?.fingerprint == auth.fingerprint else {
          item.state = .failed
          item.reason = "指令或账号已变更，未提交。请核对后复制正文。"
          try replace(item)
          notify("得到大脑配置已更改，正文保留在语音指令中")
          continue
        }
        item.state = .sending
        item.attempts += 1
        item.nextAttempt = nil
        item.reason = nil
        try replace(item)
        do {
          try await send(item, auth)
        } catch {
          classify(error, item: &item)
          try replace(item)
          if item.state != .queued { notify("得到大脑\(item.status)，请查看语音指令中的待保存笔记") }
          continue
        }
        try commit(items.filter { $0.id != item.id })
        activity?.update(item.id, status: "已保存")
        draftAuth[item.id] = nil
      } catch {
        // 落盘失败后停止调度。已发出的请求即便成功，也不能被下一轮自动重发。
        if let i = items.firstIndex(where: { $0.id == item.id && $0.state == .sending }) {
          items[i].state = .uncertain
          items[i].reason = "提交结果未能写入本地，请先核实云端笔记。"
        }
        activity?.update(item.id, status: "需核对队列")
        notify("待保存队列写入失败，请查看语音指令")
        return
      }
    }
    if let date = items.filter({ $0.state == .queued }).compactMap(\.nextAttempt).min() {
      wake = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) } catch { return }
        self?.start()
      }
    }
  }

  private func classify(_ error: Error, item: inout Item) {
    let code = (error as? URLError)?.code
    let api = error as? GetNoteService.SaveError
    switch (code, api) {
    case (.notConnectedToInternet, _), (.cannotFindHost, _), (.cannotConnectToHost, _),
      (.dnsLookupFailed, _), (_, .rateLimited):
      item.reason = api == .rateLimited ? "请求受限，请稍后重试。" : "无法连接到得到大脑。"
      if item.attempts > 0, item.attempts <= retryDelays.count {
        item.state = .queued
        item.nextAttempt = Date().addingTimeInterval(retryDelays[item.attempts - 1])
      } else { item.state = .failed }
    case (_, .credentials), (_, .rejected):
      item.state = .failed
      item.reason = api == .credentials ? "鉴权失败，请检查指令凭据。" : "服务拒绝保存，请检查笔记内容和配置。"
    default:
      item.state = .uncertain
      item.reason = "没有收到有效的保存回执，请先在得到大脑中核实，避免重复创建。"
    }
  }
}
