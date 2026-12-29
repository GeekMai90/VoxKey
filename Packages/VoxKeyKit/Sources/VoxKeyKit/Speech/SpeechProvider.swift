import Foundation

public struct VoxError: LocalizedError, Equatable, Sendable {
  public let message: String
  public let retryable: Bool

  public init(_ text: String, retryable: Bool = true) {
    message = text
    self.retryable = retryable
  }

  public var errorDescription: String? { message }
}

public struct SpeechContext: Sendable, Equatable {
  public var hotwords: [String]
  public var texts: [String]
  public var accuracyFirstOverride: Bool?
  public var protectLiveDictation = false

  public init(
    hotwords: [String] = [],
    texts: [String] = [],
    accuracyFirstOverride: Bool? = nil
  ) {
    self.hotwords = hotwords
    self.texts = texts
    self.accuracyFirstOverride = accuracyFirstOverride
  }

  public var isEmpty: Bool {
    hotwords.isEmpty && texts.isEmpty
  }
}

/// 纯数据化的语音服务配置，解耦 App 持久化模型与底层引擎适配器。
public struct SpeechServiceConfig: Sendable, Equatable {
  public var name: String
  public var apiKey: String
  public var model: String
  public var resourceID: String
  public var defaultResourceID: String
  public var boostingTableID: String
  public var correctTableID: String
  public var accuracyFirst: Bool

  public init(
    name: String,
    apiKey: String = "",
    model: String = "",
    resourceID: String = "",
    defaultResourceID: String = "",
    boostingTableID: String = "",
    correctTableID: String = "",
    accuracyFirst: Bool = false
  ) {
    self.name = name
    self.apiKey = apiKey
    self.model = model
    self.resourceID = resourceID
    self.defaultResourceID = defaultResourceID
    self.boostingTableID = boostingTableID
    self.correctTableID = correctTableID
    self.accuracyFirst = accuracyFirst
  }
}

/// 单个语音识别引擎的能力与音频参数声明，供录音采集、上下文采集、保活和 UI 自动适配。
public struct SpeechProviderCapabilities: Sendable, Equatable {
  /// 引擎期望的 Int16 单声道 PCM 采样率（如豆包/Gemini 为 16_000，OpenAI Realtime 为 24_000）。
  public let sampleRate: Double
  /// 是否支持录音期间实时返回字幕预览。
  public let supportsStreamingPreview: Bool
  /// 是否支持注入当前窗口/光标上下文。
  public let supportsWindowContext: Bool
  /// 是否支持热词或自定义词表。
  public let supportsHotwords: Bool
  /// 热词 token 预算（nil 表示不按 token 预算裁剪）。
  public let hotwordTokenBudget: Int?
  /// 麦克风短暂断流时发送静音帧保活的间隔（nil 表示引擎不需要静音保活）。
  public let keepAliveInterval: Duration?
  /// 是否要求配置 API Key（为未来本地模型或免 Key 引擎预留）。
  public let requiresAPIKey: Bool

  public init(
    sampleRate: Double,
    supportsStreamingPreview: Bool,
    supportsWindowContext: Bool,
    supportsHotwords: Bool,
    hotwordTokenBudget: Int?,
    keepAliveInterval: Duration?,
    requiresAPIKey: Bool
  ) {
    self.sampleRate = sampleRate
    self.supportsStreamingPreview = supportsStreamingPreview
    self.supportsWindowContext = supportsWindowContext
    self.supportsHotwords = supportsHotwords
    self.hotwordTokenBudget = hotwordTokenBudget
    self.keepAliveInterval = keepAliveInterval
    self.requiresAPIKey = requiresAPIKey
  }

  /// Int16 单声道 PCM 每秒字节数。
  public var bytesPerSecond: Int {
    max(2, Int(sampleRate) * MemoryLayout<Int16>.size)
  }

  /// 200ms 音频帧字节数（用于静音保活或分包）。
  public var frame200msBytes: Int {
    let raw = Int(sampleRate * 0.2) * MemoryLayout<Int16>.size
    return max(2, raw - (raw % 2))
  }

