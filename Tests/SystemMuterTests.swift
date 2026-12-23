import AudioToolbox
import CoreAudio
import Foundation

// 在测试模块内替代 CoreAudio 调用，避免回归测试修改真实扬声器音量。
@MainActor private var volume: Float32 = 0.6

@MainActor func AudioObjectHasProperty(
  _ id: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>
) -> Bool {
  address.pointee.mSelector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume
}

@MainActor func AudioObjectIsPropertySettable(
  _ id: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>,
  _ settable: UnsafeMutablePointer<DarwinBoolean>
) -> OSStatus {
  settable.pointee = true
  return noErr
}

@MainActor func AudioObjectGetPropertyData(
  _ id: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>,
  _ qualifierSize: UInt32, _ qualifier: UnsafeRawPointer?,
  _ size: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutableRawPointer
) -> OSStatus {
  switch address.pointee.mSelector {
  case kAudioHardwarePropertyDefaultOutputDevice:
    data.storeBytes(of: AudioDeviceID(12345), as: AudioDeviceID.self)
  case kAudioHardwareServiceDeviceProperty_VirtualMainVolume:
    data.storeBytes(of: volume, as: Float32.self)
  default: return -1
  }
  return noErr
}

@MainActor func AudioObjectSetPropertyData(
  _ id: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>,
  _ qualifierSize: UInt32, _ qualifier: UnsafeRawPointer?,
  _ size: UInt32, _ data: UnsafeRawPointer
) -> OSStatus {
  precondition(id == 12345)
  volume = data.load(as: Float32.self)
  return noErr
}

@main struct SystemMuterTests {
  @MainActor static func main() async throws {
    UserDefaults.standard.setVolatileDomain(
      [SystemMuter.modeKey: "duck"], forName: UserDefaults.argumentDomain)
    let muter = SystemMuter.shared
    func check(_ expected: Float32, _ scenario: String) {
      guard abs(volume - expected) < 0.001 else {
        print("FAIL \(scenario): expected \(expected), got \(volume)")
        exit(1)
      }
    }
    // CI 上每步渐变的实际唤醒时间可能较晚，等待目标值，超时仍按原精度断言。
    func waitForVolume(_ expected: Float32, _ scenario: String) async throws {
      let deadline = ContinuousClock.now + .seconds(3)
      while abs(volume - expected) >= 0.001 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
      }
      check(expected, scenario)
    }
    func duck() async throws {
      muter.muteIfNeeded()
      try await waitForVolume(0.09, "duck")
    }
    try await duck()
    muter.restore()
    muter.restore()
    try await waitForVolume(0.6, "stop followed by job cleanup")

    try await duck()
    muter.restore()
    try await Task.sleep(for: .milliseconds(30))
    muter.restore(immediate: true)
    check(0.6, "quit during restore")

    try await duck()
    muter.restore()
    try await duck()
    muter.restore(immediate: true)
    check(0.6, "rapid restart")

    try await duck()
    volume = 0.4
    muter.restore()
    try await Task.sleep(for: .milliseconds(250))
    check(0.4, "manual adjustment")
    print("SystemMuter tests passed")
  }
}
