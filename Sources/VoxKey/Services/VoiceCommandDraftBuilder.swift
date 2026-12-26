import Foundation
import VoxKeyKit

/// 模型只提出草稿。既有模板从本地生成，模型不能指定脚本、凭据、文件路径或跳过确认。
struct VoiceCommandDraftBuilder {
  struct Proposal: Decodable {
    let preset: String
    let name: String
    let triggers: [String]
    let target: String?
    let sample: String?
  }
  let command: VoiceCommand
  let example: String
  let target: String

  private static let templates = VoiceCommandStoreCatalog.allPresets.filter {
    ![.runAppleScript, .runShellScript].contains($0.actionType)
  }

  static var prompt: String {
    let list = templates.map { $0.id + "=" + $0.name }.joined(separator: "、")
    return """
    你是 macOS 语音指令草稿助手。只返回一个 JSON 对象，字段为 preset、name、triggers、target、sample。
    name 是简短中文名称，triggers 是 1 到 5 个独立触发词组成的数组，优先保留用户指定的说法，不包含动态参数。
    sample 是触发词之后的示例参数，整句指令留空。例如“说查企业就用天眼查搜索公司”返回
    {"preset":"search.tianyancha","name":"查企业","triggers":["查企业"],"target":"","sample":"示例公司"}。
    复用以下模板，target 留空：\(list)。
    其他本机应用用 app，target 写应用名称。固定文字用 text，target 必须是用户原文中的固定文字。
    用户明确给出的 HTTPS 地址用 web，target 只能使用原文网址，允许 {{content}} 作为搜索参数。
    没有合适的动作返回 {"preset":"unsupported","name":"","triggers":[]}。不要输出脚本、密钥、命令或额外字段。
    """
  }

  init(json: String, request: String, apps: [VoiceCommandPreset]) throws {
    let raw = json.trimmingCharacters(in: .whitespacesAndNewlines)
    let payload = raw.hasPrefix("```") && raw.hasSuffix("```")
      ? raw.components(separatedBy: "\n").dropFirst().dropLast().joined(separator: "\n") : raw
    guard let proposal = try? JSONDecoder().decode(Proposal.self, from: Data(payload.utf8)) else {
      throw VoxError("模型没有返回有效的指令草稿，请重试。")
    }
    let name = proposal.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let words = proposal.triggers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    let value = (proposal.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard proposal.preset != "unsupported" else { throw VoxError("暂不支持这种动作，请尝试搜索、打开应用、记笔记或添加日程。") }
    guard (1...50).contains(name.count), (1...5).contains(words.count),
      ([name] + words).allSatisfy({ !$0.isEmpty && $0.count <= 60 && $0.rangeOfCharacter(from: .controlCharacters) == nil }),
      Set(words.map { $0.lowercased().filter { !$0.isWhitespace } }).count == words.count else {
      throw VoxError("请提供简短的名称和不重复的触发词。")
    }
    var draft: VoiceCommand
    switch proposal.preset {
    case "text":
      guard !value.isEmpty, request.contains(value), !value.contains("{"), !value.contains("}") else {
        throw VoxError("固定文字需要直接出现在描述中，不能包含模板变量。")
      }
      draft = VoiceCommand(matchMode: .exact, actionType: .insertText,
        actionConfig: .init(insertText: .init(textTemplate: value)))
      target = value
    case "web":
      let token = "{{content}}"
      let plain = value.replacingOccurrences(of: token, with: "example")
      // 要求完整地址，防止模型截断主机名、路径、参数或从另一个 URL 中提取跳转地址。
      let addresses = request.split { $0.isWhitespace || "，。！？；：“”「」《》（）<>\"".contains($0) }
      guard value.hasPrefix("https://"), addresses.contains(where: { part in
        guard let start = part.range(of: "https://")?.lowerBound else { return false }
        return part[start...] == value
      }), !value.contains("\\"), value.rangeOfCharacter(from: .controlCharacters) == nil, !plain.contains("{"), !plain.contains("}"),
        let url = URL(string: plain), let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
        !value.dropFirst(8).prefix(while: { !"/?#".contains($0) }).contains(token) else {
        throw VoxError("请在描述里明确写出完整的 HTTPS 地址。搜索词可用 {{content}} 表示。")
      }
      let search = value.contains(token)
      draft = VoiceCommand(matchMode: search ? .prefix : .exact, actionType: .openURL,
        actionConfig: .init(openURL: .init(urlTemplate: value, requireContent: search)))
      target = value
    default:
      var preset: VoiceCommandPreset
      if proposal.preset == "app" {
        let hits = apps.filter { $0.actionType == .openApp && $0.actionConfig.openApp.appName.caseInsensitiveCompare(value) == .orderedSame }
        guard hits.count == 1, let hit = hits.first else { throw VoxError("未找到唯一匹配的应用，请在本机应用中核对名称。") }
        preset = hit
      } else {
        guard let hit = Self.templates.first(where: { $0.id == proposal.preset }) else {
          throw VoxError("模型返回了不支持的指令类型。")
        }
        preset = hit
      }
      if preset.actionType == .openApp {
        guard let installed = apps.first(where: { $0.requiredAppBundleID == preset.requiredAppBundleID }) else {
          throw VoxError("本机未找到目标应用。")
        }
        preset = installed
      }
      draft = preset.materialize()
      target = StorePresetPreview(preset).target
    }
    draft.name = name
    draft.triggers = words
    draft.enabled = true
    draft.aiMatchingEnabled = false
    draft.confirmationPolicy = .always
    draft.confirmationPolicyCustomized = true
    let sample = String((proposal.sample ?? "").prefix(150)).trimmingCharacters(in: .whitespacesAndNewlines)
    example = words[0] + (draft.matchMode == .exact ? "" : " " + (sample.isEmpty ? "测试内容" : sample))
    guard case .matched = VoiceCommandMatcher.matchLocal(transcript: example, commands: [draft]) else {
      throw VoxError("示例无法触发该指令，请换一个明确的触发词。")
    }
    command = draft
  }
}
