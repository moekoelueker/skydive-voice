import AppKit
import Combine
import ServiceManagement

#if !TESTING // main.swift, which defines Companion, is not part of the test build.

// What the public release adds to the menu bar app: the Setup Guide, the voice files,
// Sparkle updates, the Skydive compatibility notice and Help. main.swift calls
// startRelease(), addReleaseStatusRows() and releaseSmokeTest(), and its menu links
// to openSetupGuide, openHelp and checkForUpdates, so the core stays small.

@MainActor
private enum Release {
    static var guide: SetupGuideWindow?
    static var help: TroubleshootingWindow?
    static var helpModel = TroubleshootingModel()
    static var watch = CompatibilityWatch()
    static var notice = false
    static var lastCompatibilityCheck = -Double.infinity
    static var terminate: DispatchSourceSignal?
    /// A warm-up started with no Core ML cache: "Preparing voice, first time only"
    /// until that first load finishes (the cache folder appears early in the load).
    static var coldWarm = false
    static let successes: Set<String> = ["Watching Skydive", "Waiting for a marked reply", "Marked reply detected"]
    /// Remove Skydive Voice data is running (an update waits for it, U9).
    static var removing = false
    /// The update gate's microphone listeners: the call guard's Core Audio listeners in an
    /// instance of their own, started only while the microphone is the remaining blocker (U13).
    static var updateMic: InputActivity?
    static var updateObservers: [NSObjectProtocol] = []
    static var installerWatch: AnyCancellable?
    static var whatsNew: WhatsNewWindow?
    static var updateComplete: UpdateCompleteWindow?
    static var completeObserver: NSObjectProtocol?
    /// The end of a shortcut recording looks at a waiting update again (Astra 5).
    static var recordingWatch: RecordingWatch?

    /// The Skydive process the update gate looks at. Rehearsal builds only (build.sh defines
    /// REHEARSAL for scripts/rehearse-update.sh): the rehearsal can switch the Skydive check off for
    /// a leg once it saw a real Skydive on this Mac hold the install. Other builds do not contain
    /// this, and the bundle check rejects a binary that does.
    static func skydive() -> pid_t? {
        #if REHEARSAL
        if Updates.rehearsal && UserDefaults.standard.bool(forKey:"rehearsal.ignoreSkydive") {return nil}
        #endif
        return Identity.sky()
    }
}

