import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Compact keycap row for displaying a shortcut in the settings window.
struct ShortcutKeyCapsView: View {
  let labels: [String]

  var body: some View {
    HStack(spacing: 4) {
      ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
        Text(label)
          .font(.system(size: 11.5, weight: .semibold, design: .rounded))
          .padding(.horizontal, 7)
          .frame(minWidth: 26)
          .frame(height: 22)
          .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
              .fill(Color.primary.opacity(0.07))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.16))
          )
      }
    }
  }
}

/// Tells a modifier key pressed on its own from the start of a combination: it
/// counts once it has gone down and come back up with nothing else in between.
struct LoneModifierDetector {
  private enum Phase {
    case idle
    case alone(UInt16)
    case combined
  }

  private var phase = Phase.idle

  /// Feeds one modifier change; returns the key code when a lone press ends.
  mutating func modifierChanged(keyCode: UInt16, anyModifierDown: Bool) -> UInt16? {
    switch phase {
    case .idle:
      if anyModifierDown { phase = .alone(keyCode) }
    case .alone(let key):
      phase = anyModifierDown ? .combined : .idle
      if !anyModifierDown { return key }
    case .combined:
      if !anyModifierDown { phase = .idle }
    }
    return nil
  }

  /// Another key or a mouse button was pressed.
  mutating func otherInput() {
    if case .alone = phase { phase = .combined }
  }
}

/// A "press the keys — or the mouse button — you want" shortcut recorder.
///
/// While recording, event monitors capture the next non-modifier key press or
/// middle/side mouse button press together with the modifiers held at that
/// moment and hand it to `onCapture`. A modifier key pressed and released on its
/// own goes to `onCaptureModifier` where that is supported. A bare `esc`
/// cancels. `onBegin` / `onEnd` bracket the capture so the app can suspend its
/// own global shortcuts while keys are tried out (the capture callbacks run
/// before `onEnd`, so re-registration on ending already sees the new choice).
/// `captureDisabled` greys out the "Change…" button while another recorder on
/// the same screen is capturing.
struct ShortcutRecorderField: View {
  let keyLabels: [String]
  var captureDisabled = false
  var noSignalHintDelay = Timing.recorderNoSignalHintDelay
  /// Returns true when the combo is already used elsewhere in the app; the
  /// recorder then refuses it and keeps listening.
  var isConflicting: (InputCombo) -> Bool = { _ in false }
  let onBegin: () -> Void
  let onEnd: () -> Void
  let onCapture: (InputCombo) -> Void
  /// `nil` where a modifier key alone cannot serve as the shortcut.
  var onCaptureModifier: ((ShortcutChoice) -> Void)?

  private enum Hint {
    case needsModifier
    case notUsableAlone
    case conflict
    case noSignal
  }

  @State private var isRecording = false
  @State private var monitors: [Any] = []
  @State private var hint: Hint?
  @State private var sawInput = false

