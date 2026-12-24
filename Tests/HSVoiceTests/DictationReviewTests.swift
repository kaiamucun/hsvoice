import AppKit
import Combine
import XCTest

@testable import HSVoice

@MainActor
final class DictationReviewTests: XCTestCase {
  @MainActor private final class Effects: TextInserting, ReviewPresenting {
    var decide: ((ReviewDecision) -> Void)?
    var submissions: [String] = []
    var destination: AppTarget?
    var simulatedOutcome: TextInsertionOutcome?
    var raised = 0

    func present(
      _ draft: DictationDraft, targetName: String?, canInsert: Bool,
      decide: @escaping (ReviewDecision) -> Void
    ) {
      self.decide = decide
    }

    func bringToFront() { raised += 1 }
    func dismiss() { decide = nil }
    func currentTarget() -> AppTarget? { AppTarget(application: .current) }
    func undo(in target: AppTarget?) -> Bool { false }

    func insert(_ text: String, into target: AppTarget?) async -> TextInsertionOutcome {
      submissions.append(text)
      destination = target
      return simulatedOutcome ?? (target == nil ? .copiedOnly : .inserted)
    }
  }

  private func makeModel(_ effects: Effects) -> AppModel {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let name = "HSVoiceTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    addTeardownBlock {
      UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
      if FileManager.default.fileExists(atPath: directory.path) {
        try FileManager.default.removeItem(at: directory)
      }
    }
    let settings = SettingsStore(defaults: defaults)
    settings.setInsertionMode(.review)
    settings.keepHistory = true
    return AppModel(
      settings: settings,
      history: HistoryStore(storageURL: directory.appendingPathComponent("history.json")),
      usage: UsageStatsStore(storageURL: directory.appendingPathComponent("usage.json")),
      insertionService: effects, reviewWindow: effects)
  }

  private var draft: DictationDraft {
    DictationDraft(
      text: "明日です。", beforePolish: "えっと明日です",
      recording: .init(localeIdentifier: "ja-JP", keepHistory: true, refinementStatus: .refined))
  }

  private func waitForDelivery(_ model: AppModel) async {
    let settled = expectation(description: "Delivery finished")
    let observer = model.$state.first { !$0.isBusy }.sink { _ in settled.fulfill() }
    await fulfillment(of: [settled], timeout: 2)
    observer.cancel()
  }

  func testEditsAreIndependentAndBlankTextIsNotSubmittable() {
    var edits = ReviewEdits(result: "整形済み", original: "整形前")
    edits.text = "変更済み"
    edits.useOriginal = true
    XCTAssertEqual(edits.text, "整形前")
    edits.text = "原文も変更"
    edits.useOriginal = false
    XCTAssertEqual(edits.text, "変更済み")
    edits.useOriginal = true
    XCTAssertEqual(edits.text, "原文も変更")
    XCTAssertFalse(DictationDraft.canSubmit(" \t\n　"))
    XCTAssertTrue(DictationDraft.canSubmit(" 🎙️ "))
  }

  func testReviewCommitsOnlyTheEditedTextOnce() async throws {
    let effects = Effects()
    let model = makeModel(effects)
    let target = effects.currentTarget()
    model.prepareForDelivery(draft, mode: .review, target: target)
    XCTAssertEqual(model.state, .reviewing)
    XCTAssertEqual(model.lastTranscript, "")
    XCTAssertTrue(model.history.entries.isEmpty)
    XCTAssertTrue(effects.submissions.isEmpty)
    XCTAssertEqual(model.usage.snapshot().totalDictations, 0)
    model.toggleListening()
    XCTAssertEqual(effects.raised, 1)
    model.setInsertionMode(.automatic)
    XCTAssertEqual(model.settings.insertionMode, .review)
    let choose = try XCTUnwrap(effects.decide)
    choose(.insert("  \n"))
    XCTAssertEqual(model.state, .reviewing)
    let edited = "明日です。\n15時に変更します。"
    choose(.insert(edited))
    choose(.copy("重複操作"))
    await waitForDelivery(model)

    XCTAssertEqual(effects.submissions, [edited])
    XCTAssertEqual(effects.destination?.processIdentifier, target?.processIdentifier)
    XCTAssertEqual(model.lastTranscript, edited)
    XCTAssertNil(model.lastRefinementStatus)
    XCTAssertEqual(model.history.entries.map(\.text), [edited])
    XCTAssertEqual(model.usage.snapshot().totalCharacters, edited.count)
    XCTAssertTrue(model.canUndoLastInsertion)
  }

  func testDiscardAndLateCallbacksCannotReplaceThePreviousTextOrASecondReview() async throws {
    let effects = Effects()
    let model = makeModel(effects)
    model.prepareForDelivery(draft, mode: .review, target: effects.currentTarget())
    effects.decide?(.copy("確定済み"))
    await waitForDelivery(model)
    XCTAssertNil(effects.destination)
    XCTAssertFalse(model.canUndoLastInsertion)

    model.prepareForDelivery(draft, mode: .review, target: effects.currentTarget())
    let oldDecision = try XCTUnwrap(effects.decide)
    oldDecision(.discard)
    XCTAssertEqual(model.state, .idle)
    XCTAssertNil(effects.decide)
    model.repeatLastTranscript()
    oldDecision(.insert("破棄した内容"))
    XCTAssertEqual(model.state, .reviewing)
    model.cancelListening()
    XCTAssertEqual(model.state, .idle)
    XCTAssertEqual(model.lastTranscript, "確定済み")
    XCTAssertEqual(effects.submissions, ["確定済み"])
    XCTAssertEqual(model.history.entries.map(\.text), ["確定済み"])
    XCTAssertEqual(model.usage.snapshot().totalDictations, 1)
  }

  func testReplayUsesReviewWithoutDoubleCountingOrRewritingHistory() async {
    let effects = Effects()
    let model = makeModel(effects)
    model.insertText("過去の履歴")
    XCTAssertEqual(model.state, .reviewing)
    model.insertText("別の履歴")
    effects.decide?(.copy("今回だけ編集"))
    await waitForDelivery(model)
    XCTAssertEqual(effects.submissions, ["今回だけ編集"])
    XCTAssertTrue(model.history.entries.isEmpty)
    XCTAssertEqual(model.usage.snapshot().totalDictations, 0)
    XCTAssertEqual(model.lastTranscript, "")
  }

  func testHistoryRequiresOptInAtBothRecordingAndSubmission() async {
    let effects = Effects()
    let model = makeModel(effects)
    model.prepareForDelivery(draft, mode: .review, target: nil)
    model.settings.keepHistory = false
    effects.decide?(.copy(draft.text))
    await waitForDelivery(model)
    XCTAssertTrue(model.history.entries.isEmpty)
    XCTAssertEqual(model.lastRefinementStatus, .refined)
    model.settings.keepHistory = true
    let privateDraft = DictationDraft(
      text: "一時的な入力",
      recording: .init(localeIdentifier: "ja-JP", keepHistory: false, refinementStatus: nil))
    model.prepareForDelivery(privateDraft, mode: .review, target: nil)
    effects.decide?(.copy(privateDraft.text))
    await waitForDelivery(model)
    XCTAssertTrue(model.history.entries.isEmpty)
    XCTAssertEqual(model.usage.snapshot().totalDictations, 2)
  }

  func testAutomaticAndClipboardModesSkipReviewAndCancelledDeliveryIsNotRecorded() async {
    let effects = Effects()
    let model = makeModel(effects)
    model.setInsertionMode(.automatic)
    model.prepareForDelivery(draft, mode: .automatic, target: effects.currentTarget())
    XCTAssertNil(effects.decide)
    await waitForDelivery(model)
    XCTAssertEqual(model.lastOutcome, .inserted)
    XCTAssertNotNil(effects.destination)
    model.setInsertionMode(.clipboardOnly)
    model.insertText("コピー")
    await waitForDelivery(model)
    XCTAssertNil(effects.destination)
    XCTAssertEqual(model.lastOutcome, .copiedOnly)

    effects.simulatedOutcome = .cancelled
    model.prepareForDelivery(draft, mode: .clipboardOnly, target: nil)
    await waitForDelivery(model)
    XCTAssertEqual(model.state, .idle)
    XCTAssertEqual(model.history.entries.count, 1)
    XCTAssertEqual(model.usage.snapshot().totalDictations, 1)
  }
}
