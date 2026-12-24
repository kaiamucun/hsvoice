import XCTest

@testable import HSVoice

@MainActor
final class TextInsertionServiceTests: XCTestCase {
  /// Every effect, including activation and the pasteboard, stays in memory.
  @MainActor private final class Fixture {
    var focus: TextDelivery.Focus = .target
    var trusted = true
    var active = true
    var activations = 0
    var posted: [String] = []
    var copied: [String] = []
    var onWait: (TimeInterval) -> Void = { _ in }
    var postSucceeds = true

    func insert(_ text: String) async -> TextInsertionOutcome {
      let delivery = TextDelivery(
        focus: { self.focus },
        isOnConsole: { self.active },
        hasAccessibility: { self.trusted },
        activate: {
          self.activations += 1
          return true
        },
        post: { units in
          guard self.postSucceeds else { return false }
          self.posted.append(String(decoding: units, as: UTF16.self))
          return true
        },
        copy: { self.copied.append($0) },
        wait: { self.onWait($0) })
      return await delivery.insert(text)
    }
  }

  private let text = String(repeating: "あ", count: 19) + "🎤音声入力"

  func testTypingPreservesSurrogatePairsAndClipboard() async {
    let fixture = Fixture()
    let outcome = await fixture.insert(text)
    XCTAssertEqual(outcome, .inserted)
    XCTAssertEqual(fixture.posted, [String(repeating: "あ", count: 19), "🎤音声入力"])
    XCTAssertTrue(fixture.copied.isEmpty)
    XCTAssertEqual(fixture.activations, 0)
  }

  func testClipboardOnlyAndMissingAccessibilityNeverActivateOrType() async {
    let fixture = Fixture()
    fixture.focus = .clipboard
    fixture.trusted = false
    let clipboardOnly = await fixture.insert(text)
    fixture.focus = .hsVoice
    let missingPermission = await fixture.insert(text)
    XCTAssertEqual(clipboardOnly, .copiedOnly)
    XCTAssertEqual(missingPermission, .copiedNoAccessibility)
    XCTAssertEqual(fixture.copied, [text, text])
    XCTAssertEqual(fixture.activations, 0)
    XCTAssertTrue(fixture.posted.isEmpty)
  }

  func testOnlyHSVoiceMayReactivateTheDestination() async {
    let fixture = Fixture()
    fixture.focus = .hsVoice
    fixture.onWait = { [weak fixture] _ in fixture?.focus = .target }
    let outcome = await fixture.insert(text)
    XCTAssertEqual(outcome, .inserted)
    XCTAssertEqual(fixture.activations, 1)
    XCTAssertEqual(fixture.posted.joined(), text)
    XCTAssertTrue(fixture.copied.isEmpty)
  }

  func testChangedTargetNeverStealsFocus() async {
    let fixture = Fixture()
    fixture.focus = .changed
    let outcome = await fixture.insert(text)
    XCTAssertEqual(outcome, .copiedTargetChanged)
    XCTAssertEqual(fixture.activations, 0)
    XCTAssertEqual(fixture.copied, [text])
    XCTAssertTrue(fixture.posted.isEmpty)
  }

  func testActivationTimeoutCopiesOnceWithoutTypingIntoHSVoice() async {
    let fixture = Fixture()
    fixture.focus = .hsVoice
    var elapsed = 0.0
    fixture.onWait = { elapsed += $0 }
    let outcome = await fixture.insert(text)
    XCTAssertEqual(elapsed, Timing.activationTimeout, accuracy: Timing.activationPollInterval)
    XCTAssertEqual(outcome, .copiedTargetChanged)
    XCTAssertEqual(fixture.activations, 1)
    XCTAssertTrue(fixture.posted.isEmpty)
    XCTAssertEqual(fixture.copied, [text])
  }

  func testRevokedPermissionWhileSettlingPreventsTyping() async {
    let fixture = Fixture()
    fixture.onWait = { [weak fixture] _ in fixture?.trusted = false }
    let outcome = await fixture.insert(text)
    XCTAssertEqual(outcome, .copiedNoAccessibility)
    XCTAssertTrue(fixture.posted.isEmpty)
    XCTAssertEqual(fixture.copied, [text])
  }

  func testTargetChangeWhileActivatingOrSettlingPreventsTyping() async {
    for initialFocus in [TextDelivery.Focus.hsVoice, .target] {
      let fixture = Fixture()
      fixture.focus = initialFocus
      fixture.onWait = { [weak fixture] _ in fixture?.focus = .changed }
      let outcome = await fixture.insert(text)
      XCTAssertEqual(outcome, .copiedTargetChanged)
      XCTAssertEqual(fixture.copied, [text])
      XCTAssertTrue(fixture.posted.isEmpty)
    }
  }

  func testInterruptedChunksCopyEntireTextWithPartialEntryWarning() async {
    for loseFocus in [true, false] {
      let fixture = Fixture()
      fixture.onWait = { [weak fixture] delay in
        guard delay == Timing.insertionChunkInterval else { return }
        if loseFocus { fixture?.focus = .changed } else { fixture?.postSucceeds = false }
      }
      let outcome = await fixture.insert(text)
      XCTAssertEqual(outcome, .copiedAfterPartialInsertion)
      XCTAssertEqual(fixture.copied, [text])
      XCTAssertEqual(fixture.posted.count, 1)
    }
  }

  func testCancellationAtAnyWaitStopsBeforeFurtherEventsOrClipboardChanges() async {
    for delay in [
      Timing.activationPollInterval, Timing.insertionSettleDelay, Timing.insertionChunkInterval,
    ] {
      let fixture = Fixture()
      if delay == Timing.activationPollInterval { fixture.focus = .hsVoice }
      fixture.onWait = { interval in
        if interval == delay { withUnsafeCurrentTask { $0?.cancel() } }
      }
      let task = Task { await fixture.insert(text) }
      let outcome = await task.value
      XCTAssertEqual(outcome, .cancelled)
      XCTAssertTrue(fixture.copied.isEmpty)
      XCTAssertEqual(fixture.posted.count, delay == Timing.insertionChunkInterval ? 1 : 0)
    }
  }

  func testCancelledClipboardRequestHasNoEffects() async {
    let fixture = Fixture()
    fixture.focus = .clipboard
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await fixture.insert(text)
    }
    let outcome = await task.value
    XCTAssertEqual(outcome, .cancelled)
    XCTAssertTrue(fixture.copied.isEmpty)
  }

  func testSessionSwitchDuringTypingStopsWithoutCopying() async {
    let fixture = Fixture()
    fixture.onWait = { [weak fixture] delay in
      if delay == Timing.insertionChunkInterval { fixture?.active = false }
    }
    let outcome = await fixture.insert(text)
    XCTAssertEqual(outcome, .cancelled)
    XCTAssertEqual(fixture.posted.count, 1)
    XCTAssertTrue(fixture.copied.isEmpty)
  }
}
