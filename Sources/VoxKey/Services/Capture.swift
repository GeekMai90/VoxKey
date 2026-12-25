import AVFoundation
import AudioToolbox
import CoreAudio
import Observation
import OSLog
import QuartzCore
import Synchronization

struct AudioInputDevice: Identifiable, Equatable, Sendable {
  let id: AudioDeviceID
  let uid: String
  let name: String
}

/// 基于 CoreAudio 的麦克风设备管理器：
/// - 过滤隐藏的私有/聚合音频设备（`kAudioDevicePropertyIsHidden`）；
/// - 实时监听设备热拔插与系统默认输入变化；
/// - 同时保存 `mic`（UID）与 `micName`，外接麦拔出时保留偏好并标注「未连接」，期间自动回退系统默认麦，插回后无缝恢复。
@MainActor @Observable final class AudioDeviceManager {
  static let shared = AudioDeviceManager()
  static let uidStorageKey = "mic"
  static let nameStorageKey = "micName"

  var devices: [AudioInputDevice] = []
  var defaultDeviceName: String?
  var selectedUID: String = ""
  var selectedName: String = ""

  private var isObserving = false

  private init() {
    selectedUID = UserDefaults.standard.string(forKey: Self.uidStorageKey) ?? ""
    selectedName = UserDefaults.standard.string(forKey: Self.nameStorageKey) ?? ""
    refresh()
    startObserving()
  }

  var defaultOptionTitle: String {
    if let defaultDeviceName, !defaultDeviceName.isEmpty {
      return "系统默认（\(defaultDeviceName)）"
    }
    return "系统默认"
  }

  var disconnectedSelection: (uid: String, name: String)? {
    guard !selectedUID.isEmpty, !devices.contains(where: { $0.uid == selectedUID }) else {
      return nil
    }
    let display = selectedName.isEmpty ? "已选麦克风" : selectedName
    return (selectedUID, display)
  }

  func select(uid: String) {
    selectedUID = uid
    UserDefaults.standard.set(uid, forKey: Self.uidStorageKey)
    if uid.isEmpty {
      selectedName = ""
      UserDefaults.standard.removeObject(forKey: Self.nameStorageKey)
    } else if let matched = devices.first(where: { $0.uid == uid }) {
      selectedName = matched.name
      UserDefaults.standard.set(matched.name, forKey: Self.nameStorageKey)
    }
  }

  func refresh() {
    let list = Self.queryInputDevices()
    let defaultName = Self.queryDefaultInputName()
    devices = list
    defaultDeviceName = defaultName
    if !selectedUID.isEmpty,
      let matched = list.first(where: { $0.uid == selectedUID }),
      selectedName != matched.name
    {
      selectedName = matched.name
      UserDefaults.standard.set(matched.name, forKey: Self.nameStorageKey)
    }
  }

  private func startObserving() {
    guard !isObserving else { return }
    isObserving = true
    for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
      var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
      )
      AudioObjectAddPropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject), &address, .main
      ) { _, _ in
        MainActor.assumeIsolated {
          AudioDeviceManager.shared.refresh()
        }
      }
    }
  }

  nonisolated static func queryInputDevices() -> [AudioInputDevice] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard
      AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
      size > 0
    else { return [] }

    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
    else { return [] }

    return ids.compactMap { id in
      guard !isHidden(id), inputChannelCount(id) > 0,
        let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
        let name = stringProperty(id, kAudioObjectPropertyName)
      else { return nil }
      return AudioInputDevice(id: id, uid: uid, name: name)
    }
  }

  nonisolated static func queryDefaultInputName() -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
      id != 0
    else { return nil }
    return stringProperty(id, kAudioObjectPropertyName)
  }

  private nonisolated static func isHidden(_ id: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyIsHidden,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var hidden: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &hidden) == noErr else {
      return false
    }
    return hidden != 0
  }

  private nonisolated static func inputChannelCount(_ id: AudioDeviceID) -> Int {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
      return 0
    }
    let raw = UnsafeMutableRawPointer.allocate(
      byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(
      raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
  }

  private nonisolated static func stringProperty(
    _ id: AudioObjectID, _ selector: AudioObjectPropertySelector
  ) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
      let value
    else { return nil }
    return value.takeRetainedValue() as String
  }
}

