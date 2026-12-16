import AppKit
import Carbon
import CoreAudio

@MainActor
final class Companion: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
    let menu = NSMenu()
    var controls = Controls()
    var gate = ReplyGate()
    let speech = Speech()
    var captureStatus = "Monitoring off"
    var message = ""
    let prefs = Preferences()
    let keys = Shortcuts()
    let display = Display()
    lazy var panel = VoicePanel()
    lazy var preferences = PreferencesWindow(prefs,display,keys)
    // Always on, history and the call guard. App-only glue: CompanionAlwaysOn.swift.
    let always = AlwaysOn()

    func setupUI() {
        prefs.appearance.apply()
        prefs.themeChanged = { appearance in appearance.apply() }
        display.permission = { [weak self] in self?.settings() }
        display.disable = { [weak self] in self?.turnOff() }
        // Settings' buttons carry the output and app they named (INS-02).
        always.connect(display)
        display.retry = { [weak self] in self?.retry() }
        keys.perform = { [weak self] action in self?.performAction(action) }
        keys.install()
        display.action = keys.perform
        display.preview = { [weak self] in self?.testVoice() }
        display.auto = { [weak self] in self?.autoMode() }
        display.copy = { [weak self] compact in self?.copyFormat(compact) }
        prefs.changed = { [weak self] in
            guard let self else {return}
            self.speech.rate = Float(self.prefs.speed)
            self.refreshPlayback()
        }
        speech.changed = { [weak self] in self?.refreshPlayback() }
        // Per-request events: history's spoken flag, the call guard and the Setup
        // Guide's approvals all key on the request's ticket, never on its text.
        speech.events = { [weak self] event in
            self?.always.playback(event)
            self?.guidePlayback(event) // Release: Setup Guide sample and Try it (AppRelease.swift)
        }
        speech.rate = Float(prefs.speed)
    }
    func refreshPlayback() {
        if speech.inUse {lifetime.activity()}
        if speech.status == "Kokoro ready" || speech.status == "Speaking" {voiceWarmed()} // Release: first-time label
        manageTimer()
        display.text = speech.answer ?? ""
        display.paused = speech.paused
        display.buffered = speech.buffered
        display.progress = speech.progress
        display.status = speech.status
        panel.update(prefs,display,speech)
        icon()
    }
    @objc func togglePause() {speech.togglePause()}
    @objc func openPreferences() {preferences.show()}
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        if moveGate {openSetupGuide()} else {openPreferences()}
        return true
    }
    /// Running from the disk image or a translocated copy (R47, REV-15): nothing but the
    /// move step and Quit, before any normal service (monitoring, history, login item,
    /// updates, voice warm-up) is set up.
    private(set) var moveGate = false
    func performAction(_ action:VoiceAction) {
        switch action {
        case .pause: togglePause()
        case .stop: stop()
        case .back: speech.skip(-prefs.skip)
        case .forward: speech.skip(prefs.skip)
        case .slower: prefs.adjust(-0.1)
        case .faster: prefs.adjust(0.1)
        case .replay: replay()
        case .settings: openPreferences()
        }
    }
    func shortcut(_ action:VoiceAction)->String {keys.keys[action.id].map {"      "+$0.name} ?? ""}

    var pid: pid_t?
    var approvedOutput: AudioDeviceID = 0
    var scan: Task<Void,Never>?
    var generation = 0
    var source = OverlaySource()
    var scanStarted = 0.0
    var tracking = false
    var ticks: Timer?
    var lifetime = WorkerLifetime()
    var lateReply = false
    private var lastIconState = -1
    private var lastTip = ""

    func manageTimer() {
        // Capture ticks only for a verified Skydive with a visible overlay.
        if (controls.enabled && always.scanning) || speech.hasWorker || speech.playing {
            guard ticks == nil else {return}
            let timer = Timer(timeInterval:0.5,target:self,selector:#selector(tick),userInfo:nil,repeats:true)
            timer.tolerance = 0.05
            RunLoop.main.add(timer,forMode:.common)
            ticks = timer
        } else {
            ticks?.invalidate()
            ticks = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        item.menu = menu
        if AppLocation.needsMove() {
            moveGate = true
            item.button?.image = VoiceIcon.outline
            item.button?.toolTip = "Skydive Voice · Move to Applications"
            openSetupGuide() // Release: the guide's move step (AppRelease.swift)
            return
        }
        setupUI()
        speech.onFailure = { [weak self] in self?.controls.failed(at:now()) }
        let center = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.willSleepNotification,NSWorkspace.screensDidSleepNotification,NSWorkspace.sessionDidResignActiveNotification] {
            center.addObserver(self,selector:#selector(suspend),name:n,object:nil)
        }
        for n in ["com.apple.screenIsLocked","com.apple.screensaver.didstart"] {
            DistributedNotificationCenter.default().addObserver(self,selector:#selector(suspend),name:Notification.Name(n),object:nil)
        }
        center.addObserver(self,selector:#selector(terminated(_:)),name:NSWorkspace.didTerminateApplicationNotification,object:nil)
        var address = defaultOutput
        let result = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),&address,.main) { [weak self] _,_ in
            DispatchQueue.main.async { self?.routeChanged() }
        }
        if result != noErr { message = "Output check unavailable. Manual only" }
        routeObserverOK = result == noErr
        installAlwaysOn()
        icon()
        let guided = startRelease() // Release: updates, voice files, first-run Setup Guide (AppRelease.swift)
        if CommandLine.arguments.contains("--settings") {
            openPreferences()
        } else if !guided && !UserDefaults.standard.bool(forKey:"welcomed") {
            UserDefaults.standard.set(true,forKey:"welcomed")
            DispatchQueue.main.async { self.item.button?.performClick(nil) }
        }
    }

    var routeObserverOK = false
    func icon() {
        let mode:ReplyMode = controls.automatic ? .automatic : controls.enabled ? .manual : .off
        var state = ServiceState(mode:mode,detail:captureStatus)
        if captureStatus == CaptureIssue.denied.rawValue {
            state.failure = .permission
        } else if speech.status == "Check your audio output" || message == "Check your audio output" {
            state.failure = .output
            state.failedAutomaticStart = message == "Check your audio output" && !controls.automatic
        } else if !controls.canStart(at:now()) || VoiceIssue.allFailures.contains(speech.status) {
            state.failure = .voice
            state.detail = controls.canStart(at:now()) ? speech.status : "Too many voice errors. Retry when ready."
        } else if message == "Frequent replies. Auto paused" || message == "Output changed. Manual playback only" {
            state.detail = message
        }
        if lateReply && controls.automatic && state.failure == nil && !gate.recent.isEmpty {
            state.detail = "Delayed reply. Choose Replay last answer in the menu."
        }
        always.annotate(&state)
        if display.service != state {display.service = state}
        let value = speech.paused ? 3 : speech.playing ? 2 : controls.automatic ? 1 : 0
        if lastIconState != value {
            lastIconState = value
            if speech.paused || speech.playing {
                item.button?.image = NSImage(systemSymbolName:speech.paused ? "pause.circle.fill" : "speaker.wave.3.fill",accessibilityDescription:"Skydive Voice")
            } else {
                item.button?.image = controls.automatic ? VoiceIcon.filled : VoiceIcon.outline
            }
        }
        let tip = "Skydive Voice · \(captureStatus) · \(speech.status)"
        if lastTip != tip {item.button?.toolTip = tip;lastTip = tip}
    }
    @discardableResult
    func row(_ title:String,_ action: Selector? = nil, enabled: Bool = true) -> NSMenuItem {
        let r = menu.addItem(withTitle:title,action:action,keyEquivalent:"")
        r.target = self
        r.isEnabled = action != nil && enabled
        return r
    }
    func menuWillOpen(_ menu:NSMenu) { tracking = true }
    func menuDidClose(_ menu:NSMenu) { tracking = false }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.autoenablesItems = false
        menu.removeAllItems()
        if moveGate {
            row("Skydive Voice needs to move to Applications")
            row("Move to Applications…",#selector(openSetupGuide))
            menu.addItem(.separator())
            row("Quit Skydive Voice",#selector(quit))
            return
        }
        let header = row("Skydive Voice")
        let image = NSApp.applicationIconImage.copy() as? NSImage
        image?.size = NSSize(width:22,height:22)
        header.image = image
        row(captureStatus)
        row(speech.status)
        if lateReply && controls.automatic && !gate.recent.isEmpty {row("Delayed reply. Replay last answer to listen.")}
        else if let mic = always.micMessage, controls.enabled {row(mic)}
        else if !message.isEmpty {row(message)}
        alwaysOnRows()
        addReleaseStatusRows() // Skydive notice; Finish Setup… while setup is not complete (AppRelease.swift)
        // Playback
        menu.addItem(.separator())
        if !keys.problem.isEmpty {row(keys.problem)}
        row((speech.paused ? "Resume" : "Pause") + shortcut(.pause),#selector(togglePause),enabled:speech.playing)
        row("Stop speaking" + shortcut(.stop),#selector(stop),enabled:speech.playing)
        row("Replay last answer" + shortcut(.replay),#selector(replay),enabled:!gate.recent.isEmpty)
        if !gate.recent.isEmpty {
            let history = NSMenu(title:"Recent answers")
            history.autoenablesItems = false
            for (text,time) in gate.recent {
                let r = history.addItem(withTitle:String(text.prefix(58))+(text.count > 58 ? "…" : ""),action:#selector(recall(_:)),keyEquivalent:"")
                r.representedObject = time
                r.target = self
            }
            let h = row("Recent answers")
            h.isEnabled = true
            h.submenu = history
            row("Clear recent answers",#selector(clear))
        }
        // Monitoring
        menu.addItem(.separator())
        row(controls.automatic ? "Switch to manual playback" : "Start automatic replies…",#selector(autoMode),enabled:routeObserverOK)
        if !controls.enabled {row("Start in manual mode",#selector(manual))}
        else {row("Turn off and clear recent answers",#selector(turnOff))}
        row("Test Kokoro voice",#selector(testVoice))
        if !controls.canStart(at:now()) || speech.status.contains("Retry") || speech.status.contains("Install") || speech.status.contains("verify") {
            row("Retry voice",#selector(retry))
        }
        // Windows
        menu.addItem(.separator())
        row("History…",#selector(openHistory)).image = NSImage(systemSymbolName:"clock.arrow.circlepath",accessibilityDescription:nil)
        row("Settings…" + shortcut(.settings),#selector(openPreferences)).image = NSImage(systemSymbolName:"gearshape",accessibilityDescription:nil)
        // Setup and help
        menu.addItem(.separator())
        if SetupState.completed {row("Setup Guide…",#selector(openSetupGuide))}
        row("Not hearing replies?",#selector(openHelp))
        row("Copy Skydive instructions",#selector(copyInstructions))
        if captureStatus == CaptureIssue.denied.rawValue || !CGPreflightScreenCaptureAccess() { row("Screen Recording settings…",#selector(settings)) }
        row("Check for Updates…",#selector(checkForUpdates),enabled:Updates.shared.canCheck)
        menu.addItem(.separator())
        row("Quit Skydive Voice",#selector(quit))
    }
    @objc func copyInstructions() {copyFormat(false)}
    func copyFormat(_ compact:Bool) {
        let format = instructionText(compact:compact)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(format,forType:.string)
        message = "Copied. Paste in Skydive custom instructions"
    }
    @objc func settings() {NSWorkspace.shared.open(Links.screenRecording)}
    @objc func autoMode() {
        if controls.automatic {always.userChoseManual();begin(auto:false,device:0);return}
        // The alert names the output and, for speakers and unidentified outputs, says who may hear (R35, INS-01).
        let info = OutputInfo.current()
        let alert = NSAlert()
        alert.messageText = info?.promptTitle ?? "Speak new answers on this output?"
        alert.informativeText = (info.map {$0.promptDetail + " "} ?? "")
            + "Use headphones so Skydive doesn’t hear its own replies. Changing outputs pauses automatic speech. Only marked answers are read."
        alert.addButton(withTitle:"Start automatic replies")
        alert.addButton(withTitle:"Cancel")
        NSApp.activate()
        let device = outputDevice()
        guard alert.runModal() == .alertFirstButtonReturn else {return}
        guard routeObserverOK, device != 0, device == outputDevice(), let info, OutputInfo.current()?.uid == info.uid else {
            message = "Check your audio output";icon();return
        }
        begin(auto:true,device:device)
        // Approve only once monitoring really started (Screen Recording granted, not
        // running from the disk image), and only the output the alert named.
        guard controls.enabled && controls.automatic else {return}
        always.userStartedAutomatic(on:info)
    }
    @objc func manual() { always.userChoseManual();begin(auto:false,device:0) }
    // prompt is false for anything not started by a click: background events
    // never request Screen Recording.
    func begin(auto:Bool,device:AudioDeviceID,prompt:Bool = true,watching:Bool = false) {
        if releaseBlocksStart() {return} // Release: never ask for Screen Recording before moving to Applications
        guard CGPreflightScreenCaptureAccess() else {
            disable()
            captureStatus = CaptureIssue.denied.rawValue
            if prompt {_ = CGRequestScreenCaptureAccess()}
            icon()
            return
        }
        interrupt(reset:true)
        gate.arm()
        controls.enabled = true
        controls.automatic = auto
        approvedOutput = device
        message = auto ? "Automatic replies on" : "Manual playback only"
        captureStatus = "Looking for Skydive"
        lifetime = WorkerLifetime()
        always.monitoringChanged(true,watching:watching)
        manageTimer()
        tick()
        icon()
    }
    @objc func testVoice() { playSample() }
    /// The Setup Guide's sample and Test Kokoro voice. Returns the request's ticket.
    @discardableResult
    func playSample()->Int? { speak("The sky is blue. Your local voice is ready.",automatic:false,preview:true) }
    @objc func retry() {
        if guideIfVoiceMissing() {return} // Release: missing voice files open the Setup Guide
        controls.retry()
        lifetime = WorkerLifetime()
        message = ""
        speech.stop(unload:true)
        speech.warm()
    }
    @objc func replay() {
        gate.expire(at:now())
        if let (text,time) = gate.recent.first {speak(text,automatic:false,entry:always.entry(forRecent:time))}
    }
    @objc func recall(_ sender:NSMenuItem) {
        gate.expire(at:now())
        if let time = sender.representedObject as? Double, let match = gate.recent.first(where:{$0.1 == time}) {
            speak(match.0,automatic:false,entry:always.entry(forRecent:time))
        }
    }
    @objc func clear() {
        interrupt(reset:false)
        gate.clearHistory()
        menu.cancelTracking()
        menu.removeAllItems()
    }
    func forget() {
        gate.reset(clear:true)
        if tracking {menu.cancelTracking()}
        menu.removeAllItems()
    }
    func interrupt(reset:Bool) {
        lateReply = false
        controls.stop()
        generation &+= 1
        scan?.cancel()
        source = OverlaySource()
        lifetime.uncertain()
        if reset {gate.reset()}
        speech.stop()
        icon()
    }
    @objc func stop() {
        interrupt(reset:true)
        if !speech.hasWorker {lifetime = WorkerLifetime()}
    }
    @objc func disable() {
        controls.disable()
        interrupt(reset:true)
        speech.stop(unload:true)
        lifetime = WorkerLifetime()
        forget()
        pid = nil
        message = ""
        captureStatus = "Monitoring off"
        always.monitoringChanged(false)
        manageTimer()
        icon()
    }
    @objc func quit() {NSApp.terminate(nil)}
    // Monitoring stops first, so nothing new is recorded; then queued history work (a Clear
    // all, the last answer, an edit) finishes and the database closes before the app exits.
    func applicationWillTerminate(_ notification: Notification) {
        guard !moveGate else {return}
        disable()
        always.prepareForTermination()
    }
    @objc func suspend() {suspendForLock()}
    @objc func terminated(_ n:Notification) {
        guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              a.bundleIdentifier == Identity.skyID, a.processIdentifier == pid else {return}
        lostSession()
    }
    func lostSession() {
        interrupt(reset:true)
        speech.stop(unload:true)
        lifetime = WorkerLifetime()
        forget()
        pid = nil
        captureStatus = CaptureIssue.missing.rawValue
        icon()
    }
    func routeChanged() {
        if controls.automatic || speech.playing {
            controls.routeChange()
            interrupt(reset:true)
            message = "Output changed. Manual playback only"
        }
        // An open menu shows the old output's question: close it so a click can never
        // approve an output it did not name.
        if tracking {menu.cancelTracking()}
        // Continues automatic speech only on an approved output (A -> B -> A resumes).
        always.outputChanged()
        icon()
    }
    /// Returns the playback ticket (Speech.start), or nil when nothing started. Every request is
    /// bound to the output that is the default now, identified by its UID (VERIFY-01): the player
    /// renders only to that device, and every later check requires it to still be the default
    /// output with that UID. `required`: the output UID a click named (Try it's button); the
    /// request plays only if the output it is bound to is that one (FINAL-02).
    @discardableResult
    func speak(_ text:String, automatic:Bool, preview:Bool = false,observed:Double? = nil,entry:UUID? = nil,on required:String? = nil)->Int? {
        guard preview || (controls.enabled && CGPreflightScreenCaptureAccess() && pid != nil && Identity.sky() == pid) else {return nil}
        let device = speech.route.defaultDevice()
        let target = speech.route.target(device,required:required)
        if required != nil && target == nil {return nil}
        if automatic && speech.paused {return nil}
        // The same answer already playing (the Setup Guide's Try it and monitoring can
        // both see it, each through its own OCR): never start it a second time (VERIFY-02).
        if automatic, let playing = speech.ticket(playing:text) {return playing}
        // Monitoring's automatic replies are bound to the output they started on. The
        // guide's automatic Try it answer (preview) is bound to `device` below instead.
        if automatic && !preview && (approvedOutput != device || device == 0) {routeChanged();return nil}
        if automatic && (device == 0 || !always.automaticAllowed()) {icon();return nil}
        guard controls.canStart(at:now()) else {message = "Retry voice to resume";return nil}
        // No output to bind the request to: nothing plays.
        guard let target else {speech.refuseOutput();return nil}
        if message == "Check your audio output" {message = ""}
        lateReply = false
        controls.stop()
        let ticket = controls.epoch
        // Monitoring's automatic replies expire if they start too late; the guide's do not.
        let start = automatic && !preview ? (observed ?? now()) : nil
        return speech.start(text,uuid:entry,automatic:automatic,on:target) { [weak self] first in
            guard let self,self.controls.epoch == ticket,
                  !automatic || self.always.automaticAllowed(),
                  preview || (self.controls.enabled && CGPreflightScreenCaptureAccess() && self.pid != nil && self.pid == Identity.sky()) else {return false}
            if !self.controls.valid(ticket,since:first ? start : nil,at:now()) {
                if first && automatic && self.controls.automatic {self.lateReply = true}
                return false
            }
            return true
        }
    }

    @objc func tick() {
        speech.expire(at:now())
        // A request is bound to its own output and no longer follows the default (VERIFY-01): the
        // route listener stops it at once when the default moves; this catches a missed notice.
        if speech.playing, let bound = speech.output, !speech.route.current(bound) {routeChanged()}
        if lifetime.update(at:now(),automatic:controls.automatic,loaded:speech.hasWorker,inUse:speech.inUse) == .unload {
            speech.stop(unload:true)
        }
        let count = gate.recent.count
        gate.expire(at:now())
        if gate.recent.count != count {menu.cancelTracking();menu.removeAllItems()}
        compatibilityTick() // Release: Skydive compatibility notice, throttled (AppRelease.swift)
        guard controls.enabled else {return}
        guard CGPreflightScreenCaptureAccess() else {
            disable()
            captureStatus = CaptureIssue.denied.rawValue
            icon()
            return
        }
        if controls.automatic && approvedOutput != outputDevice() {routeChanged()}
        let current = Identity.sky()
        if pid != nil && current != pid {lostSession()}
        guard let current else {captureStatus = CaptureIssue.missing.rawValue;manageTimer();icon();return}
        pid = current
        // Overlay hidden: only the metadata probe runs. No capture, no timer.
        guard always.scanning else {
            scan?.cancel()
            scan = nil
            captureStatus = always.process == nil ? "Cannot verify Skydive" : CaptureIssue.noWindow.rawValue
            manageTimer()
            icon()
            return
        }
        if scan != nil && now()-scanStarted > 6 {
            captureStatus = "Waiting for macOS recognition"
            icon()
        }
        if scan == nil { startScan(current) }
    }

    func startScan(_ current:pid_t) {
        let id = generation
        scanStarted = now()
        scan = Task { @MainActor [weak self] in
            guard let self else {return}
            defer {self.scan = nil}
            let began = now()
            var interval = 0.4
            do {
                let frame = try await self.source.scan(pid:current,requireRecognition:self.gate.needsRecognition)
                guard !Task.isCancelled, self.generation == id, self.controls.enabled, self.pid == current,
                      Identity.sky() == current, CGPreflightScreenCaptureAccess() else {return}
                // First verified overlay while watching: arm from a silent baseline and rescan.
                if self.always.overlayVerified() {
                    DispatchQueue.main.async { [weak self] in self?.tick() }
                    return
                }
                if self.lifetime.overlay(at:now(),auto:self.controls.automatic) == .warm && self.controls.canStart(at:now()) {
                    self.speech.warm()
                }
                if now()-began > 2 {self.gate.reset()}
                let last = self.gate.recent.first?.1
                let text = self.gate.read(frame,at:now())
                // What this read proves is on screen, for notes shared with Try it (FINAL-03).
                self.always.overlayObserved(self.gate.shown,at:began)
                let entry = self.recordAccepted(frame,newRecent:self.gate.recent.first?.1 != last,spoken:text)
                if self.gate.recent.first?.1 != last {
                    self.lateReply = false
                    if self.menu.items.contains(where:{$0.submenu != nil}) {
                        self.menu.cancelTracking()
                        self.menu.removeAllItems()
                    }
                }
                interval = ScanCadence.interval(candidate:self.gate.needsConfirmation,regions:frame.regionCount,unchanged:frame.unchanged)
                if !frame.unchanged { self.captureStatus = frame.replies.isEmpty
                    ? (frame.regionCount == 0 ? "Watching Skydive" : "Waiting for a marked reply")
                    : "Marked reply detected" }
                if let text, self.controls.automatic, !self.speech.paused {
                    if !self.always.automaticAllowed() {
                        // Recorded and in Recent answers, but not spoken (call, output or suspension).
                    } else if self.controls.allowAuto(at:now()) {
                        self.panel.preferredScreen = OverlayProbe.screen(for:frame.origins[text] ?? Set(frame.ids))
                        // Try it may already be playing, or have played, this very note (INS-08).
                        _ = self.always.speakShared(text,record:entry,from:.monitoring) {
                            self.speak(text,automatic:true,observed:began,entry:entry)
                        }
                    } else {
                        self.speech.stop()
                        self.message = "Frequent replies. Auto paused"
                        self.always.echoPaused()
                    }
                }
            } catch {
                guard !Task.isCancelled, self.generation == id else {return}
                self.source = OverlaySource()
                if error as? CaptureIssue == .noWindow {
                    let t = now()
                    self.lifetime.noWindow(at:t)
                    self.gate.overlayGone(at:t)
                    self.always.overlayObserved(self.gate.shown,at:began)
                    self.always.overlayAbsent()
                } else {
                    self.lifetime.uncertain()
                    self.gate.reset()
                }
                if CaptureIssue.permissionLost(error) || !CGPreflightScreenCaptureAccess() {
                    self.disable()
                    self.captureStatus = CaptureIssue.denied.rawValue
                    self.icon()
                    return
                }
                self.captureStatus = (error as? CaptureIssue)?.rawValue ?? CaptureIssue.failed.rawValue
                interval = error as? CaptureIssue == .noWindow ? 0.4 : 1.0
            }
            self.icon()
            let delay = ScanCadence.delay(interval,elapsed:now()-began)
            try? await Task.sleep(for:.seconds(delay))
            if !Task.isCancelled && self.generation == id && self.controls.enabled {
                self.scan = nil
                DispatchQueue.main.async { [weak self] in self?.tick() }
            }
        }
    }
}

if CommandLine.arguments.contains("--smoke-test") {exit(releaseSmokeTest())} // Release: scripts/release.sh
if CommandLine.arguments.contains(where:{["--login-status","--login-register","--login-unregister"].contains($0)}) {
    exit(rehearsalLogin(CommandLine.arguments)) // Rehearsal builds only: scripts/rehearse-update.sh
}
let app = NSApplication.shared
if SingleInstance.yieldToRunningCopy() {exit(0)}
app.setActivationPolicy(.accessory)
let companion = MainActor.assumeIsolated { Companion() }
app.delegate = companion
app.run()
