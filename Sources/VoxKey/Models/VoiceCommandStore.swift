import Foundation
import Observation
import VoxKeyKit

@MainActor @Observable final class VoiceCommandStore {
  static let shared = VoiceCommandStore()
  static let didChangeNotification = Notification.Name("com.geekmai.VoxKey.voiceCommandsDidChange")

  private static let directoryName = "VoxKey"
  private static let fileName = "voice-commands.json"

  private(set) var commands: [VoiceCommand] = []
  private(set) var storageWarning: String?
  private var canSave = true
  private let fileURL: URL

  static var defaultFileURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(directoryName, isDirectory: true)
      .appendingPathComponent(fileName)
  }

  init(fileURL: URL = VoiceCommandStore.defaultFileURL) {
    self.fileURL = fileURL
    loadFromDisk()
  }

  func loadFromDisk() {
    let fm = FileManager.default
    guard fm.fileExists(atPath: fileURL.path) else {
      commands = []
      storageWarning = nil
      canSave = true
      return
    }
    do {
      let data = try Data(contentsOf: fileURL)
      let doc = try JSONDecoder().decode(VoiceCommandStoreDocument.self, from: data)
      guard Set(doc.commands.map(\.id)).count == doc.commands.count else {
        throw CocoaError(.fileReadCorruptFile)
      }
      var loaded = doc.commands
      storageWarning = nil
      canSave = true
      // 只升级旧版原始词表，保留用户自定义词表及升级后主动删除的触发词。
      if doc.version == 1,
        let preset = VoiceCommandStoreCatalog.allPresets.first(where: { $0.id == "util.save_getnote" })
      {
        let oldTriggers = ["记录到得到大脑", "记到得到大脑", "得到大脑记录", "记一条笔记", "保存笔记"]
        for index in loaded.indices where loaded[index].actionType == .builtIn
          && loaded[index].actionConfig.builtIn.kind == .saveToGetNote
          && loaded[index].matchMode == .prefix && loaded[index].triggers == oldTriggers
        {
          loaded[index].triggers = preset.triggers
        }
        if loaded != doc.commands {
          if !persist(loaded) { commands = doc.commands }
          return
        }
      }
      commands = loaded
    } catch {
      // 解析失败时保留原文件，不覆盖清空，防止数据丢失。
      commands = []
      canSave = false
      storageWarning =
        "语音指令配置文件读取失败，已保留原文件并暂停写入：\(error.localizedDescription)"
    }
  }

  private static let recentKey = "voiceCommand.recentIDs"
  private(set) var recentIDs = UserDefaults.standard.stringArray(forKey: "voiceCommand.recentIDs") ?? []
  var hotwords: VoiceCommandHotwords {
    VoiceCommandHotwords(commands: commands, recentIDs: UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? [])
  }

  func recordUse(_ id: UUID) {
    let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
    recentIDs = [id.uuidString] + recent.prefix(63)
    UserDefaults.standard.set(recentIDs, forKey: Self.recentKey)
  }

  func command(id: UUID) -> VoiceCommand? {
    commands.first { $0.id == id }
  }

  @discardableResult
  func upsert(_ command: VoiceCommand) -> Bool {
    var loaded = commands
    guard canSave else { return false }
    if let index = loaded.firstIndex(where: { $0.id == command.id }) {
      loaded[index] = command
    } else {
      loaded.append(command)
    }
    return persist(loaded)
  }

  @discardableResult
  func remove(id: UUID) -> Bool {
    var loaded = commands
    guard canSave else { return false }
    loaded.removeAll { $0.id == id }
    return persist(loaded)
  }

  @discardableResult
  func setEnabled(_ enabled: Bool, for id: UUID) -> Bool {
    var loaded = commands
    guard canSave, let index = loaded.firstIndex(where: { $0.id == id }) else { return false }
    loaded[index].enabled = enabled
    guard VoiceCommandConfigValidator.triggerConflicts(loaded[index], against: commands).isEmpty else {
      return false
    }
    return persist(loaded)
  }

  @discardableResult
  func duplicate(id: UUID) -> VoiceCommand? {
    var loaded = commands
    guard canSave, let index = loaded.firstIndex(where: { $0.id == id }) else { return nil }
    let copy = loaded[index].duplicated()
    loaded.insert(copy, at: index + 1)
    guard persist(loaded) else { return nil }
    return copy
  }

  @discardableResult
  func move(fromOffsets: IndexSet, toOffset: Int) -> Bool {
    guard canSave else { return false }
    var reordered = commands
    let moving = fromOffsets.sorted().map { reordered[$0] }
    for idx in fromOffsets.sorted(by: >) {
      reordered.remove(at: idx)
    }
    let adjustedOffset = toOffset - fromOffsets.filter { $0 < toOffset }.count
    let clamped = max(0, min(adjustedOffset, reordered.count))
    reordered.insert(contentsOf: moving, at: clamped)
    return persist(reordered)
  }

  @discardableResult
  private func persist(_ updated: [VoiceCommand]) -> Bool {
    guard canSave else { return false }
    do {
      let fm = FileManager.default
      let dir = fileURL.deletingLastPathComponent()
      try fm.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      let doc = VoiceCommandStoreDocument(version: voiceCommandSchemaVersion, commands: updated)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      let data = try encoder.encode(doc)
      // 临时文件权限和写入均成功后再原子替换，最后才发布新状态。
      let temp = dir.appendingPathComponent(".commands-\(UUID().uuidString)")
      defer { try? fm.removeItem(at: temp) }
      guard fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw CocoaError(.fileWriteUnknown)
      }
      let handle = try FileHandle(forWritingTo: temp)
      defer { try? handle.close() }
      try handle.write(contentsOf: data)
      try handle.synchronize()
      guard rename(temp.path, fileURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      commands = updated
      storageWarning = nil
      NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
      return true
    } catch {
      storageWarning = "语音指令配置保存失败：\(error.localizedDescription)"
      return false
    }
  }
}
