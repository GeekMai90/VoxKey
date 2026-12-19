import AVFoundation

final class Capture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
  // 采集会话的所有修改都在同一串行队列执行。
  private let queue = DispatchQueue(label: "VoxKey.audio")
  private let session = AVCaptureSession()
  private let channel = AsyncStream<Data>.makeStream()
  var stream: AsyncStream<Data> { channel.stream }
  static var devices: [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(
      deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
    ).devices
  }
  func start(_ device: String) async throws {
    guard await AVCaptureDevice.requestAccess(for: .audio) else {
      throw VoxError("请在系统设置的“隐私与安全性 → 麦克风”中允许 VoxKey")
    }
    try Task.checkCancellation()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      queue.async { [self] in
        do {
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
          session.startRunning()
          guard session.isRunning else { throw VoxError("麦克风启动失败") }
          continuation.resume()
        } catch { continuation.resume(throwing: error) }
      }
    }
  }
  func stop() {
    queue.async { [self] in
      session.stopRunning()
      channel.continuation.finish()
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
