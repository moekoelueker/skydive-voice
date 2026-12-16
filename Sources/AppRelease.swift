import AppKit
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
        // stops and Sparkle can finish an update that waits for the app to quit.
        signal(SIGTERM,SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal:SIGTERM,queue:.main)
        terminate.setEventHandler {NSApp.terminate(nil)}
        terminate.resume()
        Release.terminate = terminate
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
        model.relaunch = { AppLocation.relaunch() }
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
        model.close = { [weak window] in window?.hide() }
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
        d.voiceStatus = speech.status
        d.voiceFiles = VoiceFiles.files.filter {VoiceFiles.size(of:VoiceFiles.root.appendingPathComponent($0.path)) == $0.size}.count
        d.setupCompleted = SetupState.completed
        d.location = AppLocation.translocated(AppLocation.bundle) ? "a translocated copy"
            : AppLocation.readOnly(AppLocation.bundle) ? "a read-only volume" : "a writable folder"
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
        if show && !Release.notice {Release.notice = true;icon()}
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
