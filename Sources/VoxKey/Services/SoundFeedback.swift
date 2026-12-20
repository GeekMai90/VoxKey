import AppKit
import Foundation

enum RecordingSound: String, CaseIterable, Identifiable, Sendable {
  case none
  case sound1
  case sound2
  case sound3
  case sound4
  case sound5
  case sound6
  case sound7

  var id: Self { self }

  var title: String {
    switch self {
    case .none: "关闭"
    case .sound1: "音效 1"
    case .sound2: "音效 2"
    case .sound3: "音效 3"
    case .sound4: "音效 4"
    case .sound5: "音效 5"
    case .sound6: "音效 6"
    case .sound7: "音效 7"
    }
  }

  var fileExtension: String? {
    switch self {
    case .none: nil
    case .sound1, .sound2, .sound3, .sound4, .sound7: "wav"
    case .sound5, .sound6: "mp3"
    }
  }

  var bundleURL: URL? {
    guard let ext = fileExtension else { return nil }
    return Bundle.main.url(forResource: rawValue, withExtension: ext)
      ?? Bundle.main.url(forResource: rawValue, withExtension: ext, subdirectory: "Sounds")
  }
}

@MainActor final class SoundFeedback {
  static let shared = SoundFeedback()

  static let startSoundKey = "sound.recording.start"
  static let stopSoundKey = "sound.recording.stop"
  static let startVolumeKey = "sound.recording.startVolume"
  static let stopVolumeKey = "sound.recording.stopVolume"
  static let defaultStartSound: RecordingSound = .sound5
  static let defaultStopSound: RecordingSound = .sound6
  static let defaultVolume: Double = 1.0

  private var cache: [RecordingSound: NSSound] = [:]

  private init() {}

  func playStart(store: UserDefaults = .standard) {
    let raw = store.string(forKey: Self.startSoundKey) ?? Self.defaultStartSound.rawValue
    let sound = RecordingSound(rawValue: raw) ?? Self.defaultStartSound
    let volume = store.object(forKey: Self.startVolumeKey) as? Double ?? Self.defaultVolume
    play(sound, volume: volume)
  }

  func playStop(store: UserDefaults = .standard) {
    let raw = store.string(forKey: Self.stopSoundKey) ?? Self.defaultStopSound.rawValue
    let sound = RecordingSound(rawValue: raw) ?? Self.defaultStopSound
    let volume = store.object(forKey: Self.stopVolumeKey) as? Double ?? Self.defaultVolume
    play(sound, volume: volume)
  }

  func preview(_ sound: RecordingSound, volume: Double = defaultVolume) {
    play(sound, volume: volume)
  }

  private func play(_ sound: RecordingSound, volume: Double) {
    guard sound != .none else { return }
    let clampedVolume = Float(min(max(volume, 0), 1))
    guard clampedVolume > 0 else { return }
    let player: NSSound?
    if let cached = cache[sound] {
      player = cached
    } else if let url = sound.bundleURL, let created = NSSound(contentsOf: url, byReference: true) {
      cache[sound] = created
      player = created
    } else {
      player = nil
    }
    guard let player else { return }
    if player.isPlaying {
      player.stop()
    }
    player.volume = clampedVolume
    player.currentTime = 0
    player.play()
  }
}
