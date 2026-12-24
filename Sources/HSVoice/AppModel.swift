import AppKit
import Combine
import Foundation

@MainActor
protocol TextInserting {
  func currentTarget() -> AppTarget?
  func insert(_ text: String, into target: AppTarget?) async -> TextInsertionOutcome
  func undo(in target: AppTarget?) -> Bool
}

extension TextInsertionService: TextInserting {}

@MainActor
final class AppModel: ObservableObject {
  static let shared = AppModel(
    settings: .shared, history: .shared, usage: .shared,
    insertionService: TextInsertionService(), reviewWindow: ReviewWindowController())

  @Published private(set) var state: VoiceState = .idle
  @Published private(set) var partialTranscript = ""
  @Published private(set) var audioLevel = 0.0
  @Published private(set) var lastTranscript = ""
  @Published private(set) var lastOutcome: TextInsertionOutcome?
  @Published private(set) var isRefining = false
  @Published private(set) var lastRefinementStatus: RefinementStatus?
  @Published private(set) var targetApplicationName: String?
  @Published private(set) var shortcutAvailable = true
  @Published private(set) var repeatShortcutAvailable = true
  /// True while a settings recorder is capturing keys. All global shortcut
  /// registrations are suspended and re-registration is deferred to
  /// `endShortcutCapture()`, so nothing can fire — or steal a keyDown from the
  /// recorder — mid-capture.
  @Published private(set) var isCapturingShortcut = false
  /// False while this login session is switched out (fast user switching).
  /// A switched-out instance still sees the system-wide fn HID state, so it
  /// must neither record nor type — see `UserSession`.
  @Published private(set) var sessionIsActive = true
  @Published private(set) var recordingDuration: TimeInterval = 0
  @Published private(set) var lastErrorMessage: String?
  @Published private(set) var canUndoLastInsertion = false

  let settings: SettingsStore
  let permissions = PermissionsManager.shared
  let history: HistoryStore
  let usage: UsageStatsStore

  init(
    settings: SettingsStore, history: HistoryStore, usage: UsageStatsStore,
    insertionService: TextInserting, reviewWindow: ReviewPresenting
  ) {
    self.settings = settings
    self.history = history
    self.usage = usage
    self.insertionService = insertionService
    self.reviewWindow = reviewWindow
  }

  /// Settings page a non-scene window (the companion window) asked to show.
  /// `SettingsView` consumes and clears it.
  @Published var requestedSettingsPage: SettingsPage?
  /// `openWindow(id: "settings")` captured from inside the SwiftUI scene, so
  /// AppKit-hosted windows can open the settings window too.
  var openSettingsWindowAction: (() -> Void)?

  private let hotKeyManager = GlobalHotKeyManager()
  private let transcriber = SpeechTranscriber()
  private let insertionService: TextInserting
  private let reviewWindow: ReviewPresenting
  private var reviewID: UUID?
  private var target: AppTarget?
  private var resetWorkItem: DispatchWorkItem?
  private var undoExpiryWorkItem: DispatchWorkItem?
  private var recordingTimer: Timer?
  private var lastInsertionTarget: AppTarget?
  private var hasStartedServices = false
  private var recordingContext: RecordingContext?
  private var insertionTask: Task<Void, Never>?
  private var cancellables: Set<AnyCancellable> = []
  private var escapeMonitors: [Any] = []
  private var escapeSessionID: UUID?
  private var sessionObservers: [NSObjectProtocol] = []
  /// When the dictation shortcut went down; decides tap vs. hold in `.auto`.
  private var shortcutPressedAt: Date?
  /// The current recording, or the one before; explains an empty result.
  private var lastRecording: RecordingMeasurement?

  private struct RecordingContext {
    let insertionMode: InsertionMode
    let localeIdentifier: String
    let spokenFormattingCommands: Bool
    let keepHistory: Bool
    let aiRefinementEnabled: Bool
    let aiRefinementMode: RefinementMode
    let aiCustomInstructions: String
    let vocabularyHints: [String]
    let replacer: TextReplacer

    func process(_ text: String) -> String {
      replacer.apply(TextPostProcessor.process(
        text, localeIdentifier: localeIdentifier, spokenCommandsEnabled: spokenFormattingCommands))
    }
  }

