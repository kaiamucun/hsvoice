import XCTest

@testable import HSVoice

/// An empty transcript has three causes the user fixes in different ways, so
/// each needs its own explanation.
final class RecordingMeasurementTests: XCTestCase {
  private func measure(seconds: TimeInterval, levels: [Double]) -> RecordingMeasurement {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    var measurement = RecordingMeasurement(startedAt: start)
    for level in levels { measurement.note(level: level) }
    measurement.finish(at: start.addingTimeInterval(seconds))
    return measurement
  }

  func testAKeyLetGoTooEarlyIsNotBlamedOnTheVoice() {
    // The first 0.35 s never reach the recognizer, so a tap cannot hold a word.
    XCTAssertEqual(measure(seconds: 0.2, levels: [0.5]).emptyReason, .tooShort)
    XCTAssertEqual(measure(seconds: 0.2, levels: []).emptyReason, .tooShort)
  }

  func testAMicrophoneThatDeliversNothingIsNamed() {
    XCTAssertEqual(measure(seconds: 3, levels: [0, 0, 0]).emptyReason, .silentMicrophone)
    XCTAssertEqual(measure(seconds: 3, levels: []).emptyReason, .silentMicrophone)
  }

  func testAudibleSoundWithoutWordsStaysAPlainRecognitionFailure() {
    XCTAssertEqual(measure(seconds: 3, levels: [0, 0.4, 0]).emptyReason, .notRecognized)
    // A quiet room still has a noise floor; that microphone works.
    XCTAssertEqual(measure(seconds: 3, levels: [0.08]).emptyReason, .notRecognized)
  }

  func testDurationStopsWhenTheRecordingStops() {
    var measurement = measure(seconds: 2, levels: [0.4])
    // Finalizing the transcript takes a while; it is not recording time.
    measurement.finish(at: Date(timeIntervalSinceReferenceDate: 9))
    XCTAssertEqual(measurement.duration, 2)
  }

  func testEveryReasonHasItsOwnMessageThatFitsTheOverlay() {
    let language = L.current
    defer { L.current = language }
    L.current = .japanese
    let messages = [ActivationMode.hold, .toggle].flatMap { mode in
      [EmptyDictationReason.tooShort, .silentMicrophone, .notRecognized].map {
        $0.message(activationMode: mode)
      }
    }
    XCTAssertEqual(Set(messages).count, 4, "only the too-short advice depends on the mode")
    // The overlay shows one line, about 32 full-width characters.
    XCTAssertTrue(messages.allSatisfy { $0.count <= 30 }, "\(messages)")
  }

  /// The older engine reports silence as an error, not as an empty transcript.
  /// Apple documents this code as "Failed to recognize any speech."
  func testNoSpeechErrorIsAnEmptyDictationNotAFailure() {
    func isNoSpeech(_ domain: String, _ code: Int) -> Bool {
      SpeechTranscriber.isNoSpeechError(NSError(domain: domain, code: code))
    }
    XCTAssertTrue(isNoSpeech("kAFAssistantErrorDomain", 1110))
    XCTAssertFalse(isNoSpeech("kAFAssistantErrorDomain", 1101), "the service itself failed")
    XCTAssertFalse(isNoSpeech(NSURLErrorDomain, 1110))
  }

  func testDiagnosticsSummaryCarriesTheNumbersOnly() {
    XCTAssertEqual(
      measure(seconds: 3.14, levels: [0.1, 0.42]).diagnosticSummary, "3.1 s, peak level 0.42")
  }
}