  var body: some View {
    VStack(alignment: .trailing, spacing: 4) {
      HStack(spacing: 8) {
        if isRecording {
          Text(
            L.t(
              "キーかマウスボタンを押してください…", "Press keys or a mouse button…",
              "请按下按键或鼠标按钮…", "키 또는 마우스 버튼을 눌러 주세요…"))
            .font(.caption.weight(.medium))
            .foregroundStyle(.orange)
          Button(L.t("キャンセル", "Cancel", "取消", "취소")) {
            cancelRecording()
          }
          .controlSize(.small)
        } else {
          ShortcutKeyCapsView(labels: keyLabels)
          Button(L.t("変更…", "Change…", "更改…", "변경…")) {
            startRecording()
          }
          .controlSize(.small)
          .disabled(captureDisabled)
        }
      }
      if let hint {
        Text(hintText(hint))
          .font(.caption)
          .foregroundStyle(.orange)
          .multilineTextAlignment(.trailing)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    // A key that is handled inside the keyboard produces no event of any kind.
    // Say so, instead of leaving the user pressing a dead key.
    .task(id: isRecording) {
      guard isRecording else { return }
      try? await Task.sleep(nanoseconds: UInt64(noSignalHintDelay * 1_000_000_000))
      guard !Task.isCancelled, isRecording, !sawInput else { return }
      hint = .noSignal
    }
    .onDisappear { cancelRecording() }
    // Switching to another app while recording would leave every global
    // shortcut suspended with no visible reason — treat it as a cancel.
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
    ) { _ in
      cancelRecording()
    }
  }

  private func hintText(_ hint: Hint) -> String {
    switch hint {
    case .needsModifier:
      return L.t(
        "修飾キー（⌃⌥⇧⌘）と組み合わせてください。F1〜F19とマウスの中央・サイドボタンは単体でも使えます。",
        "Combine with a modifier key (⌃⌥⇧⌘). F1–F19 and middle/side mouse buttons may be used alone.",
        "请与修饰键（⌃⌥⇧⌘）组合使用。F1〜F19及鼠标中键/侧键可单独使用。",
        "수정 키（⌃⌥⇧⌘）와 조합해 주세요. F1〜F19와 마우스 가운데/사이드 버튼은 단독으로도 사용할 수 있습니다.")
    case .notUsableAlone:
      return L.t(
        "このキーは単体では登録できません。ほかのキーと組み合わせてください。",
        "This key can't be used on its own. Combine it with another key.",
        "此按键不能单独使用，请与其他按键组合。",
        "이 키는 단독으로 등록할 수 없습니다. 다른 키와 조합해 주세요.")
    case .noSignal:
      return L.t(
        "押しても反応しないキーは、信号がMacに届いていない可能性があります（外付けキーボードのfnなど）。別のキーを選んでください。",
        "If a key does nothing here, its signal may not reach the Mac (such as fn on an external keyboard). Choose another key.",
        "如果按下后没有反应，该按键的信号可能未传到Mac（例如外接键盘的fn）。请选择其他按键。",
        "눌러도 반응이 없는 키는 신호가 Mac에 전달되지 않는 것일 수 있습니다（외장 키보드의 fn 등）. 다른 키를 선택해 주세요.")
    case .conflict:
      return L.t(
        "この組み合わせは既に他の機能に割り当てられています。",
        "This combination is already assigned to another function.",
        "该组合已分配给其他功能。",
        "이 조합은 이미 다른 기능에 할당되어 있습니다.")
    }
  }

  private func startRecording() {
    guard !isRecording else { return }
    isRecording = true
    hint = nil
    sawInput = false
    onBegin()
    var loneModifier = LoneModifierDetector()
    if let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
      loneModifier.otherInput()
      handleKeyDown(event)
      // Recorded keystrokes must never reach the settings window's controls.
      return nil
    }) {
      monitors.append(keyMonitor)
    }
    // Modifier keys never produce a keyDown, only flagsChanged.
    if let modifierMonitor = NSEvent.addLocalMonitorForEvents(
      matching: .flagsChanged,
      handler: { event in
        handleModifierChange(event, detector: &loneModifier)
        return event
      })
    {
      monitors.append(modifierMonitor)
    }
    // Middle/side mouse buttons are recordable too. The local monitor covers
    // clicks on the settings window itself; the global one lets the user press
    // the button anywhere (left/right clicks are never captured, so the
    // Cancel button stays clickable).
    if let mouseLocal = NSEvent.addLocalMonitorForEvents(
      matching: .otherMouseDown,
      handler: { event in
        loneModifier.otherInput()
        handleMouseDown(event)
        return nil
      })
    {
      monitors.append(mouseLocal)
    }
    if let mouseGlobal = NSEvent.addGlobalMonitorForEvents(
      matching: .otherMouseDown,
      handler: { event in
        loneModifier.otherInput()
        handleMouseDown(event)
      })
    {
      monitors.append(mouseGlobal)
    }
  }

  private func handleModifierChange(_ event: NSEvent, detector: inout LoneModifierDetector) {
    sawInput = true
    if event.keyCode == kVK_CapsLock {
      hint = .notUsableAlone
      return
    }
    // macOS reports fn for arrows and the function row too; that is not fn.
    if event.keyCode == kVK_Function, GlobalHotKeyManager.anyFnSynthesizerKeyIsDown() { return }
    let held = event.modifierFlags.intersection([.control, .option, .shift, .command, .function])
    guard
      let keyCode = detector.modifierChanged(
        keyCode: event.keyCode, anyModifierDown: !held.isEmpty)
    else { return }
    guard let onCaptureModifier, let choice = ShortcutChoice(recordedModifier: keyCode) else {
      hint = .notUsableAlone
      return
    }
    finishRecording { onCaptureModifier(choice) }
  }

  private func handleKeyDown(_ event: NSEvent) {
    sawInput = true
    let modifiers = KeyCombo.carbonModifiers(from: event.modifierFlags)

    // A bare esc cancels the recording (esc plus modifiers is recordable).
    if event.keyCode == 53, modifiers == 0 {
      cancelRecording()
      return
    }

    accept(.key(KeyCombo(keyCode: event.keyCode, carbonModifiers: modifiers)))
  }

  private func handleMouseDown(_ event: NSEvent) {
    sawInput = true
    accept(
      .mouse(
        MouseButtonCombo(
          buttonNumber: Int32(event.buttonNumber),
          carbonModifiers: KeyCombo.carbonModifiers(from: event.modifierFlags)
        )))
  }

  private func accept(_ combo: InputCombo) {
    guard combo.isUsableAsGlobalShortcut else {
      hint = .needsModifier
      return
    }
    guard !isConflicting(combo) else {
      hint = .conflict
      return
    }

    finishRecording { onCapture(combo) }
  }

  private func finishRecording(_ deliver: () -> Void) {
    tearDownMonitors()
    isRecording = false
    hint = nil
    deliver()
    onEnd()
  }

  private func cancelRecording() {
    tearDownMonitors()
    hint = nil
    guard isRecording else { return }
    isRecording = false
    onEnd()
  }

  private func tearDownMonitors() {
    for monitor in monitors {
      NSEvent.removeMonitor(monitor)
    }
    monitors = []
  }
}
