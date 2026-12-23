import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import OSLog

private let muterLogger = Logger(subsystem: "com.geekmai.VoxKey", category: "system-muter")

enum SystemAudioControlMode: String, CaseIterable, Identifiable, Sendable {
  case off
  case duck
  case mute

  var id: String { rawValue }

  var title: String {
    switch self {
    case .off: "关闭"
    case .duck: "压低音量"
    case .mute: "完全静音"
    }
  }
}

/// 录音期间临时压低系统音量（Audio Ducking）或静音默认输出设备，结束/取消/退出时安全恢复。
@MainActor
final class SystemMuter {
  static let shared = SystemMuter()
  static let enabledKey = "dictation.muteSystemAudio"
  static let modeKey = "dictation.systemAudioControlMode"

  /// 压低音量时的目标比例（保留原音量的 15%）。
  private static let duckRatio: Float32 = 0.15
  /// 如果用户录音期间手动调过音量（与程序写入值偏差超过此阈值），恢复时不覆盖用户新音量。
  private static let manualChangeTolerance: Float32 = 0.05

  static var mode: SystemAudioControlMode {
    get {
      let defaults = UserDefaults.standard
      if let raw = defaults.string(forKey: modeKey),
        let parsed = SystemAudioControlMode(rawValue: raw)
      {
        return parsed
      }
      // 兼容旧版布尔开关：之前开启过静音的用户自动沿用“完全静音”。
      return defaults.bool(forKey: enabledKey) ? .mute : .off
    }
    set {
      let defaults = UserDefaults.standard
      defaults.set(newValue.rawValue, forKey: modeKey)
      defaults.set(newValue != .off, forKey: enabledKey)
    }
  }

  static var isEnabled: Bool {
    mode != .off
  }

  private enum VolumeAccess {
    case virtualMain
    case channels([AudioObjectPropertyElement])
  }

  private struct DuckedState {
    let deviceID: AudioDeviceID
    let access: VolumeAccess
    let originalVolume: Float32
    var lastWrittenVolume: Float32
    var restoring = false
  }

  private var mutedDeviceID: AudioDeviceID?
  private var mutedElements: [AudioObjectPropertyElement] = []
  private var duckedState: DuckedState?
  private var fadeTask: Task<Void, Never>?
  private var terminationObserver: NSObjectProtocol?

