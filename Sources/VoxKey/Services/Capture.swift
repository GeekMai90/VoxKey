import AVFoundation
import OSLog
import QuartzCore
import Synchronization

final class Capture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
  // 采集会话的所有修改都在同一串行队列执行。
  private let queue = DispatchQueue(label: "VoxKey.audio", qos: .userInitiated)
  private var session: AVCaptureSession?
  private let stopped = Atomic(false)
  private let channel = AsyncStream<Data>.makeStream()
  var stream: AsyncStream<Data> { channel.stream }

  static func warmUp() {
    // 只触发系统的设备枚举和音频组件加载，不请求权限、不打开输入或启动采集。
    DispatchQueue.global(qos: .userInitiated).async {
      let start = CACurrentMediaTime()
      _ = AVCaptureDevice.default(for: .audio)
      let ms = Int((CACurrentMediaTime() - start) * 1000)
      Logger(subsystem: "com.geekmai.VoxKey", category: "voice-performance")
        .info("Audio device discovery warmed in \(ms) ms")
    }
  }

  static var devices: [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(
      deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
    ).devices
  }
  func start(_ device: String) async throws {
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
          let session = AVCaptureSession()
          self.session = session
          guard
            let mic = device.isEmpty
              ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: device)
          else { throw VoxError("找不到所选麦克风") }
          let input = try AVCaptureDeviceInput(device: mic)
          let output = AVCaptureAudioDataOutput()
          output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
          ]
          output.setSampleBufferDelegate(self, queue: queue)
          guard session.canAddInput(input) else { throw VoxError("无法打开麦克风") }
          session.addInput(input)
          guard session.canAddOutput(output) else { throw VoxError("无法建立录音通道") }
          session.addOutput(output)
          guard !stopped.load(ordering: .relaxed) else { throw CancellationError() }
          session.startRunning()
          guard session.isRunning else { throw VoxError("麦克风启动失败") }
          continuation.resume()
        } catch { continuation.resume(throwing: error) }
      }
    }
  }
  func stop() {
    guard !stopped.exchange(true, ordering: .relaxed) else { return }
    queue.async { [self] in
      // 已排队的音频回调处理完即发送尾包，不等待同步的硬件停机。
      channel.continuation.finish()
      if let session, session.isRunning { session.stopRunning() }
      session = nil
    }
  }
  func captureOutput(
    _ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let block = sample.dataBuffer else { return }
    let size = CMBlockBufferGetDataLength(block)
    var bytes = Data(count: size)
    guard size > 0,
      bytes.withUnsafeMutableBytes({
        CMBlockBufferCopyDataBytes(
          block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
      }) == noErr
    else { return }
    channel.continuation.yield(bytes)
  }
}
