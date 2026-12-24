import AppKit
import SwiftUI

/// A new dictation carries recording metadata. Reusing an existing text never
/// creates another history entry or counts a second dictation.
struct DictationDraft: Identifiable {
  struct Recording {
    let localeIdentifier: String
    let keepHistory: Bool
    let refinementStatus: RefinementStatus?
  }

  let id = UUID()
  let text: String
  var beforePolish: String?
  var recording: Recording?

  static func canSubmit(_ text: String) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}

enum ReviewDecision {
  case insert(String)
  case copy(String)
  case discard
}

@MainActor
protocol ReviewPresenting {
  func present(
    _ draft: DictationDraft, targetName: String?, canInsert: Bool,
    decide: @escaping (ReviewDecision) -> Void)
  func bringToFront()
  func dismiss()
}

@MainActor
final class ReviewWindowController: NSObject, NSWindowDelegate, ReviewPresenting {
  private var window: NSWindow?
  private var onClose: (() -> Void)?

  func present(
    _ draft: DictationDraft, targetName: String?, canInsert: Bool,
    decide: @escaping (ReviewDecision) -> Void
  ) {
    dismiss()
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 365),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = L.t(
      "HS Voice — 入力内容の確認", "HS Voice — Review text", "HS Voice — 确认文本", "HS Voice — 문장 확인")
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.delegate = self
    window.contentView = NSHostingView(
      rootView: DictationReviewView(
        draft: draft, targetName: targetName, canInsert: canInsert, decide: decide))
    window.contentMinSize = NSSize(width: 480, height: 290)
    window.center()
    self.window = window
    onClose = { decide(.discard) }
    bringToFront()
  }

  func bringToFront() {
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  func dismiss() {
    onClose = nil
    window?.delegate = nil
    window?.close()
    window = nil
  }

  func windowWillClose(_ notification: Notification) {
    let discard = onClose
    onClose = nil
    window = nil
    discard?()
  }
}

/// Each version keeps its edits when switching back and forth. Neither
/// version leaves the review window until the user confirms one of them.
struct ReviewEdits {
  var result: String
  var original: String
  var useOriginal = false

  var text: String {
    get { useOriginal ? original : result }
    set {
      if useOriginal { original = newValue } else { result = newValue }
    }
  }
}

struct DictationReviewView: View {
  let draft: DictationDraft
  let targetName: String?
  let canInsert: Bool
  let decide: (ReviewDecision) -> Void
  @State private var edits: ReviewEdits
  @FocusState private var editing: Bool

  init(
    draft: DictationDraft, targetName: String?, canInsert: Bool,
    decide: @escaping (ReviewDecision) -> Void
  ) {
    self.draft = draft
    self.targetName = targetName
    self.canInsert = canInsert && targetName != nil
    self.decide = decide
    _edits = State(
      initialValue: ReviewEdits(result: draft.text, original: draft.beforePolish ?? ""))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(systemName: canInsert ? "text.cursor" : "doc.on.clipboard")
          .font(.title3.weight(.semibold))
          .foregroundStyle(.tint)
          .frame(width: 32, height: 32)
          .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        if canInsert, let targetName {
          VStack(alignment: .leading, spacing: 2) {
            Text(L.t("入力先", "Destination", "输入目标", "입력 대상"))
              .font(.caption).foregroundStyle(.secondary)
            Text(targetName).font(.headline).lineLimit(1).truncationMode(.middle)
          }
        } else {
          Text(
            targetName == nil
              ? L.t(
                "入力先が見つかりません。コピーしてお使いください。", "No destination. Copy the text to use it.",
                "没有输入目标，可复制文本", "입력 대상이 없어 복사할 수 있습니다")
              : L.t(
                "入力にはアクセシビリティの許可が必要です", "Typing requires Accessibility permission.",
                "输入需要辅助功能权限", "입력에는 손쉬운 사용 권한이 필요합니다")
          )
          .font(.callout).foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        if draft.beforePolish != nil {
          Picker(L.t("文章", "Version", "版本", "버전"), selection: $edits.useOriginal) {
            Text(L.t("整形前", "Original", "原文", "원문")).tag(true)
            Text(L.t("AI整形", "AI polish", "AI润色", "AI 다듬기")).tag(false)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .fixedSize()
        }
      }

      VStack(spacing: 6) {
        TextEditor(text: $edits.text)
          .font(.system(size: 15))
          .lineSpacing(4)
          .scrollContentBackground(.hidden)
          .padding(10)
          .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
          .overlay {
            RoundedRectangle(cornerRadius: 9)
              .strokeBorder(
                editing ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.25))
          }
          .accessibilityLabel(L.t("入力する文章", "Text to insert", "要输入的文本", "입력할 문장"))
          .focused($editing)
          .onAppear { editing = true }
        HStack {
          if let status = draft.recording?.refinementStatus, status.usedOriginalText {
            Text(status.message).lineLimit(2)
          }
          Spacer()
          let count = edits.text.count
          Text(L.t("\(count)文字", "\(count) characters", "\(count)字", "\(count)자"))
            .monospacedDigit().fixedSize()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      HStack(spacing: 10) {
        Button(L.t("破棄", "Discard", "丢弃", "버리기")) { decide(.discard) }
          .keyboardShortcut(.cancelAction)
        Spacer()
        HStack(spacing: 10) {
          if canInsert {
            Button(L.t("コピーのみ", "Copy only", "仅复制", "복사만")) { decide(.copy(edits.text)) }
          }
          Button {
            decide(canInsert ? .insert(edits.text) : .copy(edits.text))
          } label: {
            HStack(spacing: 8) {
              Text(
                canInsert
                  ? L.t("入力する", "Insert", "输入", "입력")
                  : L.t("コピー", "Copy", "复制", "복사"))
              Text("⌘↩").opacity(0.8).accessibilityHidden(true)
            }
          }
          .keyboardShortcut(.return, modifiers: .command)
          .buttonStyle(.borderedProminent)
        }
        .disabled(!DictationDraft.canSubmit(edits.text))
      }
      .controlSize(.large)
    }
    .padding(20)
    .background(Color(nsColor: .windowBackgroundColor))
  }
}
