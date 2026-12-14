import AVFoundation
import Cocoa
import SwiftUI
import os

/// Readable with: log show --predicate 'subsystem == "com.rstiskalek.voicebar"' --last 10m
let logger = Logger(subsystem: "com.rstiskalek.voicebar", category: "app")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSTextFieldDelegate, NSWindowDelegate {
    private static let minSeconds = 0.3
    private static let maxSeconds = 300.0
    private static let silencePeak = 500

    private let settings = Settings.shared
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let recorder = Recorder()
    private var settingsWindow: NSWindow?

    private enum State { case idle, recording, processing }
    private var state = State.idle {
        didSet {
            if state == .idle { finishEdit() }
            updateIcon()
            HotkeyCenter.shared.setEscapeEnabled(state == .recording || edit != nil)
            switch state {
            case .idle: indicator.hide()
            case .recording: indicator.show(.systemRed, reposition: true)
            case .processing: indicator.show(.systemOrange, reposition: false)
            }
        }
    }
    private let indicator = RecordingIndicator()
    private var recordingTimeout: Task<Void, Never>?
    private var edit: VoiceEdit?
    private var editTask: Task<Void, Never>?
    private var activeAction = Action.record
    private var targetApp: NSRunningApplication?

    /// App that consecutive dictations went into; the next one gets a leading space.
    private var continuingIn: pid_t?
    /// The last dictations, newest first, kept across launches so the menu can copy them.
    private var recentTranscripts = UserDefaults.standard.stringArray(forKey: "recentTranscripts") ?? [] {
        didSet { UserDefaults.standard.set(recentTranscripts, forKey: "recentTranscripts") }
    }
    private static let recentCount = 10
    private var status = "Ready" { didSet { logger.notice("status: \(self.status, privacy: .public)") } }

    private let whisper = LocalWhisper.shared
    /// Set after a dictation loads the weights; later ones reuse them until idle.
    private var modelLoaded = false
    private static let releaseAfter: Duration = .seconds(600)
    private var releaseTask: Task<Void, Never>?
    private var usage = UsageLog.load() { didSet { usage.save() } }
    /// Which service transcribed the last dictation, for the menu's status line.
    private var lastEngine = "Groq"
    /// Groq is skipped until then after it reports a rate limit.
    private var groqPausedUntil = UserDefaults.standard.object(forKey: "groqPausedUntil") as? Date ?? .distantPast {
        didSet { UserDefaults.standard.set(groqPausedUntil, forKey: "groqPausedUntil") }
    }
    private let saved = SavedRecordings()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.editMenu()
        migrateOldRecovery()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        HotkeyCenter.shared.onDown = { [weak self] in self?.hotkeyDown($0) }
        HotkeyCenter.shared.onUp = { [weak self] in self?.hotkeyUp($0) }
        settings.onChange = { [weak self] in self?.applyHotkeys() }
        applyHotkeys()
        settings.onAudioChange = { [weak self] in self?.applyAudioSettings() }
        applyAudioSettings()

        // Once the user types or clicks, the cursor may no longer follow the last
        // dictation, so auto-spacing could hit other text.
        NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard !Typer.isOurs(event) else { return }
            MainActor.assumeIsolated { self?.continuingIn = nil }
        }

        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        // Pasting posts a ⌘V keystroke, which needs Accessibility; this prompts once.
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(prompt) {
            status = "Allow VoiceBar under Privacy & Security › Accessibility"
        }
        if !LocalModel.isInstalled() {
            status = "\(LocalModel.name) weights missing"
            openSettings()
        } else if settings.groqFirst, settings.groqKey.isEmpty {
            status = "Add a Groq API key in Settings, or choose “This Mac only”"
        }
        logger.notice("""
            started; accessibility=\(AXIsProcessTrusted(), privacy: .public) \
            microphone=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue, privacy: .public) (3 = authorized)
            """)
    }

    func applicationWillTerminate(_ notification: Notification) {
        edit?.close()
        whisper.shutdown()
    }

    // MARK: - Shortcuts

    private func applyHotkeys() {
        HotkeyCenter.shared.set(settings.hotkeys)
        let bound = settings.hotkeys.map { "\($0.key)=\($0.value.label)" }.sorted().joined(separator: " ")
        logger.notice("shortcuts: \(bound, privacy: .public)")
        let failed = HotkeyCenter.shared.failed
        if !failed.isEmpty { status = "Shortcut in use by another app: \(failed.joined(separator: ", "))" }
    }

    private func applyAudioSettings() {
        recorder.setWarm(settings.keepMicReady)
    }

    private func hotkeyDown(_ action: Action) {
        if action == .escape {
            if state == .recording { stopRecording(discard: true) }
            else { editTask?.cancel(); edit?.close() }
            return
        }
        if action == .insertWrapper { insertWrapper(); return }
        switch state {
        case .idle: startRecording(action)
        case .recording where !settings.holdToTalk: stopRecording()
        default: break
        }
    }

    private func hotkeyUp(_ action: Action) {
        if settings.holdToTalk, state == .recording, action == activeAction { stopRecording() }
    }


    private func insertWrapper() {
        guard state == .idle else { return }
        guard AXIsProcessTrusted() else {
            fail("Allow VoiceBar under Privacy & Security › Accessibility")
            return
        }
        let target = NSWorkspace.shared.frontmostApplication
        let insertion = emptyWrapper(settings.wrapTemplate)
        guard !insertion.text.isEmpty else { return }
        state = .processing
        continuingIn = nil
        Task {
            defer { state = .idle }
            await Typer.waitForModifierRelease()
            guard target == NSWorkspace.shared.frontmostApplication else { return }
            await Typer.paste(insertion.text)
            guard target == NSWorkspace.shared.frontmostApplication else { return }
            for _ in 0..<insertion.left { Typer.press(123 /* Left */) }
            status = "Ready"
        }
    }

    // MARK: - Recording

    private func startRecording(_ action: Action) {
        if action == .voiceEdit {
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.microsoft.VSCode" else {
                fail("Select saved text in a paired VS Code window")
                return
            }
            do { edit = try VoiceEdit() }
            catch { fail("Could not start VoiceBar edit"); return }
            continuingIn = nil
        }
        do {
            try recorder.start()
        } catch {
            finishEdit()
            fail("Microphone: \(error.localizedDescription)")
            return
        }
        activeAction = action
        targetApp = NSWorkspace.shared.frontmostApplication
        state = .recording
        status = "Recording (\(action)) for \(targetApp?.localizedName ?? "unknown app")"
        NSSound(named: "Tink")?.play()

        if let edit {
            editTask = Task {
                guard !(await edit.ready()), self.edit === edit, state == .recording else { return }
                stopRecording(discard: true)
                fail("Select saved text and pair a session in VS Code")
            }
        }
        recordingTimeout = Task {
            do { try await Task.sleep(for: .seconds(Self.maxSeconds)) } catch { return }
            if !Task.isCancelled { stopRecording() }
        }
    }

    private func finishEdit() {
        editTask?.cancel()
        editTask = nil
        edit?.close()
        edit = nil
    }

    private func stopRecording(discard: Bool = false) {
        guard state == .recording else { return }
        recordingTimeout?.cancel()
        recordingTimeout = nil
        let pcm = recorder.stop()
        if discard {
            status = "Recording discarded"
            state = .idle
            return
        }
        let seconds = Self.seconds(pcm)
        let peak = peakLevel(pcm)
        logger.notice("recorded \(seconds, format: .fixed(precision: 2), privacy: .public) s (\(String(describing: self.activeAction), privacy: .public)), peak \(peak, privacy: .public)")
        guard seconds >= Self.minSeconds else {
            status = "Recording too short"
            state = .idle
            return
        }
        // ponytail: fixed threshold (~-36 dBFS peak); make it a setting if a quiet mic trips it.
        guard peak >= Self.silencePeak else {
            status = "Only silence recorded"
            state = .idle
            return
        }
        state = .processing
        if let edit {
            editTask?.cancel()
            editTask = Task {
                defer { state = .idle }
                guard await edit.ready() else { fail("VS Code did not accept the selection"); return }
                do {
                    let instruction = try await transcribeChecked(trimmingSilence(pcm, threshold: Self.silencePeak))
                    try Task.checkCancellation()
                    guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !isLikelyHallucination(instruction) else { fail("No instruction detected"); return }
                    guard targetApp == NSWorkspace.shared.frontmostApplication else {
                        fail("Edit cancelled because focus changed")
                        return
                    }
                    try edit.submit(instruction)
                    status = "Instruction handed to VS Code"
                } catch {
                    if Task.isCancelled { status = "Edit cancelled" }
                    else { fail("Could not transcribe or deliver the edit") }
                }
            }
            return
        }
        let action = activeAction
        let target = targetApp
        Task {
            await process(pcm, action: action, target: target)
            state = .idle
        }
    }

    /// Returns false when the recording could not be transcribed (and was saved for a retry).
    @discardableResult
    private func process(_ pcm: Data, action: Action, target: NSRunningApplication?,
                         isRetry: Bool = false) async -> Bool {
        guard action != .voiceEdit else { return false }
        // A retried recording is already on disk and stays there until it succeeds.
        func keep() -> String { isRetry ? "recording kept" : saveRecovery(wavData(pcm), action: action) }
        let text: String
        do {
            text = try await transcribeChecked(trimmingSilence(pcm, threshold: Self.silencePeak))
        } catch {
            fail("Transcription failed: \(error.localizedDescription); \(keep())")
            // Without the weights, the audio stays on the Mac until they are chosen.
            if !LocalModel.isInstalled() { settings.chooseModelFile() }
            return false
        }
        guard !isLikelyHallucination(text) else {
            status = text.isEmpty ? "No speech detected" : "Ignored “\(text)” (Whisper's filler for noise)"
            return true
        }
        recentTranscripts = Array(([text] + recentTranscripts.filter { $0 != text }).prefix(Self.recentCount))

        await Typer.waitForModifierRelease()
        if let target, target != NSWorkspace.shared.frontmostApplication {
            target.activate()
            // Activation is asynchronous; give it up to a second to take effect.
            for _ in 0..<20 where target != NSWorkspace.shared.frontmostApplication {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        // Text (or Return) typed into whatever app has focus could go anywhere, so
        // nothing is sent unless the dictation's app is still in front.
        let name = target?.localizedName ?? "the app"
        guard target == nil || target == NSWorkspace.shared.frontmostApplication else {
            fail("Not pasted: \(name) is no longer in front; copy it from Recent dictations")
            continuingIn = nil
            return true
        }

        let pid = target?.processIdentifier
        let body = action == .bracket ? wrap(text, in: settings.wrapTemplate) : text
        let insert = (continuingIn != nil && continuingIn == pid) ? " " + body : body
        await Typer.paste(insert)
        continuingIn = pid
        if action == .submit {
            try? await Task.sleep(for: .milliseconds(150))
            guard target == nil || target == NSWorkspace.shared.frontmostApplication else {
                fail("Pasted, but Return not pressed: \(name) is no longer in front")
                continuingIn = nil
                return true
            }
            Typer.press(Typer.returnKey)
            continuingIn = nil
        }
        status = "Ready · last dictation via \(lastEngine)"
        return true
    }

    // MARK: - Transcription

    private var useGroq: Bool { settings.groqFirst && !settings.groqKey.isEmpty && Date() >= groqPausedUntil }

    /// The transcript without Whisper's subtitle outros. When Whisper produced one
    /// ("… Thanks for watching!"), which can also stand in for the words it skipped,
    /// the clip is transcribed once more with another model (Groq) or without the
    /// vocabulary prompt (this Mac), and the fuller of the two cleaned results is kept.
    /// A closing "Thank you." also triggers the second attempt and is kept only when
    /// both attempts hear it.
    private func transcribeChecked(_ pcm: Data) async throws -> String {
        let first = try await transcribe(pcm)
        var (text, outro) = strippingOutros(first)
        let unthanked = withoutClosingThanks(text)
        let fillerOnly = !first.isEmpty && isLikelyHallucination(first) && Self.seconds(pcm) >= 2
        guard outro || fillerOnly || unthanked != nil else { return text }
        status = "Checking transcription…"
        guard let again = try? await transcribe(pcm, retry: true) else { return text }
        var retried = strippingOutros(again).text
        let retriedUnthanked = withoutClosingThanks(retried)
        if unthanked == nil || retriedUnthanked == nil {
            text = unthanked ?? text
            retried = retriedUnthanked ?? retried
        }
        if isLikelyHallucination(retried) { return text }
        return isLikelyHallucination(text) || retried.count > text.count ? retried : text
    }

    /// A different Groq Whisper model for a second attempt.
    private static func otherGroqModel(_ model: String) -> String {
        model.contains("turbo") ? "whisper-large-v3" : "whisper-large-v3-turbo"
    }

    /// Groq when allowed, otherwise (or when Groq fails) the model on this Mac.
    private func transcribe(_ pcm: Data, retry: Bool = false) async throws -> String {
        if useGroq {
            let model = retry ? Self.otherGroqModel(settings.groqModel) : settings.groqModel
            status = "Transcribing with Groq…"
            let start = Date()
            do {
                let groq = Groq(apiKey: settings.groqKey, model: model,
                                language: settings.language, prompt: settings.vocabulary)
                let text = try await groq.transcribe(wav: wavData(pcm))
                lastEngine = "Groq (\(model))"
                usage.record(groq: true, seconds: Self.seconds(pcm))
                logger.notice("Groq transcribed in \(Date().timeIntervalSince(start), format: .fixed(precision: 2), privacy: .public) s")
                return text
            } catch let error as Groq.Failure where error.status == 429 {
                // Rate limited: stay local until Groq says to retry (an hour if it does not say).
                groqPausedUntil = Date().addingTimeInterval(error.retryAfter ?? 3600)
                logger.notice("Groq rate limit; local until \(self.groqPausedUntil, privacy: .public)")
                updateIcon()
            } catch {
                // Offline, a bad key or a server error: this clip goes local, the next tries Groq again.
                logger.error("Groq failed, using local model: \(error.localizedDescription, privacy: .public)")
            }
        }
        // A long initial prompt is itself a known trigger for Whisper's filler, so the retry drops it.
        return try await transcribeLocally(pcm, prompt: retry ? "" : settings.vocabulary)
    }

    private func transcribeLocally(_ pcm: Data, prompt: String) async throws -> String {
        guard LocalModel.isInstalled() else { throw WhisperError("\(LocalModel.name) weights missing") }
        releaseTask?.cancel()
        defer { scheduleRelease() }
        if !modelLoaded {
            status = "Loading \(LocalModel.name)…"
            let seconds = try await whisper.load()
            logger.notice("loaded model in \(seconds, format: .fixed(precision: 1), privacy: .public) s")
            modelLoaded = true
        }
        status = "Transcribing on this Mac…"
        let start = Date()
        let text = try await whisper.transcribe(pcm16: pcm, language: settings.language, prompt: prompt)
        lastEngine = "this Mac"
        usage.record(groq: false, seconds: Self.seconds(pcm))
        logger.notice("transcribed locally in \(Date().timeIntervalSince(start), format: .fixed(precision: 2), privacy: .public) s")
        return text
    }

    /// Frees the model's ~3.5 GB once it has gone unused for a while.
    private func scheduleRelease() {
        guard modelLoaded else { return }
        releaseTask = Task {
            do { try await Task.sleep(for: Self.releaseAfter) } catch { return }
            guard !Task.isCancelled else { return }
            // A dictation starting during release must queue a reload on the Whisper queue.
            modelLoaded = false
            await whisper.release()
            logger.notice("released the local model after idling")
        }
    }

    // MARK: - Saved recordings

    /// Keeps the audio for “Transcribe saved recording”; returns the status to show.
    private func saveRecovery(_ wav: Data, action: Action) -> String {
        do {
            try saved.save(wav, action: action)
        } catch {
            return "recording could not be saved (\(error.localizedDescription))"
        }
        return "recording saved, use “Transcribe saved recording”"
    }

    /// Moves the single recording older versions kept into the saved-recordings folder.
    // ponytail: drop once every install has launched this version.
    private func migrateOldRecovery() {
        let old = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceBar/failed-recording.wav")
        guard let wav = try? Data(contentsOf: old) else { return }
        let action = Action(rawValue: UserDefaults.standard.integer(forKey: "recoveryAction")) ?? .record
        if (try? saved.save(wav, action: action)) != nil { try? FileManager.default.removeItem(at: old) }
        UserDefaults.standard.removeObject(forKey: "recoveryAction")
    }

    /// Transcribes the oldest saved recording into the frontmost app.
    @objc private func transcribeSaved() {
        guard state == .idle, let next = saved.all().first else { return }
        guard let pcm = SavedRecordings.pcm(of: next.file) else {
            try? FileManager.default.removeItem(at: next.file)
            fail("Discarded a damaged saved recording")
            return
        }
        let target = NSWorkspace.shared.frontmostApplication
        state = .processing
        Task {
            // Deleted only once transcribed, so quitting midway keeps it.
            if await process(pcm, action: next.action, target: target, isRetry: true) {
                try? FileManager.default.removeItem(at: next.file)
            }
            state = .idle
        }
    }

    private func fail(_ message: String) {
        status = message
        NSSound(named: "Basso")?.play()
    }

    // MARK: - Menu bar

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let (symbol, tint): (String, NSColor?) = switch state {
        case .idle: ("mic", nil)
        case .recording: ("mic.fill", .systemRed)
        case .processing: ("ellipsis.circle", nil)
        }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "VoiceBar")
        button.contentTintColor = tint
        button.toolTip = "VoiceBar: \(transcriptionSummary)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        func action(_ title: String, _ selector: Selector, key: String = "") {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
        }

        info(status)
        info(transcriptionSummary)
        usage.prune()
        info(usage.summary())
        if !LocalModel.isInstalled() {
            action("Choose \(LocalModel.fileName)…", #selector(chooseModel))
        }
        for (code, name) in [("en", "English"), ("cs", "Czech")] {
            let item = NSMenuItem(title: "Language: \(name)", action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = code
            item.state = settings.language == code ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if let hotkey = settings.hotkeys[.record] {
            info("\(settings.holdToTalk ? "Hold" : "Press") \(hotkey.label) to dictate")
        }
        if let hotkey = settings.hotkeys[.voiceEdit] {
            info("\(settings.holdToTalk ? "Hold" : "Press") \(hotkey.label) to edit in VS Code")
        }
        if let hotkey = settings.hotkeys[.insertWrapper] {
            info("Press \(hotkey.label) to insert empty wrapper")
        }
        if !recentTranscripts.isEmpty {
            menu.addItem(.separator())
            info("Recent dictations (click to copy)")
            for text in recentTranscripts {
                let oneLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
                let short = oneLine.count > 50 ? oneLine.prefix(50) + "…" : Substring(oneLine)
                let item = NSMenuItem(title: String(short), action: #selector(copyTranscript(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = text
                item.toolTip = text
                menu.addItem(item)
            }
            action("Clear recent dictations", #selector(clearRecent))
            menu.addItem(.separator())
        }
        // A text field in the menu, so the wrapper can be retyped without opening Settings.
        let field = NSTextField(string: settings.wrapTemplate)
        field.placeholderString = "empty: no wrapping"
        field.delegate = self
        field.target = self
        field.action = #selector(closeMenu)
        let label = NSTextField(labelWithString: "Wrap in:")
        let row = NSStackView(views: [label, field])
        row.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        row.frame.size = NSSize(width: 260, height: 30)
        let wrapItem = NSMenuItem()
        wrapItem.view = row
        menu.addItem(wrapItem)
        let savedCount = saved.all().count
        if savedCount > 0 {
            action(savedCount == 1 ? "Transcribe saved recording"
                                   : "Transcribe saved recording (oldest of \(savedCount))",
                   #selector(transcribeSaved))
        }
        menu.addItem(.separator())
        action("Settings…", #selector(openSettings), key: ",")
        action("Restart VoiceBar", #selector(restart))
        let quit = NSMenuItem(title: "Quit VoiceBar", action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)
    }

    func controlTextDidChange(_ note: Notification) {
        if let field = note.object as? NSTextField { settings.wrapTemplate = field.stringValue }
    }

    @objc private func selectLanguage(_ item: NSMenuItem) {
        guard let code = item.representedObject as? String else { return }
        settings.language = code
    }

    @objc private func closeMenu() { statusItem.menu?.cancelTracking() }

    /// Relaunches the app once this process has exited, so the new instance
    /// is not handed back to the old one by Launch Services.
    @objc private func restart() {
        let script = "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.1; done; open \"$0\""
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", script, Bundle.main.bundlePath]
        do {
            try relaunch.run()
        } catch {
            fail("Restart failed: \(error.localizedDescription)")
            return
        }
        NSApp.terminate(nil)
    }

    @objc private func clearRecent() { recentTranscripts = [] }

    private var transcriptionSummary: String {
        guard settings.groqFirst else { return "Transcribing on this Mac (\(LocalModel.name))" }
        guard !settings.groqKey.isEmpty else { return "No Groq key: transcribing on this Mac" }
        if Date() < groqPausedUntil {
            return "Groq limit reached: on this Mac until \(Self.clock(groqPausedUntil))"
        }
        return "Groq (\(settings.groqModel)), then this Mac once its limit is reached"
    }

    private static func seconds(_ pcm: Data) -> Double { Double(pcm.count) / Double(2 * Recorder.sampleRate) }

    private static func clock(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    @objc private func chooseModel() { settings.chooseModelFile() }

    @objc private func copyTranscript(_ item: NSMenuItem) {
        guard let text = item.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // An unfinished shortcut recording would otherwise leave every shortcut off.
    func windowWillClose(_ notification: Notification) {
        ShortcutRecorder.shared.stop()
        settingsWindow = nil
    }
    func applicationDidResignActive(_ notification: Notification) { ShortcutRecorder.shared.stop() }

    @objc private func openSettings() {
        settings.refreshModelStatus()
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            window.title = "VoiceBar Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// A menu-bar app has no menu bar of its own, but text fields need the
    /// Edit menu's key equivalents for ⌘V, ⌘C, ⌘X, ⌘A and ⌘Z to work.
    private static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let main = NSMenu()
        main.addItem(item)
        return main
    }
}
