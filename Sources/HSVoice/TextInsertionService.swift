import AppKit
import ApplicationServices
import Foundation

private func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
  UInt64(max(0, seconds) * 1_000_000_000)
}

@MainActor
final class TextInsertionService {
  private var lastExternalTarget: AppTarget?
  private var activationObserver: NSObjectProtocol?

  init() {
    rememberIfEligible(NSWorkspace.shared.frontmostApplication)
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard
        let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
          as? NSRunningApplication
      else { return }
      Task { @MainActor [weak self] in
        self?.rememberIfEligible(application)
      }
    }
  }

  deinit {
    if let activationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
    }
  }

  func currentTarget() -> AppTarget? {
    if let application = NSWorkspace.shared.frontmostApplication,
      isEligible(application)
    {
      let target = AppTarget(application: application)
      lastExternalTarget = target
      return target
    }

    guard let lastExternalTarget, !lastExternalTarget.application.isTerminated else {
      self.lastExternalTarget = nil
      return nil
    }
    return lastExternalTarget
  }

  /// Inserts text by synthesizing Unicode keystrokes directly into the target
  /// application. The clipboard is never touched on the success path — it is
  /// only written as a deliberate fallback when insertion cannot happen, so
  /// the user still has the transcript somewhere.
  func insert(_ text: String, into target: AppTarget?) async -> TextInsertionOutcome {
    let delivery = TextDelivery(
      focus: {
        guard let target else { return .clipboard }
        guard !target.application.isTerminated,
          let frontmost = NSWorkspace.shared.frontmostApplication
        else { return .changed }
        if frontmost.processIdentifier == target.processIdentifier { return .target }
        return frontmost.processIdentifier == ProcessInfo.processInfo.processIdentifier
          ? .hsVoice : .changed
      },
      isOnConsole: UserSession.isOnConsole,
      hasAccessibility: AXIsProcessTrusted,
      activate: { target?.application.activate(options: []) ?? false },
      post: Self.postUnicode,
      copy: { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
      },
      wait: { try? await Task.sleep(nanoseconds: nanoseconds($0)) })
    return await delivery.insert(text)
  }

  func undo(in target: AppTarget?) -> Bool {
    guard UserSession.isOnConsole(), AXIsProcessTrusted(), let target,
      !target.application.isTerminated
    else {
      return false
    }
    guard
      NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
    else {
      return false
    }
    return postCommandKey(virtualKey: 6)
  }

  private static func postUnicode(_ units: [UInt16]) -> Bool {
    guard
      let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
      let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
    else { return false }
    keyDown.flags = []
    keyUp.flags = []
    keyDown.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    keyUp.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    keyDown.post(tap: .cghidEventTap)
    keyUp.post(tap: .cghidEventTap)
    return true
  }

  private func rememberIfEligible(_ application: NSRunningApplication?) {
    guard let application, isEligible(application) else { return }
    lastExternalTarget = AppTarget(application: application)
  }

  private func isEligible(_ application: NSRunningApplication) -> Bool {
    application.processIdentifier != ProcessInfo.processInfo.processIdentifier
      && !application.isTerminated
      && application.activationPolicy != .prohibited
      && application.bundleIdentifier != "com.apple.systempreferences"
  }

  private func postCommandKey(virtualKey: CGKeyCode) -> Bool {
    guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: virtualKey, keyDown: true),
      let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: virtualKey, keyDown: false)
    else { return false }
    keyDown.flags = .maskCommand
    keyUp.flags = .maskCommand
    keyDown.post(tap: .cghidEventTap)
    keyUp.post(tap: .cghidEventTap)
    return true
  }
}

/// One insertion, bound to the original destination. All side effects are
/// synchronous on the main actor except for the deliberate pauses. A pause
/// can invalidate both the destination and the user's intent to send.
@MainActor
struct TextDelivery {
  enum Focus { case clipboard, target, hsVoice, changed }

  let focus: () -> Focus
  let isOnConsole: () -> Bool
  let hasAccessibility: () -> Bool
  let activate: () -> Bool
  let post: ([UInt16]) -> Bool
  let copy: (String) -> Void
  let wait: @MainActor (TimeInterval) async -> Void

  /// UTF-16 units per synthesized keyboard event. `CGEvent` only carries about
  /// 20 units reliably, so longer transcripts are typed in chunks.
  private static let typingChunkLength = 20

  private var canDeliver: Bool { !Task.isCancelled && isOnConsole() }

  func insert(_ text: String) async -> TextInsertionOutcome {
    guard canDeliver else { return .cancelled }
    let initialFocus = focus()
    if initialFocus == .clipboard { return fallback(text, as: .copiedOnly) }
    guard hasAccessibility() else { return fallback(text, as: .copiedNoAccessibility) }
    guard initialFocus != .changed else { return fallback(text, as: .copiedTargetChanged) }

    // A history or review window can take focus. Switching to a different
    // external app, however, must never cause HS Voice to switch it back.
    if initialFocus == .hsVoice {
      guard activate() else { return fallback(text, as: .copiedTargetChanged) }
      let attempts = max(
        1, Int((Timing.activationTimeout / Timing.activationPollInterval).rounded()))
      for _ in 0..<attempts {
        guard canDeliver else { return .cancelled }
        if focus() != .hsVoice { break }
        await wait(Timing.activationPollInterval)
      }
      guard canDeliver else { return .cancelled }
      guard focus() == .target else { return fallback(text, as: .copiedTargetChanged) }
    }

    let units = Array(text.utf16)
    var index = 0
    var delay =
      initialFocus == .hsVoice
      ? Timing.insertionSettleDelayAfterActivation : Timing.insertionSettleDelay
    while index < units.count {
      var end = min(index + Self.typingChunkLength, units.count)
      if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) {
        end -= 1
      }

      await wait(delay)
      guard canDeliver else { return .cancelled }
      guard hasAccessibility() else {
        return fallback(text, as: .copiedNoAccessibility, sent: index)
      }
      guard focus() == .target else {
        return fallback(text, as: .copiedTargetChanged, sent: index)
      }
      guard post(Array(units[index..<end])) else {
        return fallback(text, as: .copiedOnly, sent: index)
      }
      index = end
      delay = Timing.insertionChunkInterval
    }
    return .inserted
  }

  private func fallback(_ text: String, as outcome: TextInsertionOutcome, sent: Int = 0)
    -> TextInsertionOutcome
  {
    guard canDeliver else { return .cancelled }
    // Event delivery is unacknowledged. Recover the full text even on a
    // partial insertion and warn that pasting it may duplicate the prefix.
    copy(text)
    return sent > 0 ? .copiedAfterPartialInsertion : outcome
  }
}
