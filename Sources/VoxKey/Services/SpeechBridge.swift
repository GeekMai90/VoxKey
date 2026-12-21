import Foundation
@_exported import VoxKeyKit

extension SpeechService {
  /// 将主 App 的持久化服务模型映射为 `VoxKeyKit` 纯配置结构体。
  func toConfig() -> SpeechServiceConfig {
    SpeechServiceConfig(
      name: name,
      apiKey: apiKey,
      model: model,
      resourceID: resourceID,
      defaultResourceID: provider.defaultResourceID,
      boostingTableID: boostingTableID,
      correctTableID: correctTableID,
      accuracyFirst: UserDefaults.standard.bool(forKey: DoubaoSpeechProviderAdapter.accuracyKey)
    )
  }
}

extension SpeechRecognitionProviderAdapter {
  func capabilities(for service: SpeechService) -> SpeechProviderCapabilities {
    capabilities(for: service.toConfig())
  }

  func historyDisplayName(for service: SpeechService) -> String {
    historyDisplayName(for: service.toConfig())
  }

  func warmUp(service: SpeechService, context: SpeechContext) -> (any SpeechWarmupHandle)? {
    warmUp(config: service.toConfig(), context: context)
  }

  func validate(service: SpeechService) async throws -> String {
    let config = service.toConfig()
    let caps = capabilities(for: config)
    let probeAudio = try SpeechAudio.loadProbePCM(sampleRate: caps.sampleRate, bundle: .main)
    return try await validate(config: config, probeAudio: probeAudio)
  }

  func recognize(
    service: SpeechService,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    warmup: (any SpeechWarmupHandle)? = nil,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> String {
    try await recognize(
      config: service.toConfig(),
      words: words,
      context: context,
      audio: audio,
      warmup: warmup,
      onPartial: onPartial
    )
  }

  func recognize(service: SpeechService, words: [String], audio: AsyncStream<Data>) async throws
    -> String
  {
    try await recognize(
      config: service.toConfig(),
      words: words,
      context: SpeechContext(hotwords: words),
      audio: audio,
      warmup: nil,
      onPartial: nil
    )
  }
}
