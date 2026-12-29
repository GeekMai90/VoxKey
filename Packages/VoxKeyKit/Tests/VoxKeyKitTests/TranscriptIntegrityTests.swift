import Foundation
import Testing
@testable import VoxKeyKit

@Suite("长听写完整性与金额复核")
struct TranscriptIntegrityTests {
  let broken = "原预算1286500元，调整为132。2万8千元。电脑120台，不对，应该是128台。"
  let full = "大家使用电脑的时候要寻找信息、整理资料、重复输入，还需要切换窗口。"
  let short = "大家使用电脑的时候还需要切换窗口。"

  func final(_ text: String, phrase: String? = nil, end: Int = 1000) -> DoubaoParsedFrame {
    var frame = DoubaoParsedFrame(isLast: true, text: text, partial: .init(), hasDefiniteBoundary: false)
    if let phrase {
      frame.phrases = [.init(text: phrase, start: 0, end: end, definite: true)]
    }
    return frame
  }

  @Test("金额两路等值，只改破损处，保留周围原话")
  func amount() throws {
    let fixed = try MoneyGuard.repair(broken, first: "128.65万元，1,328,000元",
      second: "一百二十八万六千五百元，最终一百三十二万八千元")
    #expect(fixed == broken.replacingOccurrences(of: "132。2万8千元", with: "1328000元"))
    var check = TranscriptIntegrity()
    check.ingest(final(broken, phrase: broken))
    #expect(throws: SpeechReview.amount) { try check.checked(pcm: Data()) }
    #expect(try check.checkedAfterRepair(fixed, pcm: Data()) == fixed)
    #expect(MoneyGuard.preserves(original: "132万8千元", output: "132.8万元"))
    #expect(!MoneyGuard.preserves(original: "负100元", output: "100元"))
  }

  @Test("复核结果冲突、丢前缀、丢尾数或改动其他金额均拒绝",
    arguments: ["1286500元，28000元", "1286500元，1327000元", "1286501元，1328000元", "1328000元"])
  func disagreement(_ wrong: String) {
    #expect(throws: SpeechReview.amount) { try MoneyGuard.repair(broken, first: wrong, second: wrong) }
    #expect(throws: SpeechReview.amount) {
      try MoneyGuard.repair(broken, first: "1286500元，1328000元", second: wrong)
    }
  }

  @Test("其他改口不能改变金额顺序、重复次数或删除大段正文")
  func polish() {
    let source = "原预算1200元，调整到5000元，另加5000元，采购120台，不对，应该是128台。"
    for wrong in ["5000元、1200元、5000元，128台", "1200元、5000元，128台"] {
      let result = DictationGuard.evaluate(polished: wrong, original: source)
      #expect(result.violation == .alteredNumber)
      #expect(result.text == source)
    }
    let large = full + "为了方便每个人及时找到资料，我们还要分门别类存好招标文件和相关的附件。"
    #expect(DictationGuard.evaluate(polished: short, original: large).violation == .incompleteTranscript)
  }

  @Test("口述改口只豁免被纠正的数字，采购数量和日期仍受保护")
  func localCorrection() {
    let source = "采购120台，不对，应该是128台，还有6台交换机，3月15日交付。"
    let good = "采购128台，还有6台交换机，3月15日交付。"
    #expect(!DictationGuard.evaluate(polished: good, original: source).didFallback)
    for missing in ["128", "6", "15"] {
      let bad = good.replacingOccurrences(of: missing, with: "")
      #expect(DictationGuard.evaluate(polished: bad, original: source).violation == .alteredNumber)
    }
  }

  @Test("仅终帧分句可无损补全，不采纳临时字幕或冲突文字")
  func lostText() throws {
    var check = TranscriptIntegrity()
    check.ingest(final(short, phrase: full))
    #expect(try check.checked(pcm: Data()) == full)
    check.ingest(final("另一份不同的记录，无法直接拼接", phrase: full))
    #expect(throws: SpeechReview.incomplete) { try check.checked(pcm: Data()) }
    check.ingest(.init(isLast: false, text: full, partial: .init(interim: full), hasDefiniteBoundary: false))
    check.ingest(final(short))
    #expect(try check.checked(pcm: Data()) == short)
    check.ingest(.init(isLast: false, text: full, partial: .init(confirmed: full), hasDefiniteBoundary: true))
    check.ingest(final(short))
    #expect(throws: SpeechReview.incomplete) { try check.checked(pcm: Data()) }
    #expect(!check.corroborates(short, pcm: Data()))
    #expect(check.corroborates(full, pcm: Data()))
  }

  @Test("静音停顿允许，有声空洞与长重转缺少时间戳需要复核")
  func timing() throws {
    var check = TranscriptIntegrity()
    let loud = Data(repeating: 10, count: 5 * 32000)
    check.ingest(final(short))
    #expect(throws: SpeechReview.incomplete) { try check.checked(pcm: loud, requireTiming: true) }
    check.ingest(final(short, phrase: short))
    #expect(try check.checked(pcm: Data(count: loud.count), requireTiming: true) == short)
    #expect(throws: SpeechReview.incomplete) { try check.checked(pcm: loud) }
    #expect(!check.corroborates(short, pcm: loud))
    #expect(check.corroborates(full, pcm: loud))
    var frame = final(short, phrase: short, end: 5000)
    frame.phrases[0].words = [.init(start: 0, end: 750), .init(start: 4050, end: 5000)]
    check.ingest(frame)
    #expect(throws: SpeechReview.incomplete) { try check.checked(pcm: loud) }
    #expect(try check.checked(pcm: Data(count: loud.count)) == short)
  }

  @Test("短尾补传仍空时只续接锚点后的文字，无法对齐或持续有声时拒绝")
  func contextTail() async throws {
    let body = "这是一段已经定稿的长录音正文"
    let tail = Data(repeating: 8, count: 1600)
    var plan = SpeechSegmentRecovery()
    plan.parts = [.final(body), .missing(tail)]
    plan.tailContext = (body, Data(count: 192000) + tail)
    plan.quietTailCheck = .afterSilence
    let value = try await plan.recover { data in
      if data.count == 3200 {
        #expect(data == tail + Data(count: 1600))
        throw VoxError.emptyTranscript
      }
      #expect(data.count == 193600)
      return "已经定稿的长录音正文，-20元。"
    }
    #expect(value == body + "-20元。")
    for response in ["与前文完全不相关的句子", body] {
      await #expect(throws: SpeechReview.tail) {
        try await plan.recover { data in
          if data.count == 3200 { throw VoxError.emptyTranscript }
          return response
        }
      }
    }
  }
}

