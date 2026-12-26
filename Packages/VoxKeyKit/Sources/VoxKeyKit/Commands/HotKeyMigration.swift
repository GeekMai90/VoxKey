import Foundation

/// 语音指令与选区语音编辑的默认快捷键及旧版升级一次性迁移逻辑（文档第 1.1、7、11.2 节）。
public enum VoiceCommandShortcutMigration {
  public static let migrationFlagKey = "shortcut.migration.voiceCommand.v1"
  public static let voiceCommandDefaultKey = "Fn⌃"
  public static let editSelectionNewDefaultKey = "Fn⌥"
  public static let editSelectionLegacyDefaultKey = "Fn⌃"

  public struct State: Equatable, Sendable {
    /// `nil` 表示从未写入过配置；`""` 表示用户明确清空；非空为具体快捷键。
    public var editSelectionKey: String?
    public var voiceCommandKey: String?
    /// 除 `editSelection` 与 `voiceCommand` 之外，所有已被占用的快捷键（主听写、辅助听写、模式、问答、翻译、重贴）。
    public var otherOccupiedKeys: Set<String>
    public var migrationCompleted: Bool

    public init(
      editSelectionKey: String?,
      voiceCommandKey: String?,
      otherOccupiedKeys: Set<String>,
      migrationCompleted: Bool
    ) {
      self.editSelectionKey = editSelectionKey
      self.voiceCommandKey = voiceCommandKey
      self.otherOccupiedKeys = otherOccupiedKeys
      self.migrationCompleted = migrationCompleted
    }
  }

  public struct Plan: Equatable, Sendable {
    public var newEditSelectionKey: String?
    public var newVoiceCommandKey: String?
    public var shouldMarkCompleted: Bool
    public var conflictWarning: String?

    public init(
      newEditSelectionKey: String? = nil,
      newVoiceCommandKey: String? = nil,
      shouldMarkCompleted: Bool = false,
      conflictWarning: String? = nil
    ) {
      self.newEditSelectionKey = newEditSelectionKey
      self.newVoiceCommandKey = newVoiceCommandKey
      self.shouldMarkCompleted = shouldMarkCompleted
      self.conflictWarning = conflictWarning
    }
  }

  public static func evaluate(_ state: State) -> Plan {
    if state.migrationCompleted {
      return Plan()
    }

    var occupied = state.otherOccupiedKeys
    var editKey = state.editSelectionKey
    var cmdKey = state.voiceCommandKey
    var newEdit: String?
    var newCmd: String?
    var warnings: [String] = []

    // 情况 1：首次安装（editSelection 与 voiceCommand 均未设置过）
    if editKey == nil && cmdKey == nil {
      if !occupied.contains(voiceCommandDefaultKey) {
        newCmd = voiceCommandDefaultKey
        cmdKey = voiceCommandDefaultKey
        occupied.insert(voiceCommandDefaultKey)
      } else {
        warnings.append("语音指令默认快捷键 \(voiceCommandDefaultKey) 已被占用，请在「快捷键」中重新设置")
      }

      if !occupied.contains(editSelectionNewDefaultKey) {
        newEdit = editSelectionNewDefaultKey
        editKey = editSelectionNewDefaultKey
        occupied.insert(editSelectionNewDefaultKey)
      } else {
        warnings.append("选区语音编辑默认快捷键 \(editSelectionNewDefaultKey) 已被占用，请在「快捷键」中重新设置")
      }

      return Plan(
        newEditSelectionKey: newEdit,
        newVoiceCommandKey: newCmd,
        shouldMarkCompleted: true,
        conflictWarning: warnings.isEmpty ? nil : warnings.joined(separator: "；")
      )
    }

    // 情况 2：旧版升级，选区语音编辑原为 Fn⌃
    if editKey == editSelectionLegacyDefaultKey {
      let fnOptionUsedByCmd = (cmdKey == editSelectionNewDefaultKey)
      if !occupied.contains(editSelectionNewDefaultKey) && !fnOptionUsedByCmd {
        newEdit = editSelectionNewDefaultKey
        editKey = editSelectionNewDefaultKey
        occupied.insert(editSelectionNewDefaultKey)

        if cmdKey == nil {
          if !occupied.contains(voiceCommandDefaultKey) {
            newCmd = voiceCommandDefaultKey
            occupied.insert(voiceCommandDefaultKey)
          } else {
            warnings.append("语音指令默认快捷键 \(voiceCommandDefaultKey) 已被占用，请在「快捷键」中设置")
          }
        }
      } else {
        // Fn⌥ 已被占用：保留旧绑定 Fn⌃，不强行覆盖，提示用户处理
        warnings.append(
          "检测到 \(editSelectionNewDefaultKey) 已被占用，已保留「选区语音编辑」的 \(editSelectionLegacyDefaultKey) 绑定，请前往「设置 → 快捷键」为「语音指令」设置快捷键"
        )
      }

      return Plan(
        newEditSelectionKey: newEdit,
        newVoiceCommandKey: newCmd,
        shouldMarkCompleted: true,
        conflictWarning: warnings.isEmpty ? nil : warnings.joined(separator: "；")
      )
    }

    // 情况 3：用户自定义了选区语音编辑，或明确清空了选区语音编辑（""）
    if let existingEdit = editKey, !existingEdit.isEmpty {
      occupied.insert(existingEdit)
    }

    if editKey == nil {
      if !occupied.contains(editSelectionNewDefaultKey) && cmdKey != editSelectionNewDefaultKey {
        newEdit = editSelectionNewDefaultKey
        occupied.insert(editSelectionNewDefaultKey)
      }
    }

    if cmdKey == nil {
      if !occupied.contains(voiceCommandDefaultKey) {
        newCmd = voiceCommandDefaultKey
        occupied.insert(voiceCommandDefaultKey)
      } else {
        warnings.append("语音指令默认快捷键 \(voiceCommandDefaultKey) 已被其他功能占用，请在「设置 → 快捷键」中重新设置")
      }
    }

    return Plan(
      newEditSelectionKey: newEdit,
      newVoiceCommandKey: newCmd,
      shouldMarkCompleted: true,
      conflictWarning: warnings.isEmpty ? nil : warnings.joined(separator: "；")
    )
  }
}