/// 基于 `AVAudioEngine` 的低延迟麦克风采集器：
/// - 相比 `AVCaptureSession` 冷启动更轻更快；
/// - 保留 MacBook 硬件原生阵列的清晰收音，不强制开启 `voiceProcessing`（避免蓝牙/AirPods 掉音质与系统压音）；
/// - 使用高精度 `AVAudioConverter` 将硬件采样率（常见 48kHz Float32）实时抗混叠重采样为 16kHz 单声道 16-bit PCM；
/// - 监听 `AVAudioEngineConfigurationChange` 与外接麦断开通知，热拔插外接麦时自动平滑回退到系统默认麦而不静音。
final class Capture: NSObject, @unchecked Sendable {
  private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "voice-performance")

  // 采集引擎与重连逻辑全部在同一串行队列执行。
  private let queue = DispatchQueue(label: "VoxKey.audio", qos: .userInitiated)
  private var engine: AVAudioEngine?
  private var preferredDeviceUID = ""
  private var targetSampleRate: Double = SpeechAudio.defaultSampleRate
  private var configObserver: NSObjectProtocol?
  private var disconnectObserver: NSObjectProtocol?
  private var isRecovering = false
  private let pendingRecovery = Atomic<Bool>(false)
  private let stopped = Atomic(false)
  private let channel = AsyncStream<Data>.makeStream()
  var diagnostics: SpeechDiagnostics?
  var stream: AsyncStream<Data> { channel.stream }

  static func warmUp() {
    // 只触发系统的设备枚举与音频组件加载，不请求权限、不打开输入或启动采集。
    DispatchQueue.global(qos: .userInitiated).async {
      let start = CACurrentMediaTime()
      _ = AVCaptureDevice.default(for: .audio)
      _ = audioInputDeviceID(forUID: "")
      let ms = Int((CACurrentMediaTime() - start) * 1000)
      logger.info("Audio device discovery warmed in \(ms) ms")
    }
  }

  static var devices: [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(
      deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
    ).devices
  }

  func start(_ device: String, sampleRate: Double = SpeechAudio.defaultSampleRate) async throws {
    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
      _ = await AVCaptureDevice.requestAccess(for: .audio)
    }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      throw VoxError("请在系统设置的“隐私与安全性 → 麦克风”中允许 VoxKey")
    }
    try Task.checkCancellation()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      queue.async { [self] in
        do {
          guard !stopped.load(ordering: .relaxed) else { throw CancellationError() }
          preferredDeviceUID = device
          targetSampleRate = sampleRate
          try startEngineLocked(
            deviceUID: device, sampleRate: sampleRate, allowDefaultFallback: true)
          installDisconnectObserverLocked()
          continuation.resume()
        } catch {
          teardownEngineLocked()
          removeDisconnectObserverLocked()
          continuation.resume(throwing: error)
        }
      }
    }
  }

  func stop() {
    guard !stopped.exchange(true, ordering: .relaxed) else { return }
    queue.async { [self] in
      // 已排队的音频回调处理完即发送尾包，不等待额外清理。
      channel.continuation.finish()
      removeDisconnectObserverLocked()
      teardownEngineLocked()
    }
  }

  // MARK: - Engine Lifecycle (runs on `queue`)

  private func startEngineLocked(
    deviceUID: String, sampleRate: Double, allowDefaultFallback: Bool
  ) throws {
    teardownEngineLocked()

    let newEngine = AVAudioEngine()
    let inputNode = newEngine.inputNode

    if !deviceUID.isEmpty {
      if let targetID = Self.audioInputDeviceID(forUID: deviceUID) {
        let status = Self.setInputDevice(targetID, on: inputNode)
        if status != noErr {
          Self.logger.warning(
            "Failed to bind preferred mic \(deviceUID, privacy: .public) (OSStatus \(status)); falling back to default"
          )
          if !allowDefaultFallback {
            throw VoxError("无法切换到所选麦克风")
          }
        }
      } else if !allowDefaultFallback {
        throw VoxError("找不到所选麦克风")
      } else {
        Self.logger.info(
          "Preferred mic \(deviceUID, privacy: .public) unavailable; falling back to system default"
        )
      }
    }

    let hardwareFormat = inputNode.outputFormat(forBus: 0)
    guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
      throw VoxError("没有可用的麦克风输入设备")
    }

    let targetFormat = SpeechAudio.pcmFormat(sampleRate: sampleRate)
    guard let converter = AVAudioConverter(from: hardwareFormat, to: targetFormat) else {
      throw VoxError("无法初始化音频采样转换器")
    }
    converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

    let diagnostics = self.diagnostics
    let continuation = channel.continuation

    // 1024 帧（48kHz 下约 21ms）兼顾低延迟、平滑波形与低 CPU 占用。
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: hardwareFormat) { [weak self] buffer, _ in
      guard let self, !self.stopped.load(ordering: .relaxed), buffer.frameLength > 0 else { return }
      diagnostics?.microphoneFrame()
      let ratio = targetFormat.sampleRate / buffer.format.sampleRate
      let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
      guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity)
      else { return }

      var didProvide = false
      var convertError: NSError?
      let status = converter.convert(to: converted, error: &convertError) { _, outStatus in
        if didProvide {
          outStatus.pointee = .noDataNow
          return nil
        }
        didProvide = true
        outStatus.pointee = .haveData
        return buffer
      }

      guard status != .error, convertError == nil, converted.frameLength > 0,
        let channelData = converted.int16ChannelData
      else { return }

      let byteCount = Int(converted.frameLength) * MemoryLayout<Int16>.size
      continuation.yield(Data(bytes: channelData[0], count: byteCount))
    }

    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: newEngine,
      queue: nil
    ) { [weak self] _ in
      self?.scheduleRecovery(reason: "AVAudioEngineConfigurationChange")
    }

    newEngine.prepare()
    do {
      try newEngine.start()
    } catch {
      teardownEngineLocked()
      throw VoxError("麦克风启动失败：\(error.localizedDescription)")
    }
    guard newEngine.isRunning else {
      teardownEngineLocked()
      throw VoxError("麦克风启动失败")
    }
    engine = newEngine
  }

  private func teardownEngineLocked() {
    if let configObserver {
      NotificationCenter.default.removeObserver(configObserver)
      self.configObserver = nil
    }
    if let engine {
      engine.inputNode.removeTap(onBus: 0)
      if engine.isRunning {
        engine.stop()
      }
      engine.reset()
      self.engine = nil
    }
  }

  private func installDisconnectObserverLocked() {
    removeDisconnectObserverLocked()
    disconnectObserver = NotificationCenter.default.addObserver(
      forName: AVCaptureDevice.wasDisconnectedNotification,
      object: nil,
      queue: nil
    ) { [weak self] notification in
      guard let device = notification.object as? AVCaptureDevice,
        device.hasMediaType(.audio)
      else { return }
      self?.scheduleRecovery(reason: "Mic disconnected: \(device.localizedName)")
    }
  }

  private func removeDisconnectObserverLocked() {
    if let disconnectObserver {
      NotificationCenter.default.removeObserver(disconnectObserver)
      self.disconnectObserver = nil
    }
  }

  private func scheduleRecovery(reason: String) {
    guard !stopped.load(ordering: .relaxed) else { return }
    // 合并毫秒内叠加触发的 AVAudioEngineConfigurationChange 与 wasDisconnectedNotification，避免连续重建两次引擎。
    guard
      pendingRecovery.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing)
        .exchanged
    else { return }
    // 绝不在通知回调线程同步拆建引擎，避免 CoreAudio 死锁；稍作防抖后在串行队列平滑重建。
    queue.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
      guard let self else { return }
      defer { self.pendingRecovery.store(false, ordering: .releasing) }
      guard !self.stopped.load(ordering: .relaxed), !self.isRecovering else { return }
      self.isRecovering = true
      defer { self.isRecovering = false }
      Self.logger.info("Recovering audio engine (\(reason, privacy: .public))")
      do {
        try self.startEngineLocked(
          deviceUID: self.preferredDeviceUID,
          sampleRate: self.targetSampleRate,
          allowDefaultFallback: true
        )
        Self.logger.info("Audio engine recovered cleanly")
      } catch {
        Self.logger.error(
          "Audio engine recovery with preferred mic failed: \(error.localizedDescription, privacy: .public); retrying system default"
        )
        do {
          try self.startEngineLocked(
            deviceUID: "",
            sampleRate: self.targetSampleRate,
            allowDefaultFallback: true
          )
          Self.logger.info("Audio engine recovered on system default mic")
        } catch {
          Self.logger.error(
            "Audio engine fallback failed: \(error.localizedDescription, privacy: .public)"
          )
        }
      }
    }
  }

  // MARK: - CoreAudio Device Lookup

  private static func setInputDevice(_ deviceID: AudioDeviceID, on inputNode: AVAudioInputNode)
    -> OSStatus
  {
    guard let audioUnit = inputNode.audioUnit else { return kAudioUnitErr_NoConnection }
    var mutableID = deviceID
    return AudioUnitSetProperty(
      audioUnit,
      kAudioOutputUnitProperty_CurrentDevice,
      kAudioUnitScope_Global,
      0,
      &mutableID,
      UInt32(MemoryLayout<AudioDeviceID>.size)
    )
  }

  private static func audioInputDeviceID(forUID targetUID: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    guard
      AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
      dataSize > 0
    else { return nil }

    let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr
    else { return nil }

    guard !targetUID.isEmpty else { return nil }
    for id in deviceIDs where hasInputStreams(id) {
      if deviceUID(for: id) == targetUID {
        return id
      }
    }
    return nil
  }

  private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreams,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr else {
      return false
    }
    return dataSize > 0
  }

  private static func deviceUID(for deviceID: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceUID,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var uid: Unmanaged<CFString>?
    var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &uid) == noErr,
      let value = uid?.takeRetainedValue()
    else { return nil }
    return value as String
  }
}