@Suite("数字争议局部保护")
struct LocalQuantityTests {
  let source = "原预算是1286500元。其中学生电脑一共需要采购120台。对，应该是128台，每台设备的预算单价是4680元。另外还需要采购8台教室电脑。保证金是5%，不允许提高要求，2027年3月15日交付。"
  let polished = "原预算是 1286500 元。其中学生电脑一共需要采购 128 台，每台设备的预算单价是 4680 元。\n\n另外还需要采购 8 台教师电脑。保证金是 5%，不允许提高要求，2027 年 3 月 15 日交付。"

  @Test("口述改口含填充词仍只允许略去同单位旧数量")
  func explicit() {
    let raw = "需要采购120台，嗯，不对，我说错了，应该是128台，另有6台交换机。"
    #expect(!DictationGuard.evaluate(polished: "需要采购128台，另有6台交换机。", original: raw).didFallback)
    #expect(DictationGuard.evaluate(polished: "需要采购128件，另有6台交换机。", original: raw).didFallback)
  }

  @Test("改口有歧义，保留有争议的完整原话、其他同音纠正和段落")
  func local() {
    let result = DictationGuard.evaluate(polished: polished, original: source)
    #expect(result.restoredQuantity)
    #expect(result.text == polished.replacingOccurrences(of: "128 台", with: "120台。对，应该是128台"))
    let withYear = DictationGuard.evaluate(polished: polished + "质保 3 年。", original: source + "质保三年。")
    #expect(withYear.restoredQuantity)
    #expect(DictationGuard.evaluate(polished: polished + "质保 5 年。", original: source + "质保三年。").didFallback)
    let other = "请重新核验学生电脑的数量为128台，每台设备需要登记。还有，那个请按时交货。"
    let fixed = DictationGuard.evaluate(polished: "请重新核验学生电脑的数量为129台，每台设备需要登记。\n\n请按时交货。", original: other)
    #expect(fixed.restoredQuantity)
    #expect(fixed.text.contains("数量为128台，每台设备"))
  }

  @Test("不能只修数量而放行其他错误", arguments: [
    ["1286500", "1286501"], ["5%", "6%"], ["3 月 15 日", "15 月 3 日"],
    ["不允许", "允许"], ["8 台", "9 台"], ["128 台", "128 件"], ["一共需要采购", "本周暂借"]
  ])
  func unsafe(_ pair: [String]) {
    let wrong = polished.replacingOccurrences(of: pair[0], with: pair[1])
    let result = DictationGuard.evaluate(polished: wrong, original: source)
    #expect(result.didFallback && result.text == source)
  }

