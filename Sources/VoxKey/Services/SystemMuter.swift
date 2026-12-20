import CoreAudio
import Foundation
import OSLog

private let muterLogger = Logger(subsystem: "com.geekmai.VoxKey", category: "system-muter")

/// 录音期间临时静音默认音频输出设备，结束或取消时精确恢复原静音状态。
@MainActor
final class SystemMuter {
  static let shared = SystemMuter()
  static let enabledKey = "dictation.muteSystemAudio"

  static var isEnabled: Bool {
    UserDefaults.standard.bool(forKey: enabledKey)
  }

  private var mutedDeviceID: AudioDeviceID?
  private var mutedElements: [AudioObjectPropertyElement] = []

  private init() {}

  func muteIfNeeded() {
    guard Self.isEnabled, mutedDeviceID == nil else { return }
    guard let deviceID = defaultOutputDeviceID() else { return }

    let candidateElements: [AudioObjectPropertyElement] = [
      kAudioObjectPropertyElementMain, 1, 2,
    ]
    var actuallyMuted: [AudioObjectPropertyElement] = []

    for element in candidateElements {
      var addr = muteAddress(element: element)
      guard AudioObjectHasProperty(deviceID, &addr) else { continue }
      var settable: DarwinBoolean = false
      guard AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
        settable.boolValue
      else { continue }

      var currentMute: UInt32 = 0
      var size = UInt32(MemoryLayout<UInt32>.size)
      guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &currentMute) == noErr else {
        continue
      }
      if currentMute != 0 { continue }

      var muteOn: UInt32 = 1
      if AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &muteOn) == noErr {
        actuallyMuted.append(element)
        if element == kAudioObjectPropertyElementMain { break }
      }
    }

    if !actuallyMuted.isEmpty {
      mutedDeviceID = deviceID
      mutedElements = actuallyMuted
      muterLogger.debug("System audio muted for dictation")
    }
  }

  func restore() {
    guard let deviceID = mutedDeviceID else { return }
    let elements = mutedElements
    mutedDeviceID = nil
    mutedElements = []

    var muteOff: UInt32 = 0
    let size = UInt32(MemoryLayout<UInt32>.size)
    for element in elements {
      var addr = muteAddress(element: element)
      _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &muteOff)
    }
    muterLogger.debug("System audio restored")
  }

  private func defaultOutputDeviceID() -> AudioDeviceID? {
    var deviceID = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &addr,
      0,
      nil,
      &size,
      &deviceID
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
    return deviceID
  }

  private func muteAddress(element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyMute,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: element
    )
  }
}
