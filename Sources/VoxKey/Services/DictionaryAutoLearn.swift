import AppKit
import Foundation
import OSLog

private let autoLearnLogger = Logger(
  subsystem: "com.geekmai.VoxKey", category: "dictionary-auto-learn")

@MainActor final class DictionaryAutoLearn {
  static let shared = DictionaryAutoLearn()

  private struct PendingCandidate: Codable {
    var term: String
    var wrongForms: [String] = []
    var count: Int
    var lastSeen: Date

    enum CodingKeys: String, CodingKey {
      case term, wrongForms, count, lastSeen
    }

    init(term: String, wrongForms: [String] = [], count: Int, lastSeen: Date) {
      self.term = term
      self.wrongForms = wrongForms
      self.count = count
      self.lastSeen = lastSeen
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      term = try container.decode(String.self, forKey: .term)
      wrongForms = try container.decodeIfPresent([String].self, forKey: .wrongForms) ?? []
      count = try container.decode(Int.self, forKey: .count)
      lastSeen = try container.decode(Date.self, forKey: .lastSeen)
    }
  }

  private struct Session {
    let insertedText: String
    let element: AXUIElement
    let pid: pid_t
    let prefix: String
    let suffix: String
    var latestEditedSpan: String?
    var lastChangeTime: Date?
  }

  private static let pendingKey = "dictionary.autoLearn.pending.v1"

  private var session: Session?
  private var monitorTask: Task<Void, Never>?
  private var pending: [String: PendingCandidate] = [:]

  private init() {
    if let data = UserDefaults.standard.data(forKey: Self.pendingKey),
      let decoded = try? JSONDecoder().decode([String: PendingCandidate].self, from: data)
    {
      self.pending = decoded
    }
  }

