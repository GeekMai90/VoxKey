import Foundation
import Testing
@testable import VoxKeyKit

@Suite("DictationGuard Integrity Protection")
struct DictationGuardIntegrityTests {
  @Test("数字、金额、百分比与手机号被篡改或丢弃时回退原文")
  func catchesMutatedOrDroppedNumbers() {
    let budgetMutated = DictationGuard.evaluate(
      polished: "这个项目预算 600 元。",
      original: "这个项目预算 5000 元"
    )
    #expect(budgetMutated.didFallback)
    #expect(budgetMutated.violation == .alteredNumber)
    #expect(budgetMutated.text == "这个项目预算 5000 元")

    let percentDropped = DictationGuard.evaluate(
      polished: "今年同比增长 12.5。",
      original: "今年同比增长 12.5%"
    )
    #expect(percentDropped.didFallback)
    #expect(percentDropped.violation == .alteredNumber)

    let phoneCorrupted = DictationGuard.evaluate(
      polished: "联系电话是 13812345679。",
      original: "联系电话是 13812345678"
    )
    #expect(phoneCorrupted.didFallback)
    #expect(phoneCorrupted.violation == .alteredNumber)

    let versionCorrupted = DictationGuard.evaluate(
      polished: "请升级到 v0.2.4 版本。",
      original: "请升级到 v0.2.5 版本"
    )
    #expect(versionCorrupted.didFallback)
    #expect(versionCorrupted.violation == .alteredNumber)

    let ipCorrupted = DictationGuard.evaluate(
      polished: "连接到 192.168.0.123 排查。",
      original: "连接到 192.168.0.122 排查"
    )
    #expect(ipCorrupted.didFallback)
    #expect(ipCorrupted.violation == .alteredNumber)
  }

  @Test("无中生有编造数字、网址或邮箱时回退原文")
  func catchesFabricatedEntities() {
    let fabricatedNumber = DictationGuard.evaluate(
      polished: "帮我优化一下接口性能，把延迟降到 200ms。",
      original: "我们一起优化一下这个接口的性能"
    )
    #expect(fabricatedNumber.didFallback)
    #expect(fabricatedNumber.violation == .fabricatedNumber)

    let fabricatedURL = DictationGuard.evaluate(
      polished: "请访问 https://example.com 查看文档。",
      original: "请访问官网查看文档"
    )
    #expect(fabricatedURL.didFallback)
    #expect(fabricatedURL.violation == .fabricatedURLOrEmail)

    let mutatedEmail = DictationGuard.evaluate(
      polished: "发到 admin@example.org 即可。",
      original: "发到 admin@example.com 即可"
    )
    #expect(mutatedEmail.didFallback)
    #expect(mutatedEmail.violation == .fabricatedURLOrEmail)
  }

  @Test("合法的数字格式规范化、列表编号、中文数字转阿拉伯数字与口述改口允许通过")
  func allowsLegitimateFormattingAndITN() {
    // 千分位格式与量级等价
    let thousandSep = DictationGuard.evaluate(
      polished: "预算大约 10,000 元。",
      original: "嗯预算大约 10000 元"
    )
    #expect(!thousandSep.didFallback)

    let wanScale = DictationGuard.evaluate(
      polished: "这次投入 1.5万元。",
      original: "这次投入 15000 元"
    )
    #expect(!wanScale.didFallback)

    // 中文数字转阿拉伯数字
    let percentITN = DictationGuard.evaluate(
      polished: "同比增长 20%。",
      original: "同比增长百分之二十"
    )
    #expect(!percentITN.didFallback)

    let timeITN = DictationGuard.evaluate(
      polished: "明天 3:30 开会。",
      original: "明天三点半开会"
    )
    #expect(!timeITN.didFallback)

    let amountITN = DictationGuard.evaluate(
      polished: "预算 1.5万元。",
      original: "预算一万五"
    )
    #expect(!amountITN.didFallback)

    // 连续列举整理成行首有序列表不误判为编造数字
    let numberedList = DictationGuard.evaluate(
      polished: "今天有三件事：\n1. 更新项目文档\n2. 补齐回归测试\n3. 准备发布说明",
      original: "今天有三件事第一更新项目文档第二补齐回归测试第三准备发布说明"
    )
    #expect(!numberedList.didFallback)

    // 口述明确改口允许丢弃旧数字
    let selfCorrected = DictationGuard.evaluate(
      polished: "明天 4 点开会。",
      original: "明天 3 点不对 4 点开会"
    )
    #expect(!selfCorrected.didFallback)
  }

  @Test("否定极性丢失或无中生有被拦截，合理同义改写放行")
  func negationPolarityGuard() {
    let droppedNegation = DictationGuard.evaluate(
      polished: "完成后自动发送消息。",
      original: "完成后不要自动发送消息"
    )
    #expect(droppedNegation.didFallback)
    #expect(droppedNegation.violation == .negationDropped)

    let fabricatedNegation = DictationGuard.evaluate(
      polished: "请不要开启自动更新。",
      original: "请开启自动更新"
    )
    #expect(fabricatedNegation.didFallback)
    #expect(fabricatedNegation.violation == .negationFabricated)

    // “不要显示” -> “隐藏” 属于保留否定意图的合理改写，不应误拦
    let validParaphrase = DictationGuard.evaluate(
      polished: "隐藏程序坞图标。",
      original: "不要显示程序坞图标"
    )
    #expect(!validParaphrase.didFallback)

    // “不是 A 是 B” 的自修正不应误拦
    let selfCorrected = DictationGuard.evaluate(
      polished: "安排在后天发布。",
      original: "不是明天发布，是后天发布"
    )
    #expect(!selfCorrected.didFallback)
  }