  /// 最短有效音频字节数（约 100ms），用于过滤空白/极短音频。
  public var minimumAudioBytes: Int {
    let raw = Int(sampleRate * 0.1) * MemoryLayout<Int16>.size
    return max(2, raw - (raw % 2))
  }
}

/// 实时流式识别的阶段性字幕快照，区分服务端已定稿（definite）与识别中（interim）文本。
public struct SpeechPartialTranscript: Sendable, Equatable {
  public var confirmed: String
  public var interim: String

  /// 仅供提前润色使用。长录音用已通过检查的前段终稿替代旧字幕，不改变预览或切段依据。
  public internal(set) var polishText: String?
  /// 所有分段已收到终帧，拼接仍待复核。此事件不能更新实时字幕或失败草稿。
  public internal(set) var polishOnly = false
  public internal(set) var hasHardCut = false

  public init(confirmed: String = "", interim: String = "") {
    self.confirmed = confirmed
    self.interim = interim
  }

  public var fullText: String {
    confirmed + interim
  }

  public var isEmpty: Bool {
    confirmed.isEmpty && interim.isEmpty
  }

  /// 是否刚好停在服务端已定稿句尾（存在定稿文本且当前无未定稿尾句）。
  public var endsAtDefiniteBoundary: Bool {
    !confirmed.isEmpty && interim.isEmpty
  }
}

/// 录音开始瞬间发起的连接预热句柄（可承载 WebSocket 预建连、HTTP TLS 预热或本地模型唤醒）。
public protocol SpeechWarmupHandle: AnyObject, Sendable {
  func cancelIfUnused()
}

/// 所有语音识别引擎统一实现的适配器协议。
public protocol SpeechRecognitionProviderAdapter: Sendable {
  func capabilities(for config: SpeechServiceConfig) -> SpeechProviderCapabilities
  func historyDisplayName(for config: SpeechServiceConfig) -> String
  func warmUp(config: SpeechServiceConfig, context: SpeechContext) -> (any SpeechWarmupHandle)?
  func validate(config: SpeechServiceConfig, probeAudio: Data) async throws -> String
  func recognize(
    config: SpeechServiceConfig,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    warmup: (any SpeechWarmupHandle)?,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> String
}

public extension SpeechRecognitionProviderAdapter {
  func historyDisplayName(for config: SpeechServiceConfig) -> String {
    let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
    return model.isEmpty ? config.name : "\(config.name) · \(model)"
  }

  func warmUp(config: SpeechServiceConfig, context: SpeechContext) -> (any SpeechWarmupHandle)? {
    nil
  }

  func recognize(
    config: SpeechServiceConfig,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    onPartial: (@Sendable (SpeechPartialTranscript) -> Void)?
  ) async throws -> String {
    try await recognize(
      config: config,
      words: words,
      context: context,
      audio: audio,
      warmup: nil,
      onPartial: onPartial
    )
  }

  func recognize(
    config: SpeechServiceConfig,
    words: [String],
    context: SpeechContext,
    audio: AsyncStream<Data>,
    warmup: (any SpeechWarmupHandle)? = nil,
    onPartialText: (@Sendable (String) -> Void)?
  ) async throws -> String {
    let mapped: (@Sendable (SpeechPartialTranscript) -> Void)?
    if let callback = onPartialText {
      mapped = { partial in
        let text = partial.fullText
        if !text.isEmpty { callback(text) }
      }
    } else {
      mapped = nil
    }
    return try await recognize(
      config: config,
      words: words,
      context: context,
      audio: audio,
      warmup: warmup,
      onPartial: mapped
    )
  }

  func recognize(config: SpeechServiceConfig, words: [String], audio: AsyncStream<Data>)
    async throws -> String
  {
    try await recognize(
      config: config,
      words: words,
      context: SpeechContext(hotwords: words),
      audio: audio,
      warmup: nil,
      onPartial: nil
    )
  }
}
