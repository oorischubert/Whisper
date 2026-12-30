import AppKit
import AVFoundation
import SwiftUI
import Combine
import Carbon.HIToolbox
@preconcurrency import UserNotifications

/// Whether a transcription failure is worth interrupting the user with.
/// Free of AppKit so the rule is unit-testable.
enum TranscriptionFailure {
    /// A recording this short that comes back empty is a misclick, not a failure:
    /// there was no time to say anything. Past it an empty transcript is worth
    /// reporting, since it can mean the mic heard nothing when it should have.
    static let misclickDuration: TimeInterval = 3.0

    static func deservesAlert(_ error: Error, recordedFor: TimeInterval) -> Bool {
        // Only an empty transcript is ever written off as a misclick. A real
        // failure — a missing model, a dead key, a rejected request — always reports,
        // however brief the recording was.
        guard let error = error as? TranscriberError,
              case .outputMissing = error else { return true }
        return recordedFor >= misclickDuration
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let recorder = Recorder()
    private let transcriber = Transcriber()
    private var activity: AppActivity = .idle
    private var comboMonitor: GlobalShortcutMonitor?
    private var dictationHotKey: HotKeyManager?
    private var cancellables = Set<AnyCancellable>()
    private var preferencesWindowController: NSWindowController?
    private var transcriptionTask: Task<Void, Never>?
    private var pill: StatusItemPill!
    private var pendingPillUpdate: DispatchWorkItem?
    private lazy var hud = HUDWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupGlobalShortcut()
        setupDictationKey()
        UNUserNotificationCenter.current().delegate = self
        // Starts loading the chosen on-device model so the first dictation is quick.
        _ = LocalModelManager.shared

        if !AppSettings.shared.hasCompletedOnboarding {
            DispatchQueue.main.async { [weak self] in self?.showPreferences(initialTab: .setup) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        transcriptionTask?.cancel()
        // Also covers quitting during the short tail after a stop press.
        if let url = recorder.stop() {
            try? FileManager.default.removeItem(at: url)
        }
        // Synchronous by necessity: a Task would not finish before we exit, and leaving
        // the remap behind would make the mic key silently dead until the next launch.
        if AppSettings.shared.dictationKeyEnabled {
            DictationKeyRemapper.removeSync()
        }
    }

    private func setupGlobalShortcut() {
        comboMonitor = GlobalShortcutMonitor(
            keyCode: AppSettings.shared.comboKeyCode,
            modifiers: AppSettings.shared.comboModifiers
        ) { [weak self] in
            Task { @MainActor in self?.toggleRecording() }
        }

        AppSettings.shared.$comboKeyCode
            .merge(with: AppSettings.shared.$comboModifiers.map { _ in AppSettings.shared.comboKeyCode })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.comboMonitor?.update(
                    keyCode: AppSettings.shared.comboKeyCode,
                    modifiers: AppSettings.shared.comboModifiers
                )
            }
            .store(in: &cancellables)
    }

    private func setupDictationKey() {
        Task { @MainActor in await syncDictationKey(enabled: AppSettings.shared.dictationKeyEnabled) }

        // Use the value the publisher delivers: @Published fires in willSet, so reading
        // the property back inside this sink would see the *old* value.
        AppSettings.shared.$dictationKeyEnabled
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                Task { @MainActor in await self?.syncDictationKey(enabled: enabled) }
            }
            .store(in: &cancellables)

        // A keyboard re-enumerating on wake can drop the mapping.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard AppSettings.shared.dictationKeyEnabled else { return }
                await DictationKeyRemapper.shared.apply()
            }
        }
    }

    private func syncDictationKey(enabled: Bool) async {
        guard enabled else {
            dictationHotKey = nil // deinit unregisters
            await DictationKeyRemapper.shared.remove()
            return
        }

        await DictationKeyRemapper.shared.apply()
        guard DictationKeyRemapper.shared.status == .active else {
            dictationHotKey = nil
            return
        }

        do {
            dictationHotKey = try HotKeyManager(keyCode: UInt32(kVK_F13)) { [weak self] in
                Task { @MainActor in self?.handleDictationKey() }
            }
        } catch {
            // Without the key bound, the remap would only suppress Dictation and give
            // nothing back — a dead mic key. Undo it rather than leave it that way.
            dictationHotKey = nil
            await DictationKeyRemapper.shared.remove()
            DictationKeyRemapper.shared.noteFailure(error.localizedDescription)
        }
    }

    private func handleDictationKey() {
        // While the Settings "Test" button is armed, report the press instead of acting
        // on it — otherwise testing the key would start a recording.
        if DictationKeyRemapper.shared.isTesting {
            DictationKeyRemapper.shared.noteTestPress()
            return
        }
        toggleRecording()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        pill = StatusItemPill(statusItem: statusItem)
        pill.onIconClick = { [weak self] in self?.popUpStatusMenu() }
        pill.onPrimary = { [weak self] in self?.toggleRecording() }
        pill.onCancel = { [weak self] in
            guard let self else { return }
            if self.activity.isTranscribing {
                self.cancelTranscription()
            } else {
                self.cancelRecording()
            }
        }
        pill.update(activity: .idle, controls: AppSettings.shared.statusControlsMode, animated: false)

        // Re-lay-out the pill live when the user changes which buttons show.
        AppSettings.shared.$statusControlsMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
            .store(in: &cancellables)

        updateStatusItem()
    }

    /// Opens the status menu properly attached under the item. Assigning the menu
    /// and clicking the button lets AppKit position it (a manual popUp lands in the
    /// wrong place); `menuDidClose` clears it so inline button clicks keep working.
    private func popUpStatusMenu() {
        let menu = buildMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let primary: NSMenuItem
        switch activity {
        case .idle:
            primary = NSMenuItem(title: "Start Recording", action: #selector(handleStartStop), keyEquivalent: "")
            primary.image = makeMenuImage(systemName: "mic.fill")
        case .recording:
            primary = NSMenuItem(title: "Stop and Transcribe", action: #selector(handleStartStop), keyEquivalent: "")
            primary.image = makeMenuImage(systemName: "stop.fill")
        case .transcribing:
            primary = NSMenuItem(title: "Cancel Transcription", action: #selector(cancelTranscription), keyEquivalent: "")
            primary.image = makeMenuImage(systemName: "xmark")
        }
        primary.target = self
        menu.addItem(primary)

        if activity.isRecording {
            let cancel = NSMenuItem(title: "Cancel Recording", action: #selector(cancelRecording), keyEquivalent: "")
            cancel.target = self
            cancel.image = makeMenuImage(systemName: "xmark")
            menu.addItem(cancel)
        }

        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Settings…", action: #selector(openPreferences), keyEquivalent: ",")
        settings.target = self
        settings.image = makeMenuImage(systemName: "gearshape")
        menu.addItem(settings)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Whisper", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        quit.image = makeMenuImage(systemName: "power")
        menu.addItem(quit)
        return menu
    }

    private func updateStatusItem() {
        let accessibilityDescription: String
        let pillActivity: StatusItemPill.Activity
        switch activity {
        case .idle:
            accessibilityDescription = "Whisper — ready"
            pillActivity = .idle
        case .recording:
            accessibilityDescription = "Whisper — recording"
            pillActivity = .recording
        case .transcribing:
            accessibilityDescription = "Whisper — transcribing"
            pillActivity = .transcribing
        }
        statusItem.button?.toolTip = accessibilityDescription
        pill.update(activity: pillActivity, controls: AppSettings.shared.statusControlsMode, animated: true)
    }

    /// Updates the activity and refreshes the menu-bar pill.
    ///
    /// `pillDelay` holds the pill's *visual* change back by that interval while the
    /// activity state flips immediately. Used when starting a recording: the mic is
    /// already live, but delaying the ✕/width change keeps it from piling onto the
    /// leftward shift macOS makes when the microphone's orange indicator appears.
    private func setActivity(_ newActivity: AppActivity, pillDelay: TimeInterval = 0) {
        activity = newActivity
        pendingPillUpdate?.cancel()
        pendingPillUpdate = nil

        guard pillDelay > 0 else {
            updateStatusItem()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.updateStatusItem() }
        }
        pendingPillUpdate = work
        DispatchQueue.main.asyncAfter(deadline: .now() + pillDelay, execute: work)
    }

    @objc private func handleStartStop() {
        toggleRecording()
    }

    private func toggleRecording() {
        switch activity {
        case .idle:
            startRecording()
        case .recording:
            stopAndTranscribe()
        case .transcribing:
            break
        }
    }

    /// Longest we hold the "speak now" cues while waiting for the mic to wake.
    private static let micWarmupTimeout: TimeInterval = 2.5
    /// Bluetooth mics deliver audio a beat late, so keep listening this long after a
    /// stop press or the last syllable gets clipped.
    private static let recordingTail: Duration = .milliseconds(250)

    private func startRecording() {
        // Without access macOS records silence rather than failing, so check up front.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            // Answering the prompt takes a while, so granting access doesn't start a
            // recording by surprise; the next press does.
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        case .denied, .restricted:
            offerMicrophoneSettings()
            return
        case .authorized:
            break
        @unknown default:
            break
        }

        do {
            try recorder.start()
            let startedAt = Date()
            // Recording starts now (so stop and cancel work right away), but the chime
            // and pill — the cues to start talking — wait until the mic really hears.
            // The timeout doubles as a fallback if the mic never reports in.
            setActivity(.recording(startedAt: startedAt), pillDelay: Self.micWarmupTimeout)
            Task { [weak self] in
                guard let self else { return }
                await self.recorder.waitUntilLive(timeout: Self.micWarmupTimeout)
                guard case .recording(let current) = self.activity, current == startedAt else { return }
                SoundPlayer.playStart()
                // Hold the pill back a beat so it doesn't compound with the menu-bar
                // shift from the OS mic indicator.
                self.setActivity(self.activity, pillDelay: 0.1)
            }
        } catch {
            showAlert("Microphone unavailable", message: error.localizedDescription)
        }
    }

    private func stopAndTranscribe() {
        guard case .recording(let startedAt) = activity else { return }
        let recordedFor = Date().timeIntervalSince(startedAt)
        setActivity(.transcribing)

        let configuration = TranscriptionConfiguration()
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            // Cancelling during the tail just ends it early; the recorder still closes.
            try? await Task.sleep(for: Self.recordingTail)
            // Chime only after the recorder is closed, so it cannot land in the audio.
            let audioURL = self.recorder.stop()
            SoundPlayer.playStop()

            guard let audioURL else {
                self.transcriptionTask = nil
                self.setActivity(.idle)
                self.showAlert("Recording failed", message: "No audio file was created.")
                return
            }

            defer {
                try? FileManager.default.removeItem(at: audioURL)
                self.transcriptionTask = nil
                self.setActivity(.idle)
            }

            do {
                try Task.checkCancellation() // cancelled during the tail
                let attributes = try FileManager.default.attributesOfItem(atPath: audioURL.path)
                let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
                // Started and stopped without speaking: nothing to transcribe, and
                // nothing worth interrupting the user over. Drop it silently.
                guard byteCount >= 3_600 else { return }

                let text = try await self.transcriber.transcribe(
                    audioURL: audioURL,
                    configuration: configuration
                )
                AppSettings.shared.lastTranscript = text

                var pasted = PasteboardManager.paste(
                    text: text,
                    pressEnter: AppSettings.shared.pressEnterAfterPaste,
                    preserveClipboard: AppSettings.shared.preserveClipboard
                )
                if AppSettings.shared.debugPasteToXcode,
                   let xcode = NSRunningApplication.runningApplications(
                    withBundleIdentifier: "com.apple.dt.Xcode"
                   ).first {
                    xcode.activate()
                    try? await Task.sleep(for: .milliseconds(300))
                    pasted = PasteboardManager.paste(
                        text: text,
                        pressEnter: false,
                        preserveClipboard: false
                    ) || pasted
                }

                showTranscriptHUD(text)
                if pasted {
                    notify("Pasted transcript", subtitle: nil)
                } else {
                    notify("Copied transcript", subtitle: "Press Command–V to paste")
                }
            } catch is CancellationError {
                notify("Transcription cancelled", subtitle: nil)
            } catch {
                // A cancelled network request surfaces as URLError.cancelled, not
                // CancellationError, so it would otherwise reach the failure alert
                // below. Whenever the task was cancelled the user asked to stop —
                // that's not an error worth a modal.
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    notify("Transcription cancelled", subtitle: nil)
                    return
                }
                guard TranscriptionFailure.deservesAlert(error, recordedFor: recordedFor) else { return }
                if case .modelNotDownloaded = error as? TranscriberError {
                    offerModelDownload(message: error.localizedDescription)
                    return
                }
                showAlert("Transcription failed", message: error.localizedDescription)
            }
        }
    }

    @objc private func cancelRecording() {
        guard activity.isRecording else { return }
        if let url = recorder.stop() {
            try? FileManager.default.removeItem(at: url)
        }
        SoundPlayer.playStop()
        setActivity(.idle)
    }

    @objc private func cancelTranscription() {
        transcriptionTask?.cancel()
    }

    @objc private func openPreferences() {
        showPreferences(initialTab: .setup)
    }

    /// The chosen local model isn't on this Mac: take the user straight to the model list.
    private func offerModelDownload(message: String) {
        let alert = NSAlert()
        alert.messageText = "Download a model first"
        alert.informativeText = message
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            showPreferences(initialTab: .transcription, switchingTab: true)
        }
    }

    private func offerMicrophoneSettings() {
        let alert = NSAlert()
        alert.messageText = "Microphone access is blocked"
        alert.informativeText = "Turn on Whisper under Privacy & Security › Microphone, then try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            MicrophoneAccess.openSystemSettings()
        }
    }

    private func showPreferences(initialTab: PreferencesView.PrefsTab, switchingTab: Bool = false) {
        if let windowController = preferencesWindowController {
            if switchingTab {
                windowController.window?.contentViewController =
                    NSHostingController(rootView: PreferencesView(initialTab: initialTab))
            }
            windowController.showWindow(nil)
            windowController.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            clearInitialFocus(for: windowController.window)
            return
        }
        let controller = NSHostingController(rootView: PreferencesView(initialTab: initialTab))
        let window = NSWindow(contentViewController: controller)
        window.title = "Whisper Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.center()
        let windowController = NSWindowController(window: window)
        preferencesWindowController = windowController
        windowController.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        clearInitialFocus(for: window)
    }

    /// Prevents the first text field (e.g. the API key) from auto-grabbing focus
    /// and selecting its contents when the settings window appears. The field
    /// becomes editable only once the user clicks into it.
    private func clearInitialFocus(for window: NSWindow?) {
        DispatchQueue.main.async {
            window?.makeFirstResponder(nil)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(self)
    }

    private func makeMenuImage(systemName: String) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        guard let image = NSImage(systemSymbolName: systemName, accessibilityDescription: nil) else {
            return nil
        }
        let configured = image.withSymbolConfiguration(configuration) ?? image
        configured.isTemplate = true
        return configured
    }

    private func notify(_ title: String, subtitle: String?) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            if let subtitle { content.subtitle = subtitle }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        #if DEBUG
        NSLog("[Whisper] \(title)")
        #endif
    }

    private func showAlert(_ title: String, message: String?) {
        let alert = NSAlert()
        alert.messageText = title
        if let message { alert.informativeText = message }
        alert.alertStyle = .warning
        alert.runModal()
        #if DEBUG
        NSLog("[Whisper] \(title)")
        #endif
    }

    private func showTranscriptHUD(_ text: String) {
        guard AppSettings.shared.debugShowPopup else { return }
        hud.show(text: text)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    // The status menu is assigned only for the duration of a click (see
    // popUpStatusMenu); clearing it on close restores the inline buttons' clicks.
    func menuDidClose(_ menu: NSMenu) {
        statusItem.menu = nil
    }
}