extension Companion {
    /// Call once at launch. Returns true when the Setup Guide opened by itself.
    func startRelease() -> Bool {
        let defaults = SetupState.defaults
        _ = SetupGuideModel.upgrading(defaults) // decide before any 1.0 preference is written
        let installer = VoiceInstaller.shared
        installer.willRemove = { [weak self] in self?.speech.stop(unload:true) }
        installer.didInstall = { [weak self] in
            guard let self else {return}
            self.controls.retry()
            if VoiceIssue.allFailures.contains(self.speech.status) {self.speech.stop(unload:true)}
            // Compile the voice for this Mac now, silently, while the user reads on.
            Release.coldWarm = !Self.voiceCacheExists()
            self.speech.warm()
            self.icon()
        }
        // Quit cleanly on SIGTERM too (logout tools, the update rehearsal), so the worker
        // stops and Sparkle can finish an update that waits for the app to quit. Like Quit and
        // logout, it is never held back by an update (U11).
        signal(SIGTERM,SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal:SIGTERM,queue:.main)
        terminate.setEventHandler {Updates.shared.model.quit();NSApp.terminate(nil)}
        terminate.resume()
        Release.terminate = terminate
        // Logout or shutdown: like Quit, unless it gets cancelled (UpdateModel.powerOff).
        NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.willPowerOffNotification,object:nil,queue:.main) { _ in
            MainActor.assumeIsolated {Updates.shared.model.powerOff()}
        }
        connectUpdates()
        connectUpdateComplete()
        // The guide's window and model are made only when it is shown (no window, view
        // or timer at launch otherwise). A 0.4 upgrade completes from its Done screen.
        let needsMove = AppLocation.needsMove()
        if SetupGuideModel.startsUpdates(defaults,needsMove:needsMove) {Updates.shared.start()}
        guard SetupGuideModel.opensAtLaunch(defaults,needsMove:needsMove) else {return false}
        showSetupGuide(fromMenu:false)
        return true
    }

    /// Right under the menu's status rows: the Skydive compatibility notice, and Finish
    /// Setup… while setup is not complete, since nothing starts by itself before that.
    /// Once it is, the menu's help section offers the Setup Guide instead.
    func addReleaseStatusRows() {
        if Release.notice {
            row(SkydiveCompatibility.notice)
            row("Dismiss for this version",#selector(dismissCompatibility))
        }
        if !SetupState.completed {
            row("Finish Setup…",#selector(openSetupGuide)).image = NSImage(systemSymbolName:"checklist",accessibilityDescription:nil)
        }
    }

    @objc func openSetupGuide() {showSetupGuide(fromMenu:true)}
    @objc func checkForUpdates() {Updates.shared.check()}
    @objc func dismissCompatibility() {
        let version = SkydiveCompatibility.installedVersion(pid:Identity.sky())
        SetupState.defaults.set(version,forKey:SkydiveCompatibility.dismissedKey)
        Release.notice = false
        Release.watch = CompatibilityWatch()
        icon()
    }

    /// Help shows the installed and tested Skydive versions as plain facts. The notice
    /// itself appears only from compatibilityTick's evidence: visible Skydive windows
    /// failing the overlay allowlist several checks in a row (R50).
    @objc func openHelp() {
        let model = Release.helpModel
        model.snapshot = { [weak self] in self?.diagnostics() ?? Diagnostics() }
        model.noticeActive = { Release.notice }
        model.dismissNotice = { [weak self] in self?.dismissCompatibility() }
        model.checkForUpdates = { Updates.shared.check() }
        model.openGuide = { [weak self] in self?.showSetupGuide(fromMenu:true) }
        model.removeData = { [weak self] in
            guard let self else {return .filesStayed}
            self.disable()
            self.speech.stop(unload:true)
            Release.guide?.model.forgetForRemoval()
            // A download or a fingerprint check stops and has really ended before the folder
            // goes, so nothing recreates it and no late completion warms the voice (REV-13).
            Release.removing = true
            defer {Release.removing = false;Updates.shared.model.reevaluate()}
            await VoiceInstaller.shared.stopForRemoval()
            // History closes its connection on .skydiveVoiceWillRemoveData before the
            // folder goes, and stays closed until setup completes again.
            let removed = DataRemoval.run(removeLoginItem:{ self.always.settings.removeLoginItem() })
            VoiceInstaller.shared.finishRemoval()
            self.always.window?.model.reload()
            self.icon()
            return removed
        }
        model.removed = nil
        let window = Release.help ?? TroubleshootingWindow(model:model)
        Release.help = window
        window.show()
    }

    /// True while the app runs from the disk image or a translocated copy. Monitoring, and
    /// with it any Screen Recording request, waits until it has moved to Applications.
    func releaseBlocksStart() -> Bool {
        guard AppLocation.needsMove() else {return false}
        showSetupGuide(fromMenu:false)
        return true
    }

    /// True when the voice files are missing, after opening the guide at the voice step.
    func guideIfVoiceMissing() -> Bool {
        VoiceInstaller.shared.refresh()
        guard !VoiceInstaller.shared.installed else {return false}
        showSetupGuide(fromMenu:false)
        if let model = Release.guide?.model, !model.needsMove {model.show(.voice)}
        return true
    }

    static func voiceCacheExists() -> Bool {
        FileManager.default.fileExists(atPath:VoiceFiles.workerHome(VoiceFiles.root).appendingPathComponent("Library/Caches").path)
    }
    /// The first warm-up finished: later warm-ups are ordinary.
    func voiceWarmed() {Release.coldWarm = false}

    /// Lock, sleep or a session switch: Try it's watch ends like the rest of monitoring.
    func suspendGuide() {Release.guide?.model.suspend()}

    private func guideModel(needsMove:Bool) -> SetupGuideModel {
        if let model = Release.guide?.model {return model}
        // Approvals, automatic start and the login item go through the same
        // GeneralSettings as Settings > General and the always-on controller.
        let model = SetupGuideModel(needsMove:needsMove,general:always.settings)
        model.voiceReady = { VoiceFiles.installed() }
        model.copy = { [weak self] in self?.copyFormat(false) }
        model.test = { [weak self] in self?.playSample() }
        model.speak = { [weak self] text, automatic, output in self?.guideSpeak(text, automatic: automatic, on: output) }
        model.found = { [weak self] text in self?.always.tryItFound(text) }
        model.mayAutoPlay = { [weak self] in self?.always.guidePlaybackAllowed(automatic:true) ?? false }
        model.diagnose = { [weak self] in self?.tryItProblem() ?? .noOverlay }
        // The relaunch is a quit like any other: no update install starts on the way out (Neon 4 #5).
        model.relaunch = { if !needsMove {Updates.shared.model.quit()}; AppLocation.relaunch() }
        model.quit = { [weak self] in if needsMove {NSApp.terminate(nil)} else {self?.quit()} }
        model.move = { [weak model] in
            do {AppLocation.relaunch(try AppLocation.moveToApplications())}
            catch {model?.moveError = (error as? AppLocation.MoveError ?? .failed).message}
        }
        model.didComplete = { [weak self] in
            if SetupGuideModel.startsUpdates(SetupState.defaults,needsMove:needsMove) {Updates.shared.start()}
            self?.icon()
        }
        // Skip: Check for Updates works from now on, without a relaunch.
        model.didDismiss = { if SetupGuideModel.startsUpdates(SetupState.defaults,needsMove:needsMove) {Updates.shared.start()} }
        model.refreshVoice = { VoiceInstaller.shared.refresh() }
        model.cancelPlay = { [weak self] ticket in
            guard let self, self.speech.utterance?.id == ticket else {return}
            self.speech.stop()
        }
        // Try it watches through the live, foreground-only observer for one minute. While
        // it watches, the call guard listens too.
        let adapter = SetupObserverAdapter()
        adapter.activityChanged = { [weak self] on in self?.always.guideObserving(on) }
        model.observer = adapter
        let window = SetupGuideWindow(model:model,installer:.shared,display:display,coldStart:{
            Release.coldWarm || !Self.voiceCacheExists()
        })
        model.close = { [weak window] in
            window?.hide()
            // The guide held a waiting update and Update complete: both look again now (Neon 4 #5).
            guard !needsMove else {return}
            DispatchQueue.main.async {
                Updates.shared.model.reevaluate()
                Updates.shared.complete.showIfFree()
            }
        }
        Release.guide = window
        return model
    }

    /// Speech's per-request events for the guide's sample and Try it approvals.
    func guidePlayback(_ event:PlaybackEvent) {Release.guide?.model.playback(event)}

    /// A found Try it answer. Nothing plays while the Mac is locked or asleep. One that plays
    /// without a click goes through speak() as an automatic request, so the call guard keeps
    /// listening until it ends and every chunk rechecks the lock, the output's approval and
    /// the microphone (REV-04). The click on the button that names an output plays only on
    /// that output: AlwaysOn.tryItSpeak checks it, and speak() binds the request to it, so a
    /// route change in between plays nothing (FINAL-02). If monitoring is playing this very
    /// note, or already played it, the guide follows that playback instead of starting it
    /// again (INS-08), a playback that was already heard is reported as heard, and the note's
    /// history record is marked spoken once Try it's own playback is heard (FINAL-04).
    private func guideSpeak(_ text:String, automatic:Bool, on confirmed:String?) -> Int? {
        let started = always.tryItSpeak(text,automatic:automatic,on:confirmed) {
            if automatic {return self.speak(text,automatic:true,preview:true)}
            // An answer already playing, bound to that output and still on it, is followed: the
            // same note, however each observer's OCR read it (VERIFY-02).
            if let playing = self.speech.ticket(playing:text), let bound = self.speech.output,
               bound.uid == confirmed, self.speech.route.current(bound) {
                return playing
            }
            return self.speak(text,automatic:false,preview:true,on:confirmed)
        }
        guard let started else {return nil}
        if started.heard {
            let heard = Utterance(id:started.ticket,text:text,uuid:nil,automatic:automatic)
            DispatchQueue.main.async {Release.guide?.model.playback(.audible(heard))}
        }
        return started.ticket
    }

    func showSetupGuide(fromMenu:Bool) {
        let model = guideModel(needsMove:AppLocation.needsMove())
        guard let window = Release.guide else {return}
        if !window.isVisible {
            VoiceInstaller.shared.refresh()
            model.begin(fromMenu:fromMenu)
        }
        window.show()
    }

    /// Why Try it heard nothing. A running Skydive wins over the install check, so a
    /// copy outside the usual folders is never reported as missing.
    func tryItProblem() -> TryItProblem {
        guard CGPreflightScreenCaptureAccess() else {return .permission}
        guard let pid = Identity.sky() else {return SkydiveCompatibility.installed ? .notRunning : .notInstalled}
        return SkydiveCompatibility.windows(pid:pid).overlay > 0 ? .noMarker : .noOverlay
    }

    func diagnostics() -> Diagnostics {
        var d = Diagnostics()
        let pid = Identity.sky()
        d.skydiveVersion = SkydiveCompatibility.installedVersion(pid:pid)
        d.skydiveInstalled = SkydiveCompatibility.installed
        d.skydiveRunning = pid != nil
        d.skydiveVerified = pid.map {Identity.matches($0)} ?? false
        d.captureStatus = captureStatus
        d.overlayMatched = Release.successes.contains(captureStatus)
        d.permission = CGPreflightScreenCaptureAccess()
        d.mode = controls.automatic ? "automatic" : controls.enabled ? "manual" : "off"
        d.callDetection = always.callDetection
        d.voiceStatus = speech.status
        d.voiceFiles = VoiceFiles.files.filter {VoiceFiles.size(of:VoiceFiles.root.appendingPathComponent($0.path)) == $0.size}.count
        d.setupCompleted = SetupState.completed
        d.location = AppLocation.translocated(AppLocation.bundle) ? "a translocated copy"
            : AppLocation.readOnly(AppLocation.bundle) ? "a read-only volume" : "a writable folder"
        let updates = Updates.shared
        d.updatesChecks = updates.preferences.checksDaily
        d.updatesAutomatic = updates.preferences.installsAutomatically
        d.updatesStarted = updates.model.started
        d.updates = updates.model.diagnostics
        d.updateStatus = UpdateCopy.status(updates.model.state)
        let failures:Set<UpdateResult> = [.offline,.server,.feedRejected,.updateRejected,.diskFull,.notWritable,.installFailed,.failed]
        d.updateProblem = updates.model.lastInstallFailed || updates.model.blocker == .notWritable
            || (updates.model.phase == .idle && failures.contains(updates.model.lastCheck?.result ?? .noUpdate))
        return d
    }

    /// At most every four seconds while monitoring: a Skydive version other than the
    /// tested one whose visible windows keep failing the overlay allowlist raises a calm
    /// notice. Called from tick(), which runs only while monitoring a live Skydive (or
    /// while the voice is busy), so the check adds no timer and nothing runs while
    /// Skydive is closed.
    func compatibilityTick() {
        guard controls.enabled else {Release.watch = CompatibilityWatch();return}
        let t = now()
        guard t - Release.lastCompatibilityCheck >= 4 else {return}
        Release.lastCompatibilityCheck = t
        guard let pid = Identity.sky() else {Release.watch = CompatibilityWatch();return}
        let windows = SkydiveCompatibility.windows(pid:pid)
        let passed = windows.overlay > 0 && Release.successes.contains(captureStatus)
        let show = Release.watch.observe(version:SkydiveCompatibility.installedVersion(pid:pid),visible:windows.elevated,
                                         failing:!passed,dismissed:SetupState.defaults.string(forKey:SkydiveCompatibility.dismissedKey))
        // Opus F9: notes with regions that never parse on an untested version (not unmarked answers).
        let notes = Release.watch.observeNotes(version:SkydiveCompatibility.installedVersion(pid:pid),
                                               regions:captureStatus == "Waiting for a marked reply" && NoteLog.shared.last?.reason != .unmarked,
                                               parsed:captureStatus == "Marked reply detected",
                                               dismissed:SetupState.defaults.string(forKey:SkydiveCompatibility.dismissedKey))
        if (show || notes) && !Release.notice {Release.notice = true;icon()}
    }
}

// MARK: - Updates

extension Companion {
    static let updateRow = "update"

    /// The one-time move from 1.0.0 (U21, U22), before the updater starts and before Settings
    /// reads the switches. The 0.4 check decides first, so a 0.4 upgrade is never told about it
    /// here (it chooses in the Setup Guide, U23).
    func migrateUpdates() {
        _ = SetupGuideModel.upgrading(SetupState.defaults)
        if Updates.shared.model.store.migrate() {Updates.shared.model.migrated()}
        always.settings.reloadUpdates()
    }

    /// Update complete waits for the Setup Guide and any answer, then shows once (after launch).
    private func connectUpdateComplete() {
        let complete = Updates.shared.complete
        complete.connect(blocked:{ [weak self] in Release.guide?.onScreen() == true || (self?.speech.inUse ?? false) },
                         present:{ [weak self] focus in self?.showUpdateComplete(focus) },
                         watchWindows:{ on in
            if let observer = Release.completeObserver {NotificationCenter.default.removeObserver(observer)}
            Release.completeObserver = nil
            guard on else {return}
            // A closing window is still on screen while this runs: look again on the next turn.
            Release.completeObserver = NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:nil,queue:.main) { _ in
                DispatchQueue.main.async {Updates.shared.complete.showIfFree()}
            }
        })
        Updates.shared.completeWindow = {Release.updateComplete}
        // After launch finished, so a guide that opens at launch is on screen by then.
        DispatchQueue.main.async {complete.showIfFree()}
    }
    private func showUpdateComplete(_ focus:AfterUpdateFocus) {
        let updates = Updates.shared
        let window = UpdateCompleteWindow(version:Updates.runningVersion,page:updates.whatsNew.page,model:updates.model)
        window.closed = {updates.whatsNew.opened()}
        Release.updateComplete = window
        window.show(focus)
    }

    /// After an update relaunched the app: one quiet row, until opened once or 7 days pass.
    func addWhatsNewRow() {
        guard let version = Updates.shared.whatsNew.menuRow() else {return}
        row("What’s new in \(version)…",#selector(openWhatsNew))
    }
    @objc func openWhatsNew() {
        let whatsNew = Updates.shared.whatsNew
        guard let page = whatsNew.page else {return}
        whatsNew.opened()
        Updates.shared.complete.cancel()
        let window = Release.whatsNew ?? WhatsNewWindow(page:page)
        Release.whatsNew = window
        AppWindows.present(window)
    }

    /// The menu's update row, where Check for Updates… always was (3.4).
    func addUpdateRow() {
        let model = Updates.shared.model
        let state = model.state
        let title = UpdateCopy.menuTitle(state)
        let offered = state.phase.showsUpdate && !state.clickPending
        let row = row(title,#selector(checkForUpdates),enabled:model.actionable)
        row.representedObject = Self.updateRow
        if offered {
            row.attributedTitle = updateTitle(title)
            row.image = Self.updateImage(teal:true)
            row.toolTip = UpdateCopy.help(state)
            row.setAccessibilityHelp(UpdateCopy.accessibilityHint(state))
        }
    }
    /// The row's symbol: teal, or a plain template while the row is highlighted.
    static func updateImage(teal:Bool)->NSImage? {
        let image = NSImage(systemSymbolName:"arrow.down.circle.fill",accessibilityDescription:nil)
        return teal ? image?.withSymbolConfiguration(.init(paletteColors:[updateTeal])) : image
    }
    /// Ink.accent as an AppKit color: 0x075e57 in light, 0x72dfcd in dark.
    static let updateTeal = NSColor(name:nil) { appearance in
        appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
            ? NSColor(red:0x72/255,green:0xdf/255,blue:0xcd/255,alpha:1) : NSColor(red:0x07/255,green:0x5e/255,blue:0x57/255,alpha:1)
    }
    func updateTitle(_ title:String)->NSAttributedString {
        NSAttributedString(string:title,attributes:[.foregroundColor:Self.updateTeal,.font:NSFont.menuFont(ofSize:0)])
    }

    /// What the update gate reads from the app (3.3). The microphone and Skydive's overlay are
    /// read separately and only when needed (UpdateModel.gate).
    func connectUpdates() {
        let model = Updates.shared.model
        model.host.clock = { [weak self] in self?.always.clock() ?? now() }
        model.host.snapshot = { [weak self] click in self?.updateSnapshot() ?? SafeSnapshot(quitting:true) }
        model.host.microphone = {
            // Rehearsal builds only (build.sh defines REHEARSAL for scripts/rehearse-update.sh):
            // the rehearsal can switch the microphone check off for a leg once it saw the install
            // held for a real call on this Mac. Other builds do not contain this, and the bundle
            // check rejects a binary that does (S9).
            #if REHEARSAL
            if Updates.rehearsal && UserDefaults.standard.bool(forKey:"rehearsal.ignoreMicrophone") {return false}
            #endif
            return MicGuard.inUseNow()
        }
        model.host.overlay = { [weak self] in
            self?.always.updateOverlay(running:Release.skydive()) {OverlayProbe.visibility($0)} ?? (false,nil)
        }
        model.host.listenToMicrophone = { on in
            guard on else {Release.updateMic?.stop();Release.updateMic = nil;return false}
            let input = Release.updateMic ?? {
                let input = InputActivity()
                input.changed = {DispatchQueue.main.async {Updates.shared.model.reevaluate()}}
                Release.updateMic = input
                input.start()
                return input
            }()
            return input.state?.complete == true
        }
        model.host.watchWindows = { on in
            let center = NotificationCenter.default
            Release.updateObservers.forEach(center.removeObserver)
            Release.updateObservers = []
            Release.installerWatch = nil
            guard on else {return}
            // A closing window is still visible while this runs: look again on the next turn
            // (lead round 3).
            let later:@Sendable (Notification)->Void = { _ in
                DispatchQueue.main.async {MainActor.assumeIsolated {Updates.shared.model.reevaluate()}}
            }
            Release.updateObservers = [
                center.addObserver(forName:NSWindow.willCloseNotification,object:nil,queue:.main,using:later),
                center.addObserver(forName:NSWindow.didEndSheetNotification,object:nil,queue:.main,using:later),
                center.addObserver(forName:NSWindow.didMiniaturizeNotification,object:nil,queue:.main,using:later),
            ]
            // The voice files' work starting or ending, never each progress step (S2).
            Release.installerWatch = VoiceInstaller.shared.busyChanges.sink { _ in
                DispatchQueue.main.async {Updates.shared.model.reevaluate()}
            }
        }
        model.host.changed = { [weak self] in self?.icon() }
        // Escape, a new shortcut or Settings losing focus ends a recording: nothing else may happen
        // on this Mac for a while, so a click that waited for it looks again now.
        Release.recordingWatch = RecordingWatch(keys) {Updates.shared.model.reevaluate()}
        always.settings.updatesChanged = {Updates.shared.model.automaticChanged()}
        if Updates.rehearsal {
            Updates.shared.rehearsalCommands = [
                "openSettings": { [weak self] in self?.openPreferences() },
                "closeWindows": { for window in NSApp.windows where window.styleMask.contains(.titled) && window.isVisible {window.close()} },
                "click": {Updates.shared.check()},
                "recheck": {Updates.shared.model.reevaluate()},
            ]
        }
    }

    func updateSnapshot()->SafeSnapshot {
        var s = SafeSnapshot()
        s.read(speech)
        s.setupGuide = Release.guide?.onScreen() ?? false
        s.modal = NSApp.modalWindow != nil
        for window in NSApp.windows {
            if window.attachedSheet != nil {s.sheet = true}
            guard window.styleMask.contains(.titled), window.isVisible || window.isMiniaturized, !(window is VoicePanel) else {continue}
            s.windows.append(window is PreferencesWindow ? .settings : Updates.isSparkle(window) ? .sparkle : .other)
        }
        s.recording = keys.recording != nil
        s.menu = tracking
        let installer = VoiceInstaller.shared
        s.voiceFiles = installer.working || installer.checking || installer.importing || Release.removing
        let bundle = Bundle.main.bundleURL
        let manager = FileManager.default
        s.writable = manager.isWritableFile(atPath:bundle.path) && manager.isWritableFile(atPath:bundle.deletingLastPathComponent().path)
        // Per Skydive process, monitoring on or off: a new one starts its quiet minutes now (F4).
        always.updateSkydive(&s,running:Release.skydive())
        return s
    }
}

/// `SkydiveVoice --login-status | --login-register | --login-unregister`, in update-rehearsal
/// builds only (Info.plist SVUpdateRehearsal): changes and prints this copy's Open at login
/// state (enabled, requiresApproval, notRegistered, notFound) and exits, so the rehearsal can
/// prove an enabled login item survives an update and remove it afterwards. The rehearsal
/// copies have their own bundle identifier. Release builds exit 64.
func rehearsalLogin(_ arguments:[String]) -> Int32 {
    guard Bundle.main.object(forInfoDictionaryKey:"SVUpdateRehearsal") as? Bool == true else {return 64}
    if arguments.contains("--login-register") {
        do {try SMAppService.mainApp.register()} catch {print("error");return 1}
    }
    if arguments.contains("--login-unregister") {try? SMAppService.mainApp.unregister()}
    switch SMAppService.mainApp.status {
    case .enabled: print("enabled")
    case .requiresApproval: print("requiresApproval")
    case .notRegistered: print("notRegistered")
    default: print("notFound")
    }
    return 0
}

/// `SkydiveVoice --rehearsal-seed-history`, in update-rehearsal builds only: writes three small
/// answers to this copy's own history (the rehearsal's folder) and exits, so the rehearsal can
/// prove History survives an update. Release builds exit 64.
func rehearsalSeedHistory() -> Int32 {
    guard Updates.rehearsal else {return 64}
    let archive = HistoryArchive()
    for (i,text) in ["The sky is blue.","Two plus two is four.","Caf\u{E9} au lait has milk in it."].enumerated() {
        _ = archive.record(text,topic:"Rehearsal \(i + 1)",at:Date().addingTimeInterval(Double(i)),skydive:nil)
    }
    archive.flush()
    archive.shutdown()
    return archive.failed ? 1 : 0
}

/// `SkydiveVoice --smoke-test`: no window, no permission prompt. Proves the bundle
/// loads Sparkle from its own Frameworks folder and that the embedded worker passes
/// the same-team signature check and answers hello. Used by scripts/release.sh.
func releaseSmokeTest() -> Int32 {
    let sparkle = URL(fileURLWithPath:Updates.frameworkPath).resolvingSymlinksInPath().path
    let frameworks = Bundle.main.bundleURL.resolvingSymlinksInPath().appendingPathComponent("Contents/Frameworks").path
    guard sparkle.hasPrefix(frameworks + "/") else {
        print("FAIL Sparkle loaded from \(sparkle), not from the app bundle")
        return 1
    }
    guard let team = WorkerIdentity.ownTeam else {print("FAIL app has no team identifier");return 1}
    let worker = Kokoro()
    defer {worker.close()}
    do {try worker.start()} catch {print("FAIL worker:",error);return 1}
    print("PASS Sparkle from the bundle, worker signed by team \(team) and speaking protocol \(WorkerProtocol.maxVersion)")
    return 0
}
#endif

/// The quit Apple event macOS sends for a logout, restart or shutdown names its reason
/// (kAEQuitReason, AERegistry.h). Such a quit is never cancelled by an update, also when it
/// reaches applicationShouldTerminate before NSWorkspace's power-off notice (Neon 5 #1).
enum SystemQuit {
    static let reasons: Set<OSType> = [OSType(kAEQuitAll), OSType(kAEShutDown), OSType(kAERestart), OSType(kAEReallyLogOut),
                                       OSType(kAELogOut), OSType(kAEShowRestartDialog), OSType(kAEShowShutdownDialog)]
    static func current() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass), event.eventID == AEEventID(kAEQuitApplication) else { return false }
        let keyword = AEKeyword(kAEQuitReason)
        guard let reason = event.attributeDescriptor(forKeyword: keyword) ?? event.paramDescriptor(forKeyword: keyword) else { return false }
        return reasons.contains(reason.enumCodeValue) || reasons.contains(reason.typeCodeValue)
    }
}
