import AppKit
import SwiftUI
import XCTest

@testable import HSVoice

/// Drives the real recorder in a window placed outside every screen. Events go
/// through `NSApp.sendEvent`, which is what runs local event monitors; nothing
/// is posted to the system and no user application is activated.
@MainActor
final class ShortcutRecorderTests: XCTestCase {
  private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
  }

  private var window: NSWindow!
  private var host: NSView!
  private var log: [String] = []
  /// Height the recorder asks for; it grows when an explanation is shown.
  private var contentHeight: CGFloat { host.fittingSize.height }

  override func setUp() async throws {
    _ = NSApplication.shared
    log = []
  }

  override func tearDown() async throws {
    window?.close()
    window = nil
    host = nil
  }

  /// Shows the recorder and clicks its "Change…" button.
  private func startRecording(_ field: ShortcutRecorderField) throws {
    let size = CGSize(width: 520, height: 120)
    window = KeyWindow(
      contentRect: CGRect(origin: CGPoint(x: -6000, y: -6000), size: size),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    host = NSHostingView(rootView: field.frame(width: size.width))
    host.frame = CGRect(origin: .zero, size: size)
    let container = NSView(frame: host.frame)
    container.addSubview(host)
    window.contentView = container
    window.orderFrontRegardless()
    settle(0.15)
    let button = try XCTUnwrap(host.subviews.first, "no Change… button")
    let center = button.convert(
      CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      NSApp.sendEvent(
        try XCTUnwrap(
          NSEvent.mouseEvent(
            with: type, location: center, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1,
            pressure: type == .leftMouseDown ? 1 : 0)))
      settle()
    }
    XCTAssertEqual(log, ["begin"], "the recorder did not start")
  }

  private func settle(_ seconds: TimeInterval = 0.05) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
  }

  private func send(
    _ type: NSEvent.EventType, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [],
    _ characters: String = ""
  ) throws {
    NSApp.sendEvent(
      try XCTUnwrap(
        NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: flags,
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: characters, charactersIgnoringModifiers: characters,
          isARepeat: false, keyCode: keyCode)))
    settle()
  }

  /// The dictation recorder accepts a lone modifier key; the re-insert recorder
  /// (`lone: false`) does not.
  private func field(lone: Bool = true, noSignalHintDelay: TimeInterval = 60)
    -> ShortcutRecorderField
  {
    ShortcutRecorderField(
      keyLabels: ["fn"],
      noSignalHintDelay: noSignalHintDelay,
      onBegin: { self.log.append("begin") },
      onEnd: { self.log.append("end") },
      onCapture: { self.log.append($0.storageString) },
      onCaptureModifier: lone ? { self.log.append($0.rawValue) } : nil)
  }

  func testCombinationIsRecorded() throws {
    try startRecording(field())
    try send(.flagsChanged, 55, .command)
    try send(.keyDown, 9, .command, "v")
    XCTAssertEqual(log, ["begin", "9:256", "end"])
  }

  func testRightOptionPressedAloneIsRecorded() throws {
    try startRecording(field())
    try send(.flagsChanged, 61, .option)
    XCTAssertEqual(log, ["begin"], "a held modifier may still become a combination")
    try send(.flagsChanged, 61)
    XCTAssertEqual(log, ["begin", "modifierKey:61", "end"])
  }

  func testFnThatReachesTheMacIsRecorded() throws {
    try startRecording(field())
    try send(.flagsChanged, 63, .function)
    try send(.flagsChanged, 63)
    XCTAssertEqual(log, ["begin", "functionKey", "end"])
  }

  func testOptionStartingACombinationIsNotTakenAsALoneKey() throws {
    try startRecording(field())
    try send(.flagsChanged, 61, .option)
    try send(.keyDown, 49, .option, " ")
    try send(.flagsChanged, 61)
    XCTAssertEqual(log, ["begin", "49:2048", "end"])
  }

  func testShiftAloneIsRefusedAndRecordingContinues() throws {
    try startRecording(field())
    let before = contentHeight
    try send(.flagsChanged, 60, .shift)
    try send(.flagsChanged, 60)
    XCTAssertEqual(log, ["begin"])
    XCTAssertGreaterThan(contentHeight, before, "the refusal needs an explanation")
    try send(.flagsChanged, 61, .option)
    try send(.flagsChanged, 61)
    XCTAssertEqual(log, ["begin", "modifierKey:61", "end"])
  }

  func testRecorderWithoutLoneKeySupportRefusesOptionAlone() throws {
    try startRecording(field(lone: false))
    let before = contentHeight
    try send(.flagsChanged, 61, .option)
    try send(.flagsChanged, 61)
    XCTAssertEqual(log, ["begin"])
    XCTAssertGreaterThan(contentHeight, before, "the refusal needs an explanation")
  }

  /// A key handled inside an external keyboard sends nothing at all, so silence
  /// is the only symptom the recorder can explain.
  func testSilenceIsExplainedWhenNoKeySignalArrives() throws {
    try startRecording(field(noSignalHintDelay: 0.2))
    let before = contentHeight
    settle(0.5)
    XCTAssertGreaterThan(contentHeight, before)
    XCTAssertEqual(log, ["begin"], "the hint must not end the recording")
  }

  func testNoSilenceHintOnceAKeySignalArrived() throws {
    try startRecording(field(noSignalHintDelay: 0.4))
    let before = contentHeight
    try send(.flagsChanged, 61, .option)
    settle(0.6)
    XCTAssertEqual(contentHeight, before)
  }
}

final class LoneModifierDetectorTests: XCTestCase {
  func testReportsAKeyThatWentDownAndUpAlone() {
    var detector = LoneModifierDetector()
    XCTAssertNil(detector.modifierChanged(keyCode: 61, anyModifierDown: true))
    XCTAssertEqual(detector.modifierChanged(keyCode: 61, anyModifierDown: false), 61)
  }

  func testOtherInputTurnsTheHoldIntoACombination() {
    var detector = LoneModifierDetector()
    _ = detector.modifierChanged(keyCode: 61, anyModifierDown: true)
    detector.otherInput()
    XCTAssertNil(detector.modifierChanged(keyCode: 61, anyModifierDown: false))
    // The next press starts over.
    _ = detector.modifierChanged(keyCode: 61, anyModifierDown: true)
    XCTAssertEqual(detector.modifierChanged(keyCode: 61, anyModifierDown: false), 61)
  }

  func testTwoModifiersTogetherAreNoLoneKey() {
    var detector = LoneModifierDetector()
    _ = detector.modifierChanged(keyCode: 61, anyModifierDown: true)
    _ = detector.modifierChanged(keyCode: 54, anyModifierDown: true)
    XCTAssertNil(detector.modifierChanged(keyCode: 54, anyModifierDown: true))
    XCTAssertNil(detector.modifierChanged(keyCode: 61, anyModifierDown: false))
    _ = detector.modifierChanged(keyCode: 54, anyModifierDown: true)
    XCTAssertEqual(detector.modifierChanged(keyCode: 54, anyModifierDown: false), 54)
  }
}
