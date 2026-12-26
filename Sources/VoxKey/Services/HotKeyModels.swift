import Carbon.HIToolbox
import SwiftUI

struct SecondaryShortcut: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var key: String
  var mode: TriggerMode

  init(id: UUID = UUID(), key: String = "", mode: TriggerMode = .hybrid) {
    self.id = id
    self.key = key
    self.mode = mode
  }
}

enum ShortcutSlot: Hashable, Sendable {
  case primaryDictation
  case secondaryDictation(UUID)
  case mode(UUID)
  case action(VoiceAction)
  case reinsertLast

  var voiceAction: VoiceAction {
    switch self {
    case .primaryDictation, .secondaryDictation, .mode, .reinsertLast: .dictation
    case .action(let action): action
    }
  }

  var forcedModeID: UUID? {
    if case .mode(let id) = self { return id }
    return nil
  }
}

/// 支持单独作为语音输入快捷键的修饰键（精确区分左右侧）。
enum SingleModifierKey: String, CaseIterable, Hashable, Sendable {
  case fn = "Fn"
  case leftOption = "左⌥"
  case rightOption = "右⌥"
  case leftCommand = "左⌘"
  case rightCommand = "右⌘"
  case leftControl = "左⌃"
  case rightControl = "右⌃"
  case leftShift = "左⇧"
  case rightShift = "右⇧"

  var displayName: String { rawValue }

  var keyCode: Int64 {
    switch self {
    case .fn: Int64(kVK_Function)
    case .leftOption: Int64(kVK_Option)
    case .rightOption: Int64(kVK_RightOption)
    case .leftCommand: Int64(kVK_Command)
    case .rightCommand: Int64(kVK_RightCommand)
    case .leftControl: Int64(kVK_Control)
    case .rightControl: Int64(kVK_RightControl)
    case .leftShift: Int64(kVK_Shift)
    case .rightShift: Int64(kVK_RightShift)
    }
  }

  init?(keyCode: Int64) {
    switch Int(keyCode) {
    case kVK_Function, 179: self = .fn
    case kVK_Option: self = .leftOption
    case kVK_RightOption: self = .rightOption
    case kVK_Command: self = .leftCommand
    case kVK_RightCommand: self = .rightCommand
    case kVK_Control: self = .leftControl
    case kVK_RightControl: self = .rightControl
    case kVK_Shift: self = .leftShift
    case kVK_RightShift: self = .rightShift
    default: return nil
    }
  }

  /// 使用 IOKit 设备相关掩码（NX_DEVICE*KEYMASK）精确区分左右修饰键；
  /// 若外接键盘未上报设备位，则回退到通用修饰键标志。
  func isDown(rawFlags: UInt64) -> Bool {
    guard rawFlags & genericMask != 0 else { return false }
    guard let (own, other) = deviceMasks else { return true }
    if rawFlags & (own | other) == 0 { return true }
    return rawFlags & own != 0
  }

  private var genericMask: UInt64 {
    switch self {
    case .fn: CGEventFlags.maskSecondaryFn.rawValue
    case .leftOption, .rightOption: CGEventFlags.maskAlternate.rawValue
    case .leftCommand, .rightCommand: CGEventFlags.maskCommand.rawValue
    case .leftControl, .rightControl: CGEventFlags.maskControl.rawValue
    case .leftShift, .rightShift: CGEventFlags.maskShift.rawValue
    }
  }

  private var deviceMasks: (own: UInt64, other: UInt64)? {
    switch self {
    case .leftControl: (0x0000_0001, 0x0000_2000)
    case .rightControl: (0x0000_2000, 0x0000_0001)
    case .leftShift: (0x0000_0002, 0x0000_0004)
    case .rightShift: (0x0000_0004, 0x0000_0002)
    case .leftCommand: (0x0000_0008, 0x0000_0010)
    case .rightCommand: (0x0000_0010, 0x0000_0008)
    case .leftOption: (0x0000_0020, 0x0000_0040)
    case .rightOption: (0x0000_0040, 0x0000_0020)
    case .fn: nil
    }
  }
}