  func beginObservation(insertedText: String, destination: Destination) {
    finalizeActiveObservation()

    guard DictionaryStore.shared.autoLearnEnabled,
      !insertedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let element = destination.element,
      !destination.secure
    else { return }

    let pid = destination.pid
    monitorTask = Task { [weak self] in
      // 给目标应用一点时间完成文本渲染，再读取基准值。
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled, let self else { return }
      guard let baseline = await Self.readValueOffMain(from: element),
        let range = baseline.range(of: insertedText, options: .backwards)
      else { return }

      let prefix = String(baseline[..<range.lowerBound])
      let suffix = String(baseline[range.upperBound...])
      self.session = Session(
        insertedText: insertedText,
        element: element,
        pid: pid,
        prefix: prefix,
        suffix: suffix
      )

      let deadline = Date().addingTimeInterval(20)
      while !Task.isCancelled && Date() < deadline {
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled, var current = self.session else { return }

        // 切走应用或焦点离开目标输入框时立即结算。
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != current.pid {
          self.finalizeActiveObservation()
          return
        }
        guard let liveValue = await Self.readValueOffMain(from: current.element) else {
          self.finalizeActiveObservation()
          return
        }
        guard !Task.isCancelled, var current = self.session else { return }

        // 输入框被清空（例如聊天窗口按回车发送）时，用发送前最后一次修改结算。
        if liveValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          self.finalizeActiveObservation()
          return
        }

        if let editedSpan = Self.extractEditedSpan(
          from: liveValue, prefix: current.prefix, suffix: current.suffix
        ), editedSpan != current.insertedText {
          if editedSpan != current.latestEditedSpan {
            current.latestEditedSpan = editedSpan
            current.lastChangeTime = Date()
            self.session = current
          } else if let lastChange = current.lastChangeTime,
            Date().timeIntervalSince(lastChange) >= 3.0
          {
            // 修改后停顿满 3 秒，认为本次更正已完成。
            self.finalizeActiveObservation()
            return
          }
        }
      }

      self.finalizeActiveObservation()
    }
  }

  func finalizeActiveObservation() {
    monitorTask?.cancel()
    monitorTask = nil
    guard let finished = session else { return }
    session = nil

    guard DictionaryStore.shared.autoLearnEnabled,
      let edited = finished.latestEditedSpan,
      edited != finished.insertedText
    else { return }

    if let pair = Self.extractCorrection(original: finished.insertedText, corrected: edited) {
      recordCorrection(wrong: pair.wrong, right: pair.right)
    }
  }

  func clearPending(for rawWord: String) {
    let lower = rawWord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !lower.isEmpty else { return }
    let before = pending.count
    pending = pending.filter { key, value in
      value.term.lowercased() != lower && key != lower
        && !key.hasPrefix("alias:\(lower)->")
    }
    if pending.count != before {
      persistPending()
    }
  }

  private func recordCorrection(wrong: String?, right term: String) {
    let store = DictionaryStore.shared
    guard store.autoLearnEnabled else { return }
    guard !store.isAutoLearnBlocked(term) else {
      autoLearnLogger.info("Skipped blocked auto-learn term '\(term, privacy: .public)'")
      return
    }
    if let wrong, !wrong.isEmpty, store.isAutoLearnBlocked(wrong) {
      return
    }

    // 如果目标正词已在词典中，同样走阈值累计，避免单次手误直接污染为永久强制替换别名。
    if store.contains(term) {
      guard let wrong, !wrong.isEmpty else { return }
      let aliasKey = "alias:\(term.lowercased())->\(wrong.lowercased())"
      let now = Date()
      var entry = pending[aliasKey] ?? PendingCandidate(term: term, count: 0, lastSeen: now)
      entry.term = term
      entry.wrongForms = [wrong]
      entry.count += 1
      entry.lastSeen = now

      autoLearnLogger.info(
        "Detected alias correction '\(wrong, privacy: .public)' -> '\(term, privacy: .public)' (\(entry.count)/\(store.autoLearnThreshold))"
      )

      if entry.count >= store.autoLearnThreshold {
        pending.removeValue(forKey: aliasKey)
        if store.add(term, aliases: [wrong], source: .auto) {
          store.recordAutoLearnedEvent(word: term, addedAliases: [wrong], wasNewEntry: false)
          autoLearnLogger.info(
            "Added alias '\(wrong, privacy: .public)' -> '\(term, privacy: .public)'")
        }
      } else {
        pending[aliasKey] = entry
      }
      persistPending()
      return
    }

    let key = term.lowercased()
    let now = Date()
    var entry = pending[key] ?? PendingCandidate(term: term, count: 0, lastSeen: now)
    entry.term = term
    if let wrong, !wrong.isEmpty,
      !entry.wrongForms.contains(where: { $0.caseInsensitiveCompare(wrong) == .orderedSame })
    {
      entry.wrongForms.append(wrong)
    }
    entry.count += 1
    entry.lastSeen = now

    autoLearnLogger.info(
      "Detected correction '\(term, privacy: .public)' (\(entry.count)/\(store.autoLearnThreshold))"
    )

    if entry.count >= store.autoLearnThreshold {
      pending.removeValue(forKey: key)
      if store.add(term, aliases: entry.wrongForms, source: .auto) {
        store.recordAutoLearnedEvent(
          word: term, addedAliases: entry.wrongForms, wasNewEntry: true)
        autoLearnLogger.info("Auto-added term '\(term, privacy: .public)' to dictionary")
      }
    } else {
      pending[key] = entry
    }
    persistPending()
  }

  private func persistPending() {
    // 清理超过 30 天未再出现的临时候选，避免状态膨胀。
    let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
    pending = pending.filter { $0.value.lastSeen >= cutoff }
    if let data = try? JSONEncoder().encode(pending) {
      UserDefaults.standard.set(data, forKey: Self.pendingKey)
    }
  }

  private struct UncheckedAXBox: @unchecked Sendable {
    let element: AXUIElement
  }

  private static func readValueOffMain(from element: AXUIElement) async -> String? {
    let box = UncheckedAXBox(element: element)
    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        continuation.resume(returning: Self.readValue(from: box.element))
      }
    }
  }

  nonisolated private static func readValue(from element: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success
    else { return nil }
    return value as? String
  }

  private static func extractEditedSpan(from fullText: String, prefix: String, suffix: String)
    -> String?
  {
    guard fullText.hasPrefix(prefix), fullText.hasSuffix(suffix) else { return nil }
    let start = fullText.index(fullText.startIndex, offsetBy: prefix.count)
    let end = fullText.index(fullText.endIndex, offsetBy: -suffix.count)
    guard start <= end else { return nil }
    return String(fullText[start..<end])
  }

  static func extractCorrectedTerm(original: String, corrected: String) -> String? {
    extractCorrection(original: original, corrected: corrected)?.right
  }

  static func extractCorrection(original: String, corrected: String) -> (
    wrong: String?, right: String
  )? {
    let origChars = Array(original.precomposedStringWithCanonicalMapping)
    let corrChars = Array(corrected.precomposedStringWithCanonicalMapping)
    guard origChars != corrChars, !origChars.isEmpty, !corrChars.isEmpty else { return nil }

    var prefixLen = 0
    while prefixLen < origChars.count && prefixLen < corrChars.count
      && origChars[prefixLen] == corrChars[prefixLen]
    {
      prefixLen += 1
    }

    var suffixLen = 0
    while suffixLen < (origChars.count - prefixLen) && suffixLen < (corrChars.count - prefixLen)
      && origChars[origChars.count - 1 - suffixLen] == corrChars[corrChars.count - 1 - suffixLen]
    {
      suffixLen += 1
    }

    var origStart = prefixLen
    var origEnd = origChars.count - suffixLen
    var corrStart = prefixLen
    var corrEnd = corrChars.count - suffixLen

    // 必须是替换（原词非空且新词非空），排除纯追加新句子或纯删除。
    guard origEnd > origStart, corrEnd > corrStart else { return nil }

    // 避免整句重写：改动幅度超过原文 60% 或超过 24 字则视为重写而非纠错。
    let removedCount = origEnd - origStart
    let addedCount = corrEnd - corrStart
    guard removedCount <= 24, addedCount <= 24 else { return nil }
    if origChars.count >= 6 && removedCount * 10 > origChars.count * 6 {
      return nil
    }

    // 对英文/数字词扩展到完整词边界（例如把 "Voxkey" 改一个 "K" -> 提取完整 "VoxKey"）。
    while corrStart > 0 && isLatinWordChar(corrChars[corrStart - 1])
      && isLatinWordChar(corrChars[corrStart])
    {
      corrStart -= 1
    }
    while corrEnd < corrChars.count && isLatinWordChar(corrChars[corrEnd])
      && isLatinWordChar(corrChars[corrEnd - 1])
    {
      corrEnd += 1
    }
    while origStart > 0 && isLatinWordChar(origChars[origStart - 1])
      && isLatinWordChar(origChars[origStart])
    {
      origStart -= 1
    }
    while origEnd < origChars.count && isLatinWordChar(origChars[origEnd])
      && isLatinWordChar(origChars[origEnd - 1])
    {
      origEnd += 1
    }

    let rawRight = String(corrChars[corrStart..<corrEnd])
    let trimmedRight = rawRight.trimmingCharacters(
      in: .whitespacesAndNewlines.union(.punctuationCharacters))
    guard trimmedRight.count >= 2, trimmedRight.count <= 24 else { return nil }
    guard trimmedRight.contains(where: { $0.isLetter }) else { return nil }
    guard !trimmedRight.contains(where: { $0.isNewline }) else { return nil }

    let rawWrong = String(origChars[origStart..<origEnd])
    let trimmedWrong = rawWrong.trimmingCharacters(
      in: .whitespacesAndNewlines.union(.punctuationCharacters))
    let validWrong: String? =
      (trimmedWrong.count >= 2 && trimmedWrong.count <= 24
        && trimmedWrong.caseInsensitiveCompare(trimmedRight) != .orderedSame
        && !trimmedWrong.contains(where: { $0.isNewline }))
      ? trimmedWrong : nil

    return (validWrong, trimmedRight)
  }

  private static func isLatinWordChar(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    return CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII
      || ch == "-" || ch == "_"
  }
}