  @Test("明确改口也不能豁免日期、否定词和百分比")
  func correction() {
    let raw = source.replacingOccurrences(of: "台。对", with: "台。不对")
    for (s, t) in [("3 月 15 日", "15 月 3 日"), ("不允许", "允许"), ("5%", "5")] {
      #expect(DictationGuard.evaluate(polished: polished.replacingOccurrences(of: s, with: t),
                                     original: raw).didFallback)
    }
  }

  @Test("紧邻的等值年限复述可整理，冲突和带后文的年限不可省略")
  func echoedDuration() {
    let original = "一共采购120台，不对，应该是128台。质保期限是3年。"
    let final = "一共采购128台。质保期限是3年，按约定交付。"
    #expect(!DictationGuard.evaluate(polished: final, original: original + "三年，按约定交付。").didFallback)
    for other in ["五年，", "三年后，", "3年，"] {
      #expect(DictationGuard.evaluate(polished: final, original: original + other + "按约定交付。").didFallback)
    }
  }

  @Test("两处上下文相同则不拼接")
  func repeated() {
    let text = "需要另外采购8台，每台设备都登记。需要另外采购9台，每台设备都登记。"
    let result = DictationGuard.evaluate(polished: text.replacingOccurrences(of: "8台", with: "7台"), original: text)
    #expect(result.didFallback && result.text == text)
  }
}

@Suite("识别与润色共用的关键内容保护")
struct RecognitionFactsTests {
  @Test("复核和润色均不能篡改关键条件", arguments: [
    ["这次采购不要求供应商必须是产品制造商，也不允许擅自提高技术参数。", "这次采购部要求供应商必须是产品制造商，也不允许擅自提高技术参数。"],
    ["不要删除历史，保留录音。", "删除历史，不要保留录音。"],
    ["2027-03-12提交", "2027-12-03提交"],
    ["不要删除历史记录，也不要清理录音文件。", "删除历史记录，也不要清理录音文件。"],
    ["应当交付原件，不能提交复印件。", "不应当交付原件，不能提交复印件。"],
    ["电脑128台，交换机6台。", "电脑6台，交换机128台。"],
    ["本次采购128台", "本次采购128件"],
    ["采购一百二十八台", "采购一百二十台"],
    ["2027年3月15日", "2027年3月16日"],
    ["保证金5%，首款15%", "保证金15%，首款5%"],
    ["先交10台，再交10台", "先交10台"],
    ["总预算1286500元", "总预算1286501元"],
    ["不要删除记录，120台，不对，应该是128台", "删除记录，128台"]
  ])
  func conflict(_ pair: [String]) {
    var check = TranscriptIntegrity()
    check.ingest(.init(isLast: true, text: pair[0], partial: .init(), hasDefiniteBoundary: true))
    #expect(!check.corroborates(pair[1], pcm: Data()))
    #expect(DictationGuard.evaluate(polished: pair[1], original: pair[0]).text == pair[0])
    do { _ = try check.verified(pair[1], pcm: Data()); Issue.record("未拦截") }
    catch { #expect((error as? SpeechReview)?.boundaryDraft?.contains(pair[0]) == true) }
  }

  @Test("已定稿分句的否定消失要复核，未定稿字幕不参与裁决")
  func confirmed() {
    var check = TranscriptIntegrity()
    #expect(!DictationGuard.agreesWithRecognition("供应商要求交货", "供应商不要求交货", prefix: true))
    let src = "这次采购不要求供应商提供原件"
    check.ingest(.init(isLast: false, text: src, partial: .init(confirmed: src), hasDefiniteBoundary: true))
    check.ingest(.init(isLast: true, text: "这次采购部要求供应商提供原件", partial: .init(), hasDefiniteBoundary: true))
    #expect(throws: SpeechReview.incomplete) { try check.checked(pcm: Data()) }
    check.ingest(.init(isLast: true, text: src + "，也不允许调价。", partial: .init(), hasDefiniteBoundary: true))
    #expect(throws: Never.self) { try check.checked(pcm: Data()) }
  }

  @Test("等值数字与标点不误拦，短句中间大段内容丢失回退")
  func equivalent() {
    for (raw, written) in [("我想了解一下，是不是可以增加一个设置？", "能否增加设置？"),
                           ("文字没显示出来", "文字没有显示出来。")] {
      #expect(!DictationGuard.evaluate(polished: written, original: raw).didFallback)
    }
    let same = "质保三年，保证金百分之五，采购一百二十八台。"
    let formatted = "质保 3 年，保证金 5%，采购 128 台。"
    #expect(DictationGuard.agreesWithRecognition(same, formatted))
    #expect(!DictationGuard.evaluate(polished: formatted, original: same).didFallback)
    let src = "大家使用电脑的时候要寻找信息、整理资料、重复输入，还需要切换窗口。"
    #expect(DictationGuard.evaluate(polished:"大家使用电脑的时候还需要切换窗口。",original:src).didFallback)
  }
}
