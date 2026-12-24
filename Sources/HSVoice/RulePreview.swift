import SwiftUI

/// Stays below the scrolling editor, so a test phrase remains visible while
/// editing any rule. The phrase lives only for the lifetime of this view.
struct RulePreview: View {
  @ObservedObject var settings: SettingsStore
  @State var input = ""
  @State private var replacer: TextReplacer?

  private struct Rules: Equatable {
    let dictionary: [DictionaryEntry]
    let replacements: [ReplacementRule]
  }

  private var rules: Rules? {
    guard !input.isEmpty else { return nil }
    return Rules(dictionary: settings.dictionaryEntries, replacements: settings.replacementRules)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(
          L.t("辞書と置換をテスト", "Test dictionary and replacements", "测试词典和替换", "사전 및 치환 테스트"),
          systemImage: "text.magnifyingglass"
        )
        .font(.callout.weight(.semibold))
        Spacer()
        Text(
          L.t(
            "AI整形なし・履歴に保存しません", "No AI polish or history",
            "不使用AI润色，不保存历史", "AI 다듬기 및 기록 저장 안 함")
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      HStack {
        TextField(
          L.t(
            "読み・誤認識例や置換したい言葉を入力", "Enter a misheard phrase or a trigger",
            "输入读音、误识别例或触发词", "읽기, 오인식 예 또는 치환할 말을 입력하세요"),
          text: $input
        )
        .textFieldStyle(.roundedBorder)
        if !input.isEmpty {
          Button(L.t("クリア", "Clear", "清除", "지우기")) { input = "" }
            .buttonStyle(.link)
        }
      }

      if !input.isEmpty {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "arrow.turn.down.right").foregroundStyle(.tint)
          if let replacer {
            let output = replacer.apply(
              TextPostProcessor.process(
                input, localeIdentifier: settings.localeIdentifier,
                spokenCommandsEnabled: settings.spokenFormattingCommands))
            ScrollView {
              Text(verbatim: output.isEmpty ? L.t("（空欄）", "(Empty)", "（空白）", "(비어 있음)") : output)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if output == input {
              Text(L.t("変更なし", "Unchanged", "无变化", "변경 없음"))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          } else {
            ProgressView().controlSize(.small)
          }
        }
        .frame(height: 40, alignment: .top)
      }
    }
    .padding(.horizontal, 28)
    .padding(.vertical, 14)
    // Reuse the compiled expressions while typing. Debounce edits to the
    // rules themselves and skip compilation entirely without a sample.
    .task(id: rules) {
      replacer = nil
      guard !input.isEmpty else { return }
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !Task.isCancelled else { return }
      replacer = settings.makeReplacer()
    }
  }
}
