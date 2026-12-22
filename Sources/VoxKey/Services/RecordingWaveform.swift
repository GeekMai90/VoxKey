import Foundation

struct RecordingWaveform {
  static let silence = Array(repeating: 0.0, count: 15)
  private let windowSamples: Int
  private var levels = silence
  private var history = Array(repeating: 0.0, count: 5)
  private var gains = Array(repeating: 1.0, count: silence.count)
  private var remaining = Array(repeating: 0, count: silence.count)
  private var energy = 0.0
  private var count = 0

  init(sampleRate: Double = SpeechAudio.defaultSampleRate) {
    self.windowSamples = max(1, Int((sampleRate * 0.02).rounded()))
  }

  // 按引擎采样率每 20 ms 更新一次，避免动画节奏受录音分包或采样率差异影响。
  mutating func consume(_ data: Data) -> [Double]? {
    var updated = false
    data.withUnsafeBytes { bytes in
      for sample in bytes.bindMemory(to: Int16.self) {
        let value = Double(sample) / 32768
        energy += value * value
        count += 1
        if count == windowSamples {
          let rms = sqrt(energy / Double(count))
          advance(min(1, pow(max(0, rms - 0.002) * 13, 0.62)))
          energy = 0
          count = 0
          updated = true
        }
      }
    }
    return updated ? levels : nil
  }

  private mutating func advance(_ volume: Double) {
    history.insert(volume, at: 0)
    history.removeLast()
    let center = levels.count / 2
    for i in levels.indices {
      // 邻柱错开取最近 80 ms 的音量，左右两侧独立起落。
      let delay = (i * 3 + 4) % history.count
      let signal = 0.35 * volume + 0.65 * history[delay]
      let distance = Double(abs(i - center)) / Double(center)
      let envelope = 1 - 0.58 * pow(distance, 1.55)
      // 每根柱独立保持目标 60–160 ms，平滑追随，静音时不产生额外高度。
      if remaining[i] == 0 {
        gains[i] = Double.random(in: 0.38...1.48)
        remaining[i] = Int.random(in: 3...8)
      }
      remaining[i] -= 1
      let target = envelope * min(1, signal * gains[i])
      let response = target > levels[i] ? 0.56 : 0.31
      levels[i] += (target - levels[i]) * response
      if levels[i] < 0.01 { levels[i] = 0 }
    }
  }
}