  func startServices() {
    guard !hasStartedServices else { return }
    hasStartedServices = true
    permissions.refresh()
    restoreAutomaticInsertionIfAvailable()
    hotKeyManager.onPressed = { [weak self] in self?.handleShortcutPressed() }
    hotKeyManager.onReleased = { [weak self] in self?.handleShortcutReleased() }
    hotKeyManager.onCancelled = { [weak self] in self?.handleShortcutCancelled() }
    hotKeyManager.onRepeatPressed = { [weak self] in self?.handleRepeatShortcutPressed() }
    sessionIsActive = UserSession.isOnConsole()
    observeSessionActivity()
    applyShortcutRegistrations()
    observeLanguageChanges()
    OverlayWindowController.shared.show()
  }

  /// Keeps a recognizer for the selected language ready before the key is pressed.
  ///
  /// `@Published` replays the current value on subscribe, so this covers both the
  /// initial language and every later switch from the menu bar or settings.
  private func observeLanguageChanges() {
    settings.$localeIdentifier
      .removeDuplicates()
      .sink { [weak self] identifier in
        Task { @MainActor in
          guard let self, self.permissions.canTranscribe else { return }
          self.transcriber.prewarm(
            localeIdentifier: identifier,
            includeAnalyzer: self.settings.useAnalyzerEngine
          )
        }
      }
      .store(in: &cancellables)

    // Turning the high-accuracy engine on should immediately fetch its model,
    // so the very next dictation can already use it.
    settings.$useAnalyzerEngine
      .removeDuplicates()
      .filter { $0 }
      .sink { [weak self] _ in
        Task { @MainActor in
          guard let self, self.permissions.canTranscribe else { return }
          self.transcriber.prewarm(localeIdentifier: self.settings.localeIdentifier)
        }
      }
      .store(in: &cancellables)
  }

