import Foundation

/// 在紧邻的中日文字符与西文/数字之间自动插入单个空格（例如 `在GitHub上` → `在 GitHub 上`）。
///
/// 保守策略：
/// - 仅在紧邻的两个字符间插空格，已有空格不重复插入，重复调用幂等；
/// - 绝不在标点旁插空格（`，GitHub`、`（macOS）版`、`` 用`git`命令 `` 保持原样）；
/// - 紧跟字母/数字的 `+`、`#`、`%` 视为西文词尾（`C++语言` → `C++ 语言`，`100%的` → `100% 的`，`#话题#很好` 保持原样）；
/// - 跳过韩文与全角字母数字；
/// - 正确处理组合附加符号与变体选择符（如 `Cafe\u{0301}很好` → `Cafe\u{0301} 很好`）。
public enum CJKSpacing {
  public static let enabledKey = "dictation.cjkSpacing"

  public static var isEnabled: Bool {
    if UserDefaults.standard.object(forKey: enabledKey) == nil {
      return true
    }
    return UserDefaults.standard.bool(forKey: enabledKey)
  }

  public static func formatIfEnabled(_ text: String) -> String {
    isEnabled ? apply(text) : text
  }

  public static func apply(_ text: String) -> String {
    let s = Array(text.unicodeScalars)
    guard s.count > 1, s.contains(where: isCJK) else { return text }

    var out = String.UnicodeScalarView()
    out.reserveCapacity(s.count + 8)
    out.append(s[0])
    for i in 1..<s.count {
      let c = s[i]
      if !isMark(c) {
        if let prev = baseIndex(before: i, in: s) {
          if isCJK(s[prev]) && isWestern(c) {
            out.append(" ")
          } else if isCJK(c) && endsWesternToken(at: prev, in: s) {
            out.append(" ")
          }
        }
      }
      out.append(c)
    }
    return String(out)
  }

  private static func baseIndex(before i: Int, in s: [Unicode.Scalar]) -> Int? {
    var j = i - 1
    while j >= 0, isMark(s[j]) { j -= 1 }
    return j >= 0 ? j : nil
  }

  private static func endsWesternToken(at j: Int, in s: [Unicode.Scalar]) -> Bool {
    if isWestern(s[j]) { return true }
    guard isTokenSuffix(s[j]) else { return false }
    var k = j
    while k >= 0, isTokenSuffix(s[k]) || isMark(s[k]) { k -= 1 }
    return k >= 0 && isWestern(s[k])
  }

  private static func isTokenSuffix(_ c: Unicode.Scalar) -> Bool {
    c == "+" || c == "#" || c == "%"
  }

  public static func isWestern(_ c: Unicode.Scalar) -> Bool {
    switch c.value {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
      return true
    case 0xD7, 0xF7:
      return false
    case 0xC0...0x24F:
      return true
    case 0x370...0x3FF, 0x400...0x4FF:
      return c.properties.isAlphabetic
    default:
      return false
    }
  }

  public static func isCJK(_ c: Unicode.Scalar) -> Bool {
    switch c.value {
    case 0x2E80...0x2EFF,
      0x2F00...0x2FDF,
      0x3005, 0x3007,
      0x3041...0x3096,
      0x309D...0x309F,
      0x30A1...0x30FA,
      0x30FC...0x30FF,
      0x3105...0x312F,
      0x31A0...0x31BF,
      0x31F0...0x31FF,
      0x3400...0x4DBF,
      0x4E00...0x9FFF,
      0xF900...0xFAFF,
      0x20000...0x323AF:
      return true
    default:
      return false
    }
  }

  private static func isMark(_ c: Unicode.Scalar) -> Bool {
    switch c.value {
    case 0x300...0x36F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF,
      0xFE00...0xFE0F, 0xFE20...0xFE2F, 0xE0100...0xE01EF:
      return true
    default:
      return false
    }
  }
}

/// 在聊天软件、快速启动器或任意应用的搜索框中，自动去掉单句末尾多余的中文句号 `。`。
/// 多句段落、问号、感叹号及英文句点不受影响。
public enum TrailingPunctuationTrimmer {
  public static let enabledKey = "dictation.trimTrailingPeriod"

  public static var isEnabled: Bool {
    if UserDefaults.standard.object(forKey: enabledKey) == nil {
      return true
    }
    return UserDefaults.standard.bool(forKey: enabledKey)
  }

  private static let chatAndLauncherBundles: Set<String> = [
    "com.tencent.xinWeChat",
    "com.tencent.qq",
    "com.electron.lark",
    "com.bytedance.feishu",
    "com.alibaba.DingTalkMac",
    "com.tinyspeck.slackmacgap",
    "com.hnc.Discord",
    "ru.keepcoder.Telegram",
    "org.telegram.desktop",
    "net.whatsapp.WhatsApp",
    "com.apple.MobileSMS",
    "com.apple.Spotlight",
    "com.raycast.macos",
    "com.runningwithcrayons.Alfred",
  ]

  public static func trimIfNeeded(
    _ text: String, bundle: String, isSearchField: Bool, enabled: Bool? = nil
  ) -> String {
    guard (enabled ?? isEnabled), isSearchField || chatAndLauncherBundles.contains(bundle) else {
      return text
    }
    return trimSingleSentencePeriod(text)
  }

  public static func trimSingleSentencePeriod(_ text: String) -> String {
    guard text.hasSuffix("。"), !text.contains("\n") else { return text }
    let body = text.dropLast()
    guard !body.isEmpty else { return text }
    // 多句段落保留句号，仅处理单句聊天/搜索输入。
    if body.contains(where: { $0 == "。" || $0 == "！" || $0 == "？" }) {
      return text
    }
    return String(body)
  }
}
