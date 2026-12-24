import AppKit
import SwiftUI
import XCTest

@testable import HSVoice

@MainActor
final class ReviewSnapshotTests: XCTestCase {
  /// Exercise the hosted editor and key equivalents without posting any
  /// events to the system or activating a user application.
  func testReviewKeyboardActions() throws {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 600, height: 365),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    var actions: [ReviewDecision] = []
    let hosting = NSHostingView(
      rootView: DictationReviewView(
        draft: DictationDraft(text: "入力内容"), targetName: "メモ", canInsert: true
      ) { actions.append($0) })
    window.contentView = hosting
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    hosting.layoutSubtreeIfNeeded()

    func textView(in view: NSView) -> NSTextView? {
      if let editor = view as? NSTextView { return editor }
      for child in view.subviews {
        if let editor = textView(in: child) { return editor }
      }
      return nil
    }
    let editor = try XCTUnwrap(textView(in: hosting))
    editor.insertText(
      "編集した内容\n2行目", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))

    func press(_ code: UInt16, _ text: String, modifiers: NSEvent.ModifierFlags = []) throws {
      let event = try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: text,
          charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
      _ = window.performKeyEquivalent(with: event)
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    try press(36, "\r")
    XCTAssertTrue(actions.isEmpty)
    try press(36, "\r", modifiers: .command)
    guard case .insert("編集した内容\n2行目") = actions.first else {
      return XCTFail("Command-Return did not insert")
    }
    try press(53, "\u{1b}")
    guard case .discard = actions.last else { return XCTFail("Escape did not discard") }
    XCTAssertEqual(actions.count, 2)
  }

  func testReviewAndRuleEditors() throws {
    guard snapshotDirectory != nil else { throw XCTSkip("HSVOICE_SNAPSHOT_DIR not set") }
    let language = L.current
    let suite = "HSVoiceTests.snapshot.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer {
      defaults.removePersistentDomain(forName: suite)
      L.current = language
    }
    let settings = SettingsStore(defaults: defaults)
    settings.dictionaryEntries = [.init(term: "JOPTGames", spokenForms: "ジョプトゲームズ")]
    settings.replacementRules = [.init(trigger: "会議リンク", replacement: "https://meet.example.jp")]
    settings.setInsertionMode(.review)
    let draft = DictationDraft(
      text: "明日の打ち合わせは15時に変更になりました。\n会議リンクは後ほどお送りします。",
      beforePolish: "明日えっと打ち合わせは15時に変更になりました。会議リンクは後ほど送ります。")
    let size = CGSize(width: 600, height: 365)
    try writeHosted(
      DictationReviewView(draft: draft, targetName: "メモ", canInsert: true) { _ in },
      size: size, name: "review")
    try writeHosted(
      DictationReviewView(
        draft: DictationDraft(text: "テスト用の文章です。"), targetName: nil, canInsert: false
      ) { _ in },
      size: CGSize(width: 480, height: 290), name: "review-copy")
    try writeHosted(
      RulePreview(settings: settings, input: "ジョプト ゲームズの会議リンク")
        .background(Color(nsColor: .windowBackgroundColor)),
      size: CGSize(width: 620, height: 150), name: "rule-preview")
    settings.appLanguage = .english
    try writeHosted(
      DictationReviewView(draft: draft, targetName: "Notes", canInsert: false) { _ in },
      size: CGSize(width: 480, height: 290), name: "review-en")
  }
}
