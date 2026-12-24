import XCTest

@testable import HSVoice

final class TextReplacerTests: XCTestCase {
  func testDictionaryCorrectsSpokenFormsToTheTerm() {
    let replacer = TextReplacer(
      dictionary: [DictionaryEntry(term: "JOPTGames", spokenForms: "ジョプトゲームズ, ジョプトゲーム")],
      replacements: [])
    XCTAssertEqual(replacer.apply("ジョプトゲームズの件です"), "JOPTGamesの件です")
    XCTAssertEqual(replacer.apply("ジョプトゲームの件です"), "JOPTGamesの件です")
  }

  func testLongerSpokenFormsWinOverShorterOnes() {
    let replacer = TextReplacer(
      dictionary: [
        DictionaryEntry(term: "JOPT", spokenForms: "ジョプト"),
        DictionaryEntry(term: "JOPTGames", spokenForms: "ジョプトゲームズ"),
      ],
      replacements: [])
    XCTAssertEqual(replacer.apply("ジョプトゲームズとジョプト"), "JOPTGamesとJOPT")
  }

  func testLatinTriggersMatchWholeWordsCaseInsensitively() {
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [ReplacementRule(trigger: "work mail", replacement: "kaia@example.com")])
    XCTAssertEqual(
      replacer.apply("Send it to Work Mail please"), "Send it to kaia@example.com please")
    XCTAssertEqual(replacer.apply("my network mailbox"), "my network mailbox")
  }

  func testReplacementRulesExpandJapaneseTriggers() {
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [ReplacementRule(trigger: "仕事メール", replacement: "kaia@example.com")])
    XCTAssertEqual(replacer.apply("仕事メールに送ってください"), "kaia@example.comに送ってください")
  }

  func testDictionaryRunsBeforeReplacements() {
    let replacer = TextReplacer(
      dictionary: [DictionaryEntry(term: "仕事メール", spokenForms: "ワークメール")],
      replacements: [ReplacementRule(trigger: "仕事メール", replacement: "kaia@example.com")])
    XCTAssertEqual(replacer.apply("ワークメール"), "kaia@example.com")
  }

  func testDictionaryCorrectionsAreNotCorrectedAgain() {
    let replacer = TextReplacer(
      dictionary: [
        DictionaryEntry(term: "JOPT", spokenForms: "ジョプトゲームズ"),
        DictionaryEntry(term: "別の表記", spokenForms: "JOPT"),
      ],
      replacements: [])
    XCTAssertEqual(replacer.apply("ジョプトゲームズとJOPT"), "JOPTと別の表記")
  }

  func testExpandingALinkDoesNotFireAnotherTriggerInsideTheURL() {
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [
        ReplacementRule(trigger: "会議リンク", replacement: "https://meet.example.jp/abc"),
        ReplacementRule(trigger: "meet", replacement: "ミート"),
      ])
    XCTAssertEqual(
      replacer.apply("📅 会議リンクとMEET、会議リンク"),
      "📅 https://meet.example.jp/abcとミート、https://meet.example.jp/abc")
  }

  func testIncompleteRulesNeverDeleteDictatedWords() {
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [
        ReplacementRule(trigger: "住所", replacement: ""),
        ReplacementRule(trigger: "電話番号", replacement: " \t\n　"),
      ])
    XCTAssertTrue(replacer.isEmpty)
    XCTAssertEqual(replacer.apply("住所と電話番号"), "住所と電話番号")
  }

  func testLongerOverlappingRulesWinAndDuplicateTriggersUseTheFirstRule() {
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [
        ReplacementRule(trigger: "新宿", replacement: "A"),
        ReplacementRule(trigger: "宿泊施設", replacement: "B"),
        ReplacementRule(trigger: "宿泊施設", replacement: "C"),
      ])
    XCTAssertEqual(replacer.apply("新宿泊施設と新宿"), "新BとA")
  }

  func testOverlappingMatchCannotHideAnAdjacentUnclaimedTrigger() {
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [
        ReplacementRule(trigger: "いいね", replacement: "👍"),
        ReplacementRule(trigger: "ねね", replacement: "寧々"),
      ])
    XCTAssertEqual(replacer.apply("いいねねねさん"), "👍寧々さん")
  }

  func testMultilineTemplatesKeepTheirWhitespaceAndMetacharacters() {
    let template = "  ご担当者様\n金額は$100です。\n"
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [
        ReplacementRule(trigger: "メール定型", replacement: template),
        ReplacementRule(trigger: "金額", replacement: "費用"),
      ])
    XCTAssertEqual(replacer.apply("メール定型"), template)
  }

  func testBlankEntriesAndSelfReferencesAreIgnored() {
    let replacer = TextReplacer(
      dictionary: [
        DictionaryEntry(term: "   ", spokenForms: "abc"),
        DictionaryEntry(term: "HS Voice", spokenForms: "HS Voice"),
      ],
      replacements: [ReplacementRule(trigger: "", replacement: "x")])
    XCTAssertTrue(replacer.isEmpty)
    XCTAssertEqual(replacer.apply("abc HS Voice"), "abc HS Voice")
  }

  func testReplacementTextIsInsertedLiterally() {
    let replacer = TextReplacer(
      dictionary: [],
      replacements: [ReplacementRule(trigger: "金額", replacement: "$100 (税込) \\1")])
    XCTAssertEqual(replacer.apply("金額です"), "$100 (税込) \\1です")
  }

  func testTermWithoutSpokenFormsChangesNothing() {
    let replacer = TextReplacer(
      dictionary: [DictionaryEntry(term: "HunterSite")], replacements: [])
    XCTAssertTrue(replacer.isEmpty)
    XCTAssertEqual(replacer.apply("ハンターサイト"), "ハンターサイト")
  }
}