  @Test("词典专名保护：原文已命中的专名若被改坏则回退原文，关闭保护开关后放行")
  func protectedDictionaryTerms() {
    let terms = ["VoxKey", "SwiftUI", "万维科技"]

    let corruptedASCII = DictationGuard.evaluate(
      polished: "我们正在用 FoxKey 做语音输入。",
      original: "嗯我们正在用 VoxKey 做语音输入",
      protectedTerms: terms
    )
    #expect(corruptedASCII.didFallback)
    #expect(corruptedASCII.violation == .alteredProtectedTerm)

    let corruptedCJK = DictationGuard.evaluate(
      polished: "把合同发给万微科技确认一下。",
      original: "那个把合同发给万维科技确认一下",
      protectedTerms: terms
    )
    #expect(corruptedCJK.didFallback)
    #expect(corruptedCJK.violation == .alteredProtectedTerm)

    let preserved = DictationGuard.evaluate(
      polished: "我们正在用 VoxKey 和 SwiftUI 优化语音输入。",
      original: "嗯我们正在用 VoxKey 和 SwiftUI 优化语音输入",
      protectedTerms: terms
    )
    #expect(!preserved.didFallback)

    let disabledGuard = DictationGuard.evaluate(
      polished: "We are using FoxKey for voice input.",
      original: "我们正在用 VoxKey 做语音输入",
      protectedTerms: terms,
      enableIntegrityGuard: false
    )
    #expect(!disabledGuard.didFallback)
  }
}

@Suite("DictationPolishAdvisor Smart Skip")
struct DictationPolishAdvisorTests {
  @Test("短句阈值优先触发跳过；关闭智能跳过时按阈值执行")
  func shortThresholdAndToggle() {
    let below = DictationPolishAdvisor.evaluate(
      text: "好的收到。",
      shortThreshold: 5,
      smartSkipEnabled: false
    )
    #expect(below.shouldSkip)
    #expect(below.reason == .belowShortThreshold)

    let disabled = DictationPolishAdvisor.evaluate(
      text: "明天下午三点在会议室开会。",
      shortThreshold: 5,
      smartSkipEnabled: false
    )
    #expect(!disabled.shouldSkip)
    #expect(disabled.reason == .smartSkipDisabled)
  }

  @Test("干净较短语句触发智能直出")
  func skipsCleanShortUtterances() {
    let cleanSamples = [
      "明天下午三点开会。",
      "收到，我马上处理。",
      "把这个文件发给我看一下。",
      "帮我看一下 VoxKey 的最新提交记录。",
      "今天下午三点半在三楼会议室开会，记得带上演示文档。",
    ]

    for sample in cleanSamples {
      let decision = DictationPolishAdvisor.evaluate(
        text: sample,
        shortThreshold: 5,
        smartSkipEnabled: true
      )
      #expect(decision.shouldSkip, "Expected smart skip for: \(sample)")
      #expect(decision.reason == .cleanShortUtterance)
    }

    // 即使短句阈值为 0，只要开启智能跳过，干净短句也应直出
    let zeroThreshold = DictationPolishAdvisor.evaluate(
      text: "收到，我马上处理。",
      shortThreshold: 0,
      smartSkipEnabled: true
    )
    #expect(zeroThreshold.shouldSkip)
    #expect(zeroThreshold.reason == .cleanShortUtterance)
  }

  @Test("含口头禅、改口、口吃重复、排版指令、并列列举或超长句必须送润色")
  func keepsUtterancesNeedingPolish() {
    let filler1 = DictationPolishAdvisor.evaluate(
      text: "那个，帮我看一下为什么接口报错",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!filler1.shouldSkip)
    #expect(filler1.reason == .containsFiller)

    let filler2 = DictationPolishAdvisor.evaluate(
      text: "嗯用 Swift 写一个去重函数",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!filler2.shouldSkip)
    #expect(filler2.reason == .containsFiller)

    let correction = DictationPolishAdvisor.evaluate(
      text: "明天三点不对四点开会",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!correction.shouldSkip)
    #expect(correction.reason == .containsSelfCorrection)

    let stutter = DictationPolishAdvisor.evaluate(
      text: "帮我帮我查一下这个报错",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!stutter.shouldSkip)
    #expect(stutter.reason == .containsRepetition)

    let listCue = DictationPolishAdvisor.evaluate(
      text: "第一修登录问题第二补单元测试",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!listCue.shouldSkip)
    #expect(listCue.reason == .containsFormattingOrListCue)

    let formatCmd = DictationPolishAdvisor.evaluate(
      text: "今天更新文档换行明天发布版本",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!formatCmd.shouldSkip)
    #expect(formatCmd.reason == .containsFormattingOrListCue)

    let unpunctuatedRunOn = DictationPolishAdvisor.evaluate(
      text: "我们今天下午去三楼会议室讨论产品路线图顺便对齐排期",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!unpunctuatedRunOn.shouldSkip)
    #expect(unpunctuatedRunOn.reason == .needsPunctuationSegmentation)

    let tooLong = DictationPolishAdvisor.evaluate(
      text: "我们今天下午在三楼会议室讨论下个季度的产品路线图，并且把各个模块的排期、风险点和测试验收标准一起对齐确认。",
      shortThreshold: 5,
      smartSkipEnabled: true
    )
    #expect(!tooLong.shouldSkip)
    #expect(tooLong.reason == .exceedsLengthLimit)
  }
}