  /// Fast user switching: a switched-out session keeps running, and the fn
  /// HID poll is system-wide, so without this an instance in another account
  /// records the same dictation and types it a second time.
  private func observeSessionActivity() {
    let center = NSWorkspace.shared.notificationCenter
    sessionObservers.append(
      center.addObserver(
        forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.handleSessionResignedActive() }
      })
    sessionObservers.append(
      center.addObserver(
        forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.handleSessionBecameActive() }
      })
  }

  private func handleSessionResignedActive() {
    sessionIsActive = false
    // A recording in flight belongs to the session the user just left;
    // finishing it would type into whatever the other account has focused.
    cancelListening()
    hotKeyManager.suspendRegistrations()
  }

  private func handleSessionBecameActive() {
    sessionIsActive = true
    applyShortcutRegistrations()
  }

  /// The one place both global shortcuts are (re)registered. They are live
  /// only while this session is on the console and no recorder is capturing.
  private func applyShortcutRegistrations() {
    guard
      ShortcutRegistrationPolicy.shouldRegister(
        sessionIsActive: sessionIsActive, isCapturingShortcut: isCapturingShortcut)
    else {
      hotKeyManager.suspendRegistrations()
      return
    }
    shortcutAvailable = hotKeyManager.register(settings.shortcutChoice)
    applyRepeatShortcutRegistration()
  }

  func setShortcut(_ shortcut: ShortcutChoice) {
    guard isCapturingShortcut || state.allowsConfigurationChanges else { return }
    // A recorded combo that matches a preset becomes that preset, so the
    // preset menu's checkmark and the stored rawValue stay canonical.
    var resolved = shortcut
    if case .custom(.key(let combo)) = shortcut,
      let preset = ShortcutChoice.presets.first(where: { $0.keyCombo == combo })
    {
      resolved = preset
    }
    settings.shortcutChoice = resolved
    guard !isCapturingShortcut else { return }  // registered in endShortcutCapture
    // The dictation shortcut wins a collision: re-evaluate the repeat shortcut
    // so a now-conflicting one is unregistered and flagged instead of
    // double-firing (Carbon happily registers the same combo twice).
    applyShortcutRegistrations()
  }

  func setRepeatShortcutEnabled(_ enabled: Bool) {
    guard isCapturingShortcut || state.allowsConfigurationChanges else { return }
    settings.repeatShortcutEnabled = enabled
    guard !isCapturingShortcut else { return }
    applyRepeatShortcutRegistration()
  }

  func setRepeatShortcut(_ combo: InputCombo) {
    guard isCapturingShortcut || state.allowsConfigurationChanges else { return }
    settings.repeatShortcut = combo
    guard !isCapturingShortcut else { return }
    applyRepeatShortcutRegistration()
  }

  private func applyRepeatShortcutRegistration() {
    guard sessionIsActive else {
      hotKeyManager.unregisterRepeatShortcut()
      return
    }
    guard settings.repeatShortcutEnabled else {
      hotKeyManager.unregisterRepeatShortcut()
      repeatShortcutAvailable = true
      return
    }
    // The recorders check conflicts at capture time, but other paths (the
    // preset menu, enabling the toggle while its stored default collides)
    // bypass them — enforce here so both shortcuts can never share a trigger.
    guard settings.repeatShortcut != settings.shortcutChoice.inputCombo else {
      hotKeyManager.unregisterRepeatShortcut()
      repeatShortcutAvailable = false
      return
    }
    repeatShortcutAvailable = hotKeyManager.registerRepeatShortcut(settings.repeatShortcut)
  }

  /// While the settings recorder is capturing keys, no global shortcut may
  /// fire — the user is pressing candidate combinations, not commands.
  func beginShortcutCapture() {
    isCapturingShortcut = true
    hotKeyManager.suspendRegistrations()
  }

  func endShortcutCapture() {
    isCapturingShortcut = false
    applyShortcutRegistrations()
  }

  /// Global shortcut: type the last dictation again at the current cursor.
  /// Falls back to the newest history entry after a relaunch (history is only
  /// recorded when the user has opted in).
  func handleRepeatShortcutPressed() {
    guard sessionIsActive, state.allowsConfigurationChanges else { return }
    let text = lastTranscript.isEmpty ? (history.entries.first?.text ?? "") : lastTranscript
    guard !text.isEmpty else { return }
    insertText(text)
  }

  func setInsertionMode(_ mode: InsertionMode) {
    guard state.allowsConfigurationChanges else { return }
    settings.setInsertionMode(mode)
  }

  func handleShortcutPressed() {
    guard sessionIsActive else { return }
    switch ActivationPolicy.onPress(mode: settings.activationMode, isListening: state == .listening)
    {
    case .begin:
      shortcutPressedAt = Date()
      beginListeningIfPossible()
    case .stop:
      stopListening()
    case .none:
      break
    }
  }

  func handleShortcutReleased() {
    let heldFor = shortcutPressedAt.map { Date().timeIntervalSince($0) } ?? 0
    shortcutPressedAt = nil
    let action = ActivationPolicy.onRelease(
      mode: settings.activationMode, isListening: state == .listening, heldFor: heldFor)
    guard action == .stop else { return }
    stopListening()
  }

  /// The control-key trigger turned out to be the start of a key combination
  /// (control held past the threshold, then another key): whatever the hold
  /// started is discarded rather than typed, and the combination itself goes
  /// to the frontmost app untouched.
  func handleShortcutCancelled() {
    shortcutPressedAt = nil
    guard state == .listening else { return }
    cancelListening()
  }

  func toggleListening() {
    switch state {
    case .reviewing:
      reviewWindow.bringToFront()
    case .listening:
      stopListening()
    case .idle, .success, .error:
      beginListeningIfPossible()
    case .requestingPermission, .processing:
      break
    }
  }

  func cancelListening() {
    guard state == .listening || state == .processing || state == .reviewing else { return }
    if state == .reviewing {
      dismissReview()
    }
    removeEscapeMonitors()
    transcriber.cancel()
    lastRecording?.finish(at: Date())
    // Refinement stretches .processing to seconds; a cancel must also stop the
    // pending refine+insert task or the discarded dictation would still be
    // typed into whatever has focus later.
    insertionTask?.cancel()
    insertionTask = nil
    isRefining = false
    stopRecordingTimer(resetDuration: true)
    partialTranscript = ""
    audioLevel = 0
    target = nil
    targetApplicationName = nil
    recordingContext = nil
    state = .idle
  }

  func copyLastTranscript() {
    guard !lastTranscript.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(lastTranscript, forType: .string)
    showTransientSuccess(L.t("クリップボードにコピーしました", "Copied to the clipboard", "已复制到剪贴板", "클립보드에 복사했습니다"))
  }

  func repeatLastTranscript() {
    insertText(lastTranscript)
  }

  /// Inserts arbitrary text (the last transcript, or a history entry) into the
  /// most recent external application, honoring the current insertion mode.
  func insertText(_ text: String) {
    guard sessionIsActive, DictationDraft.canSubmit(text), !state.isBusy else { return }
    resetWorkItem?.cancel()
    expireUndoAvailability()

    let mode = settings.insertionMode
    prepareForDelivery(
      DictationDraft(text: text), mode: mode,
      target: mode == .clipboardOnly ? nil : insertionService.currentTarget())
  }

  func undoLastInsertion() {
    guard canUndoLastInsertion, !state.isBusy else { return }
    resetWorkItem?.cancel()
    let didUndo = insertionService.undo(in: lastInsertionTarget)
    expireUndoAvailability()

    if didUndo {
      showTransientSuccess(L.t("直前の入力を取り消しました", "Undid the last insertion", "已撤销上次输入", "마지막 입력을 취소했습니다"))
    } else {
      showError(L.t("入力先が変わったため取り消せませんでした", "Couldn't undo — the target app changed", "输入目标已变化，无法撤销", "입력 대상이 바뀌어 취소할 수 없습니다"))
      scheduleReset(after: Timing.recoverableErrorResetDelay)
    }
  }

  func copyDiagnostics() {
    permissions.refresh()
    let report = DiagnosticsReport.make(
      settings: settings,
      permissions: permissions,
      shortcutAvailable: shortcutAvailable,
      lastError: lastErrorMessage,
      lastEngine: transcriber.lastUsedEngine?.rawValue,
      fnDebug: hotKeyManager.fnDebugSnapshot,
      sessionOnConsole: sessionIsActive,
      lastRefinementStatus: lastRefinementStatus,
      lastRecording: lastRecording?.diagnosticSummary
    )
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(report, forType: .string)
    showTransientSuccess(L.t("診断情報をコピーしました", "Diagnostics copied", "已复制诊断信息", "진단 정보를 복사했습니다"))
  }

  func showOnboarding() {
    OnboardingWindowController.shared.show()
  }

  func showHistory() {
    HistoryWindowController.shared.show()
  }

  func showCompanion() {
    CompanionWindowController.shared.show()
  }

  /// Opens the settings window on a given page. Falls back to raising the
  /// existing window by title when the scene action was never captured.
  func showSettings(page: SettingsPage? = nil) {
    requestedSettingsPage = page
    NSApp.activate(ignoringOtherApps: true)
    if let openSettingsWindowAction {
      openSettingsWindowAction()
    } else if let window = NSApp.windows.first(where: { $0.title == "HS Voice" }) {
      window.makeKeyAndOrderFront(nil)
    }
  }

  func requestPermissions() async {
    guard !state.isBusy else { return }
    resetWorkItem?.cancel()
    state = .requestingPermission
    await permissions.requestTranscriptionPermissions()
    permissions.refresh()

    if permissions.canTranscribe {
      prewarmRecognizerIfPossible()
      state = .idle
      if settings.insertionMode == .automatic && !permissions.canInsertText {
        requestAutomaticInsertionPermission()
      }
      _ = completeOnboardingIfReady()
    } else {
      showError(L.t("マイクと音声認識の許可が必要です", "Microphone and Speech Recognition permissions are required", "需要麦克风和语音识别权限", "마이크와 음성 인식 권한이 필요합니다"))
    }
  }

  func requestAutomaticInsertionPermission() {
    guard !state.isBusy else { return }
    if settings.insertionMode != .review { settings.setInsertionMode(.automatic) }
    if !permissions.requestAccessibility(prompt: true) {
      permissions.openAccessibilitySettings()
    }
    refreshPermissions()
    _ = completeOnboardingIfReady()
  }

  func useClipboardOnlyAndCompleteOnboarding() {
    guard permissions.canTranscribe else { return }
    settings.useClipboardOnlyAsPermissionFallback()
    completeOnboarding()
  }

  @discardableResult
  func completeOnboardingIfReady() -> Bool {
    guard !settings.completedOnboarding, permissions.canTranscribe else { return false }
    guard settings.insertionMode != .automatic || permissions.canInsertText else {
      return false
    }
    completeOnboarding()
    return true
  }

  func completeOnboarding() {
    settings.completedOnboarding = true
    OnboardingWindowController.shared.close()
  }

  func refreshPermissions() {
    permissions.refresh()
    restoreAutomaticInsertionIfAvailable()
    // On a first run the language subscription fires before the user has granted
    // anything, so this is what actually warms the recognizer for the very first
    // dictation after onboarding.
    prewarmRecognizerIfPossible()
    // fn and control run on an Accessibility-backed event tap when they can:
    // re-register so a fresh grant upgrades them from polling alone.
    if settings.shortcutChoice.isBareModifierKey, state.allowsConfigurationChanges,
      ShortcutRegistrationPolicy.shouldRegister(
        sessionIsActive: sessionIsActive, isCapturingShortcut: isCapturingShortcut)
    {
      shortcutAvailable = hotKeyManager.register(settings.shortcutChoice)
    }
    // A fresh Accessibility grant lets a mouse trigger's consuming tap replace
    // the non-consuming NSEvent fallback.
    hotKeyManager.upgradeMouseWatcherIfPossible()
    objectWillChange.send()
  }

  /// Lightweight variant for the 1-second poll while a permissions screen is
  /// visible: re-reads authorization state without re-registering the global
  /// shortcut (tearing the fn event tap down every second would reset its
  /// confirmed state and its low-power watchdog).
  func refreshPermissionStatus() {
    permissions.refresh()
    restoreAutomaticInsertionIfAvailable()
    _ = completeOnboardingIfReady()
  }

  private func prewarmRecognizerIfPossible() {
    guard permissions.canTranscribe else { return }
    transcriber.prewarm(
      localeIdentifier: settings.localeIdentifier,
      includeAnalyzer: settings.useAnalyzerEngine
    )
  }

  private func restoreAutomaticInsertionIfAvailable() {
    _ = settings.restoreAutomaticInsertionIfPermissionGranted(permissions.canInsertText)
  }

  private func beginListeningIfPossible() {
    guard sessionIsActive, !state.isBusy else { return }
    resetWorkItem?.cancel()
    expireUndoAvailability()
    permissions.refresh()

    guard permissions.canTranscribe else {
      showOnboarding()
      Task {
        await requestPermissions()
      }
      return
    }

    target = settings.insertionMode == .clipboardOnly ? nil : insertionService.currentTarget()
    targetApplicationName = target?.displayName
    partialTranscript = ""
    audioLevel = 0
    recordingDuration = 0
    lastOutcome = nil
    lastRecording = nil
    isRefining = false
    let context = RecordingContext(
      insertionMode: settings.insertionMode,
      localeIdentifier: settings.localeIdentifier,
      spokenFormattingCommands: settings.spokenFormattingCommands,
      keepHistory: settings.keepHistory,
      aiRefinementEnabled: settings.aiRefinementEnabled,
      aiRefinementMode: settings.aiRefinementMode,
      aiCustomInstructions: settings.aiCustomInstructions,
      vocabularyHints: settings.vocabularyTerms,
      replacer: settings.makeReplacer()
    )
    recordingContext = context
    if settings.aiRefinementEnabled {
      // Load the model while the user is still speaking, so the refinement
      // after the recording doesn't pay the cold start.
      RefinementService.prewarm()
    }
    state = .listening
    OverlayWindowController.shared.show()

    do {
      try transcriber.start(
        localeIdentifier: settings.localeIdentifier,
        vocabulary: context.vocabularyHints,
        preferOnDevice: settings.preferOnDevice,
        useAnalyzerEngine: settings.useAnalyzerEngine,
        inputDeviceUID: settings.preferredInputDeviceUID,
        onPartial: { [weak self] text in
          self?.partialTranscript = context.process(text)
        },
        onLevel: { [weak self] level in
          self?.audioLevel = level
          self?.lastRecording?.note(level: level)
        },
        onCompletion: { [weak self] result in
          self?.completeTranscription(result)
        }
      )
      lastRecording = RecordingMeasurement(startedAt: Date())
      startRecordingTimer()
      installEscapeMonitors()
      playSoundCue(SoundCue.start)
    } catch {
      transcriber.cancel()
      stopRecordingTimer(resetDuration: true)
      recordingContext = nil
      showError(error.localizedDescription)
      OverlayWindowController.shared.show()
      scheduleReset(after: Timing.startupErrorResetDelay)
    }
  }

  private func stopListening() {
    guard state == .listening else { return }
    stopRecordingTimer()
    lastRecording?.finish(at: Date())
    state = .processing
    audioLevel = 0
    playSoundCue(SoundCue.stop)
    transcriber.finish()
  }

  private func completeTranscription(_ result: Result<String, Error>) {
    // Keep Escape active during AI refinement. Remove its monitors before
    // insertion or on an earlier terminal path, including recognition errors.
    stopRecordingTimer()
    lastRecording?.finish(at: Date())
    guard let recordingContext else { return }
    self.recordingContext = nil
    if state == .listening {
      state = .processing
      audioLevel = 0
    }

    switch result {
    case .success(let rawText):
      let text = recordingContext.process(rawText)
      guard DictationDraft.canSubmit(text) else {
        removeEscapeMonitors()
        let reason = lastRecording?.emptyReason ?? .notRecognized
        showError(reason.message(activationMode: settings.activationMode))
        scheduleReset(after: Timing.recognitionErrorResetDelay)
        return
      }

      partialTranscript = text

      // Snapshotted now: a cancel during refinement nils the properties, and
      // this dictation must not pick up a later recording's target.
      let insertionTarget = target
      let applicationName = targetApplicationName
      insertionTask = Task {
        // Cancellation can happen before this queued MainActor task starts.
        // A discarded request must not change a later recording's UI state.
        guard !Task.isCancelled else { return }
        var finalText = text
        var status: RefinementStatus?
        if recordingContext.aiRefinementEnabled {
          isRefining = true
          let result = await RefinementService.refineWithResult(
            text, mode: recordingContext.aiRefinementMode,
            customInstructions: recordingContext.aiCustomInstructions,
            vocabulary: recordingContext.vocabularyHints,
            applicationName: applicationName)
          guard !Task.isCancelled else { return }
          isRefining = false
          status = result.status
          finalText = result.text ?? text
        }
        let draft = DictationDraft(
          text: finalText, beforePolish: finalText == text ? nil : text,
          recording: .init(
            localeIdentifier: recordingContext.localeIdentifier,
            keepHistory: recordingContext.keepHistory, refinementStatus: status))
        insertionTask = nil
        prepareForDelivery(draft, mode: recordingContext.insertionMode, target: insertionTarget)
      }

    case .failure(let error):
      removeEscapeMonitors()
      showError(readableRecognitionError(error))
      scheduleReset(after: Timing.recognitionErrorResetDelay)
    }
  }

  /// The only path from a completed recognition or a repeat to the insertion
  /// service. Review is a pending decision, not a completed dictation.
  func prepareForDelivery(_ draft: DictationDraft, mode: InsertionMode, target: AppTarget?) {
    guard sessionIsActive else { return }
    resetWorkItem?.cancel()
    removeEscapeMonitors()
    guard mode == .review else {
      deliver(draft.text, draft: draft, target: mode == .automatic ? target : nil)
      return
    }

    partialTranscript = ""
    // The editor needs its own keyboard equivalents even when a global
    // dictation or repeat shortcut was assigned to the same combination.
    if hasStartedServices {
      hotKeyManager.suspendRegistrations()
      // A replay may be the first interaction since the user granted access.
      permissions.refresh()
    }
    reviewID = draft.id
    state = .reviewing
    reviewWindow.present(
      draft, targetName: target?.displayName, canInsert: permissions.canInsertText
    ) { [weak self] decision in
      guard let self, self.reviewID == draft.id, self.state == .reviewing,
        self.sessionIsActive else { return }
      let destination: AppTarget?
      let text: String
      switch decision {
      case .discard:
        self.cancelListening()
        return
      case .copy(let edited):
        destination = nil
        text = edited
      case .insert(let edited):
        destination = target
        text = edited
      }
      guard DictationDraft.canSubmit(text) else { return }
      self.dismissReview()
      self.deliver(text, draft: draft, target: destination)
    }
  }

  private func dismissReview() {
    reviewID = nil
    reviewWindow.dismiss()
    if hasStartedServices && sessionIsActive { applyShortcutRegistrations() }
  }

  private func deliver(_ text: String, draft: DictationDraft, target: AppTarget?) {
    state = .processing
    partialTranscript = text
    insertionTask = Task {
      guard !Task.isCancelled, sessionIsActive else { return }
      let outcome = await insertionService.insert(text, into: target)
      guard !Task.isCancelled, sessionIsActive else { return }
      insertionTask = nil
      guard outcome != .cancelled else {
        cancelListening()
        return
      }
      // A cancelled recording never replaces the previous repeatable text.
      // Replays never duplicate history or usage, even if edited in review.
      if let recording = draft.recording {
        lastTranscript = text
        lastRefinementStatus = text == draft.text ? recording.refinementStatus : nil
        if recording.keepHistory && settings.keepHistory {
          history.add(HistoryEntry(
            text: text, applicationName: target?.displayName,
            localeIdentifier: recording.localeIdentifier))
        }
        usage.recordDictation(
          characters: text.count, applicationName: target?.displayName,
          localeIdentifier: recording.localeIdentifier)
      }
      finishInsertion(outcome, target: target)
    }
  }

  private func readableRecognitionError(_ error: Error) -> String {
    let message = error.localizedDescription
    if message.lowercased().contains("network") {
      return L.t("音声認識サービスに接続できません", "Can't reach the speech recognition service", "无法连接语音识别服务", "음성 인식 서비스에 연결할 수 없습니다")
    }
    return message.isEmpty
      ? L.t("音声認識を完了できませんでした", "Speech recognition didn't finish", "语音识别未能完成", "음성 인식을 완료하지 못했습니다") : message
  }

  private func finishInsertion(_ outcome: TextInsertionOutcome, target: AppTarget?) {
    removeEscapeMonitors()
    var outcome = outcome
    // The service reports .copiedOnly when it had no target to type into, but in
    // automatic mode with the Accessibility grant missing the real story is the
    // permission — surface that instead of a quiet "copied".
    if outcome == .copiedOnly, settings.insertionMode == .automatic,
      !permissions.canInsertText
    {
      outcome = .copiedNoAccessibility
    }
    lastOutcome = outcome

    // Make unexpected clipboard fallbacks visible, especially if a prefix
    // might already have reached the original application.
    if outcome == .copiedNoAccessibility || outcome == .copiedTargetChanged
      || outcome == .copiedAfterPartialInsertion
    {
      expireUndoAvailability()
      showError(outcome.message)
      scheduleReset(after: Timing.recoverableErrorResetDelay)
      return
    }

    lastErrorMessage = nil
    state = .success(outcome.message)

    if outcome == .inserted {
      makeUndoAvailable(for: target)
    } else {
      expireUndoAvailability()
    }
    scheduleReset(after: Timing.successResetDelay)
  }

  private func makeUndoAvailable(for target: AppTarget?) {
    undoExpiryWorkItem?.cancel()
    guard let target else {
      expireUndoAvailability()
      return
    }

    lastInsertionTarget = target
    canUndoLastInsertion = true
    let workItem = DispatchWorkItem { [weak self] in
      self?.expireUndoAvailability()
    }
    undoExpiryWorkItem = workItem
    DispatchQueue.main.asyncAfter(
      deadline: .now() + RecordingLimit.undoAvailabilityDuration,
      execute: workItem
    )
  }

  private func expireUndoAvailability() {
    undoExpiryWorkItem?.cancel()
    undoExpiryWorkItem = nil
    lastInsertionTarget = nil
    canUndoLastInsertion = false
  }

  private func showTransientSuccess(_ message: String) {
    guard state.allowsConfigurationChanges else { return }
    state = .success(message)
    scheduleReset(after: Timing.successResetDelay)
  }

  private func showError(_ message: String) {
    lastErrorMessage = message
    state = .error(message)
  }

  private func startRecordingTimer() {
    stopRecordingTimer()
    let startedAt = Date()
    let timer = Timer(timeInterval: Timing.recordingTick, repeats: true) { [weak self] _ in
      Task { @MainActor in
        self?.tickRecordingTimer(startedAt: startedAt)
      }
    }
    recordingTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  /// The safety stop is checked on every tick, but `recordingDuration` is only
  /// published when the displayed second actually changes. Assigning an
  /// `@Published` property redraws the popover and the floating indicator whether
  /// or not the value moved, and the label has one-second resolution.
  private func tickRecordingTimer(startedAt: Date) {
    guard state == .listening else { return }
    let elapsed = Date().timeIntervalSince(startedAt)

    if Int(elapsed) != Int(recordingDuration) {
      recordingDuration = elapsed
    }

    if elapsed >= RecordingLimit.maximumDuration {
      recordingDuration = elapsed
      stopListening()
    }
  }

  private func stopRecordingTimer(resetDuration: Bool = false) {
    recordingTimer?.invalidate()
    recordingTimer = nil
    if resetDuration {
      recordingDuration = 0
    }
  }

  // MARK: Engine info for presentation

  /// True when this Mac's OS offers the high-accuracy SpeechAnalyzer engine.
  nonisolated var analyzerEngineSupported: Bool {
    SpeechTranscriber.analyzerEngineSupported
  }

  /// True when this Mac's OS ships the Apple Intelligence refinement framework.
  nonisolated var refinementSupported: Bool {
    RefinementService.isSupported
  }

  /// True when the high-accuracy engine can start instantly for the selected language.
  var analyzerEngineReady: Bool {
    transcriber.analyzerEngineReady(localeIdentifier: settings.localeIdentifier)
  }

  // MARK: Sound cues

  private enum SoundCue {
    static let start = "Tink"
    static let stop = "Pop"
  }

  /// Short, quiet cues confirm hands-free that recording started or stopped,
  /// matching what macOS dictation users expect. Off with one toggle.
  private func playSoundCue(_ name: String) {
    guard settings.soundFeedback else { return }
    guard let sound = NSSound(named: NSSound.Name(name)) else { return }
    sound.volume = 0.25
    sound.play()
  }

  // MARK: Escape to cancel

  /// Escape discards recording or in-flight refinement before insertion.
  private func installEscapeMonitors() {
    guard escapeMonitors.isEmpty else { return }
    let sessionID = UUID()
    escapeSessionID = sessionID

    if let local = NSEvent.addLocalMonitorForEvents(
      matching: .keyDown,
      handler: {
        [weak self] event in
        guard let self, event.keyCode == 53,
          self.escapeSessionID == sessionID
        else { return event }
        self.cancelListening()
        return nil
      })
    {
      escapeMonitors.append(local)
    }

    // The global monitor only receives events when Accessibility is granted;
    // without it, esc still works whenever HS Voice itself has focus.
    if let global = NSEvent.addGlobalMonitorForEvents(
      matching: .keyDown,
      handler: {
        [weak self] event in
        guard event.keyCode == 53 else { return }
        Task { @MainActor in
          guard let self, self.escapeSessionID == sessionID else { return }
          self.cancelListening()
        }
      })
    {
      escapeMonitors.append(global)
    }
  }

  private func removeEscapeMonitors() {
    escapeSessionID = nil
    for monitor in escapeMonitors {
      NSEvent.removeMonitor(monitor)
    }
    escapeMonitors.removeAll()
  }

  private func scheduleReset(after seconds: TimeInterval) {
    resetWorkItem?.cancel()
    let workItem = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.state = .idle
      self.partialTranscript = ""
      self.audioLevel = 0
      self.stopRecordingTimer(resetDuration: true)
      self.target = nil
      self.targetApplicationName = nil
      self.recordingContext = nil
    }
    resetWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: workItem)
  }
}
