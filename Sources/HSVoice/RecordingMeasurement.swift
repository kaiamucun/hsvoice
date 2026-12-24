import Foundation

/// How long a recording ran and how loud it got. That is enough to tell apart
/// the ways a dictation can come back empty, and it holds nothing that was said,
/// so the diagnostics report can carry it.
struct RecordingMeasurement {
  /// Peak level (0...1, see `AudioLevelMeter`) up to which nothing but silence
  /// reached the app. Even quiet speech lands far above it.
  private static let silenceLevel = 0.02

  private let startedAt: Date
  private var endedAt: Date?
  private var peakLevel = 0.0

  init(startedAt: Date) {
    self.startedAt = startedAt
  }

  mutating func note(level: Double) {
    peakLevel = max(peakLevel, level)
  }

  /// Only the first call counts; whatever follows is processing time.
  mutating func finish(at date: Date) {
    if endedAt == nil { endedAt = date }
  }

  var duration: TimeInterval {
    (endedAt ?? Date()).timeIntervalSince(startedAt)
  }

  /// The most likely reason this recording produced no text.
  var emptyReason: EmptyDictationReason {
    if duration < Timing.minimumUsefulRecording { return .tooShort }
    return peakLevel <= Self.silenceLevel ? .silentMicrophone : .notRecognized
  }

  var diagnosticSummary: String {
    String(format: "%.1f s, peak level %.2f", duration, peakLevel)
  }
}

/// Why a dictation came back empty, each with the advice that fixes it.
enum EmptyDictationReason {
  case tooShort
  case silentMicrophone
  case notRecognized

  func message(activationMode: ActivationMode) -> String {
    switch self {
    case .tooShort where activationMode == .hold:
      return L.t(
        "録音が短すぎました。キーを押したまま話してください",
        "Too short — keep the key held while you speak",
        "录音太短，请按住按键说话",
        "녹음이 너무 짧습니다. 키를 누른 채 말해 주세요")
    case .tooShort:
      return L.t(
        "録音が短すぎました。もう一度お試しください",
        "That recording was too short — try again",
        "录音太短，请重试",
        "녹음이 너무 짧습니다. 다시 시도해 주세요")
    case .silentMicrophone:
      return L.t(
        "マイクに音が入っていません。マイクの設定をご確認ください",
        "No sound from the microphone — check its settings",
        "麦克风没有声音，请检查麦克风设置",
        "마이크에 소리가 들어오지 않습니다. 설정을 확인해 주세요")
    case .notRecognized:
      return L.t(
        "音声を認識できませんでした", "Couldn't recognize any speech", "未能识别语音",
        "음성을 인식하지 못했습니다")
    }
  }
}