  private init() {
    terminationObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.restore(immediate: true)
      }
    }
  }

  func muteIfNeeded() {
    let currentMode = Self.mode
    guard currentMode != .off, mutedDeviceID == nil else { return }
    // 连续录音时先完成上一轮恢复，避免把渐变中间值当成新的原音量。
    if duckedState?.restoring == true { restore(immediate: true) }
    guard duckedState == nil else { return }
    guard let deviceID = defaultOutputDeviceID() else { return }

    // 如果设备本来就已经静音，不做任何改动。
    if isDeviceMuted(deviceID) { return }

    fadeTask?.cancel()
    fadeTask = nil

    switch currentMode {
    case .off:
      return
    case .duck:
      startDucking(deviceID: deviceID, targetRatio: Self.duckRatio, smooth: true)
    case .mute:
      if !applyHardwareMute(deviceID: deviceID) {
        // 部分蓝牙耳机（如 AirPods）不支持设置硬件 Mute 属性，自动回退为将音量降至 0。
        startDucking(deviceID: deviceID, targetRatio: 0, smooth: false)
      }
    }
  }

  func restore(immediate: Bool = false) {
    // 停麦和识别任务收尾都可能请求恢复。普通重复请求不能中断正在进行的渐变。
    if duckedState?.restoring == true && !immediate { return }
    fadeTask?.cancel()
    fadeTask = nil

    if let deviceID = mutedDeviceID {
      let elements = mutedElements
      mutedDeviceID = nil
      mutedElements = []

      var muteOff: UInt32 = 0
      let size = UInt32(MemoryLayout<UInt32>.size)
      for element in elements {
        var addr = muteAddress(element: element)
        _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &muteOff)
      }
      muterLogger.debug("System audio unmuted")
    }

    if let state = duckedState {
      guard let currentVolume = readVolume(deviceID: state.deviceID, access: state.access) else {
        duckedState = nil
        muterLogger.error("Cannot read output volume during restore")
        return
      }
      if abs(currentVolume - state.lastWrittenVolume) > Self.manualChangeTolerance {
        duckedState = nil
        muterLogger.info("Skipped volume restore because user adjusted volume during dictation")
        return
      }
      if immediate || abs(state.originalVolume - currentVolume) < 0.01 {
        finishRestore(state)
      } else {
        duckedState?.restoring = true
        fadeTask = Task { @MainActor [weak self] in
          let steps = 5
          for step in 1..<steps {
            guard !Task.isCancelled, let self else { return }
            let progress = Float32(step) / Float32(steps)
            let next = currentVolume + (state.originalVolume - currentVolume) * progress
            if self.writeVolume(next, deviceID: state.deviceID, access: state.access) {
              self.duckedState?.lastWrittenVolume = next
            }
            try? await Task.sleep(for: .milliseconds(20))
          }
          guard !Task.isCancelled else { return }
          self?.finishRestore(state)
        }
      }
    }
  }

  private func finishRestore(_ state: DuckedState) {
    fadeTask = nil
    duckedState = nil
    if !writeVolume(state.originalVolume, deviceID: state.deviceID, access: state.access) {
      muterLogger.error("Failed to restore output volume")
    }
  }

  private func applyHardwareMute(deviceID: AudioDeviceID) -> Bool {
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
      return true
    }
    return false
  }

  private func startDucking(deviceID: AudioDeviceID, targetRatio: Float32, smooth: Bool) {
    guard let access = resolveVolumeAccess(deviceID: deviceID),
      let originalVolume = readVolume(deviceID: deviceID, access: access)
    else {
      muterLogger.debug("Output device does not support volume ducking")
      return
    }
    guard originalVolume > 0.02 else { return }

    let targetVolume = max(0, min(originalVolume, originalVolume * targetRatio))
    guard originalVolume - targetVolume > 0.01 else { return }

    duckedState = DuckedState(
      deviceID: deviceID,
      access: access,
      originalVolume: originalVolume,
      lastWrittenVolume: originalVolume
    )

    if !smooth {
      if writeVolume(targetVolume, deviceID: deviceID, access: access) {
        duckedState?.lastWrittenVolume = targetVolume
        muterLogger.debug("System audio volume lowered to \(targetVolume) (fallback mute)")
      } else {
        duckedState = nil
      }
      return
    }

    fadeTask = Task { @MainActor [weak self] in
      let steps = 5
      for step in 1...steps {
        guard !Task.isCancelled, let self, self.duckedState?.deviceID == deviceID else { return }
        let progress = Float32(step) / Float32(steps)
        let next = originalVolume + (targetVolume - originalVolume) * progress
        if self.writeVolume(next, deviceID: deviceID, access: access) {
          self.duckedState?.lastWrittenVolume = next
        }
        if step < steps {
          try? await Task.sleep(for: .milliseconds(18))
        }
      }
      muterLogger.debug("System audio ducked from \(originalVolume) to \(targetVolume)")
    }
  }

  private func isDeviceMuted(_ deviceID: AudioDeviceID) -> Bool {
    for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
      var addr = muteAddress(element: element)
      guard AudioObjectHasProperty(deviceID, &addr) else { continue }
      var muted: UInt32 = 0
      var size = UInt32(MemoryLayout<UInt32>.size)
      if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted) == noErr {
        if muted != 0 { return true }
        if element == kAudioObjectPropertyElementMain { return false }
      }
    }
    return false
  }

  private func resolveVolumeAccess(deviceID: AudioDeviceID) -> VolumeAccess? {
    var virtualAddr = virtualMainVolumeAddress()
    if AudioObjectHasProperty(deviceID, &virtualAddr) {
      var settable: DarwinBoolean = false
      if AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr,
        settable.boolValue
      {
        return .virtualMain
      }
    }

    var channels: [AudioObjectPropertyElement] = []
    for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
      var addr = scalarVolumeAddress(element: element)
      guard AudioObjectHasProperty(deviceID, &addr) else { continue }
      var settable: DarwinBoolean = false
      if AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
        settable.boolValue
      {
        channels.append(element)
        if element == kAudioObjectPropertyElementMain { break }
      }
    }
    return channels.isEmpty ? nil : .channels(channels)
  }

  private func readVolume(deviceID: AudioDeviceID, access: VolumeAccess) -> Float32? {
    var volume: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    switch access {
    case .virtualMain:
      var addr = virtualMainVolumeAddress()
      guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &volume) == noErr else {
        return nil
      }
      return volume
    case .channels(let elements):
      var values: [Float32] = []
      for element in elements {
        var addr = scalarVolumeAddress(element: element)
        var channelVolume: Float32 = 0
        var channelSize = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &channelSize, &channelVolume)
          == noErr
        {
          values.append(channelVolume)
        }
      }
      guard !values.isEmpty else { return nil }
      return values.reduce(0, +) / Float32(values.count)
    }
  }

  @discardableResult
  private func writeVolume(_ volume: Float32, deviceID: AudioDeviceID, access: VolumeAccess)
    -> Bool
  {
    var clamped = max(0, min(1, volume))
    let size = UInt32(MemoryLayout<Float32>.size)
    switch access {
    case .virtualMain:
      var addr = virtualMainVolumeAddress()
      return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &clamped) == noErr
    case .channels(let elements):
      var succeeded = false
      for element in elements {
        var addr = scalarVolumeAddress(element: element)
        if AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &clamped) == noErr {
          succeeded = true
        }
      }
      return succeeded
    }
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

  private func virtualMainVolumeAddress() -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
  }

  private func scalarVolumeAddress(element: AudioObjectPropertyElement)
    -> AudioObjectPropertyAddress
  {
    AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyVolumeScalar,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: element
    )
  }
}
