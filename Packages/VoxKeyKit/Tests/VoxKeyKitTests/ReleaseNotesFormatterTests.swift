import XCTest
@testable import VoxKeyKit

final class ReleaseNotesFormatterTests: XCTestCase {
  func testCleanForInAppDisplayStripsDownloadLinkAndTechnicalSections() {
    let raw = """
      [下载 VoxKey v0.2.2 通用安装包（DMG）](https://github.com/GeekMai90/VoxKey/releases/download/v0.2.2/VoxKey-0.2.2-universal.dmg)

      ## 本次更新

      - **降低待机 CPU 占用**。浮窗隐藏后暂停动画，显示时保留原有的彩虹渐变边框。
      - **精简听写提示**。停录后的前 10 秒显示「正在处理」。

      ## 安装与升级

      支持 macOS 26 及以上的 Apple 芯片与 Intel Mac。

      ---

      ## 校验与签名说明

      此版本使用固定自签名代码签名证书。

      - 安装包：`VoxKey-0.2.2-universal.dmg`
      - SHA-256：`abcdef123456`
      """

    let cleaned = ReleaseNotesFormatter.cleanForInAppDisplay(raw)

    XCTAssertFalse(cleaned.contains("通用安装包（DMG）"))
    XCTAssertFalse(cleaned.contains("安装与升级"))
    XCTAssertFalse(cleaned.contains("校验与签名说明"))
    XCTAssertFalse(cleaned.contains("SHA-256"))
    XCTAssertFalse(cleaned.hasSuffix("---"))
    XCTAssertTrue(cleaned.contains("## 本次更新"))
    XCTAssertTrue(cleaned.contains("**降低待机 CPU 占用**"))
    XCTAssertTrue(cleaned.contains("**精简听写提示**"))
  }

  func testPreviewSummaryStripsMarkdownSymbols() {
    let raw = """
      [下载 VoxKey v0.2.3 通用安装包（DMG）](https://github.com/GeekMai90/VoxKey/releases/download/v0.2.3/VoxKey-0.2.3-universal.dmg)

      ## 新功能

      - **自动检查更新**：支持按天或按周自动提醒新版本，无需手动检查。
      - **全新更新窗口**：使用更清晰的排版展示更新内容，告别杂乱符号。

      ## 体验优化

      - 修复 `VoxKey` 在部分场景下的 [显示问题](https://example.com)。
      """

    let summary = ReleaseNotesFormatter.previewSummary(raw)

    XCTAssertFalse(summary.contains("**"))
    XCTAssertFalse(summary.contains("##"))
    XCTAssertFalse(summary.contains("- "))
    XCTAssertFalse(summary.contains("["))
    XCTAssertFalse(summary.contains("`"))
    XCTAssertTrue(summary.contains("自动检查更新"))
    XCTAssertTrue(summary.contains("全新更新窗口"))
  }

  func testStripMarkdownInline() {
    let input = "修复 **重要** 的 `音频` [链接说明](https://example.com) 与 ~~旧逻辑~~"
    let result = ReleaseNotesFormatter.stripMarkdownInline(input)
    XCTAssertEqual(result, "修复 重要 的 音频 链接说明 与 旧逻辑")
  }
}
