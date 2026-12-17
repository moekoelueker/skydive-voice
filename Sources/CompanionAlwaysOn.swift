#if !TESTING
import AppKit

// App-only glue between the menu bar delegate (main.swift) and AlwaysOn.
// The test harness compiles every source except main.swift with -DTESTING,
// so this file is left out there; AlwaysOn itself is tested with fake hosts.
extension Companion {
    func installAlwaysOn() {
        always.host = AlwaysOn.Host(
            monitoring: { [unowned self] in (self.controls.enabled,self.controls.automatic) },
            watch: { [unowned self] in self.watchForSkydive() },
            start: { [unowned self] automatic in self.armLive(automatic) },
            stop: { [unowned self] in self.disable() },
            setAutomatic: { [unowned self] on in self.setAutomatic(on) },
            manual: { [unowned self] reason in
                if self.controls.automatic {self.controls.routeChange()}
                self.message = reason
                self.icon()
            },
            stopAutomaticSpeech: { [unowned self] in
                self.speech.stop()
                self.icon()
            },
            tick: { [unowned self] in self.tick() },
            refresh: { [unowned self] in self.icon() },
            // User-initiated, local: works after a restart and without Skydive. Goes
            // through the normal playback controller (cancels current speech, current
            // speed, output check while playing, stops on lock).
            replay: { [unowned self] text,uuid in
                self.panel.preferredScreen = nil
                self.speak(text,automatic:false,preview:true,entry:uuid)
            },
            note: { [unowned self] note in self.showNote(note) },
            playRecent: { [unowned self] time in self.playRecent(time) },
            forgotten: { [unowned self] times,stop in self.forgotten(times,stop:stop) })
        display.noteAction = { [weak self] action in self?.noteAction(action) }
        display.dismissNote = { [weak self] in self?.showNote(nil) }
        always.settings.openHistory = { [weak self] in self?.openHistory() }
        // Coalesced, loaded off the main thread (HistoryModel.scheduleReload).
        // Standby: the worker's verified-absence clock keeps running on the metadata probe,
        // and the capture loop resumes from the current baseline when the overlay returns.
        always.absenceVerified = { [weak self] t in self?.lifetime.noWindow(at:t,within:AlwaysOn.probeContinuity) }
        always.leftStandby = { [weak self] in
            self?.gate.resumeFromStandby(at:now())
            self?.manageTimer()
        }
        always.historyUpdated = { [weak self] in
            guard let window = self?.always.window, window.isOpen else {return}
            window.model.scheduleReload()
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification,NSWorkspace.screensDidWakeNotification,NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self,selector:#selector(systemResumed),name:name,object:nil)
        }
        for name in ["com.apple.screenIsUnlocked","com.apple.screensaver.didstop"] {
            DistributedNotificationCenter.default().addObserver(self,selector:#selector(systemResumed),name:Notification.Name(name),object:nil)
        }
        NotificationCenter.default.addObserver(self,selector:#selector(screensChanged),name:NSApplication.didChangeScreenParametersNotification,object:nil)
        NotificationCenter.default.addObserver(self,selector:#selector(defaultsChanged),name:UserDefaults.didChangeNotification,object:nil)
        always.install()
        always.settings.registerOnFirstLaunch()
    }

    // Skydive runs, overlay not yet seen: silent watch with the metadata probe.
    func watchForSkydive() {
        begin(auto:false,device:0,prompt:false,watching:true)
        message = ""
        captureStatus = CaptureIssue.noWindow.rawValue
        icon()
    }
    // Overlay verified (or restore after unlock): live, from a silent baseline.
    func armLive(_ automatic:Bool) {
        let device = outputDevice()
        let auto = automatic && routeObserverOK && device != 0
        let fresh = always.overlayNew
        begin(auto:auto,device:auto ? device : 0,prompt:false)
        // The overlay newly appeared while watching: its first answer is new (Opus F2).
        if fresh {gate.armFresh(at:now())}
        message = auto ? "Automatic replies on" : ""
        icon()
    }
    func setAutomatic(_ on:Bool) {
        guard controls.enabled else {return}
        if on {
            let device = outputDevice()
            // The output cannot be read or followed: say so instead of a click doing nothing
            // (Neon core 9).
            guard routeObserverOK, device != 0 else {
                message = "Can’t read the audio output. Manual playback only"
                icon()
                return
            }
            controls.automatic = true
            approvedOutput = device
            message = "Automatic replies on"
        } else if controls.automatic {
            controls.routeChange()
            message = "Output changed. Manual playback only"
        }
        icon()
    }
    @objc func turnOff() {
        always.userTurnedOff()
        disable()
    }

    // Lock, sleep, screensaver, session switch. Monitoring stops and Recent
    // answers are cleared, but the dedupe digests stay, so a note restored
    // after unlock is not treated as new.
    func suspendForLock() {
        always.suspend()
        suspendGuide() // Release: Try it's foreground watch ends too (AppRelease.swift)
        // Drop Recent answers and fold the notes on screen into the digests
        // before the reset, so they stay known across the suspension.
        gate.clearHistory()
        controls.disable()
        interrupt(reset:true)
        speech.stop(unload:true)
        lifetime = WorkerLifetime()
        if tracking {menu.cancelTracking()}
        menu.removeAllItems()
        pid = nil
        message = ""
        captureStatus = "Monitoring off"
        always.monitoringChanged(false)
        manageTimer()
        icon()
    }
    @objc func systemResumed() {always.scheduleResume()}
    @objc func screensChanged() {
        always.scheduleResume()
        refreshPlayback()
    }
    @objc func defaultsChanged() {
        DispatchQueue.main.async { [weak self] in self?.always.defaultsChanged() }
    }

    // Each accepted answer once, silent and simultaneous ones included.
    // Returns the record for the automatic-speech candidate, if any.
    func recordAccepted(_ frame:Frame,newRecent:Bool,spoken text:String?)->UUID? {
        always.recordAccepted(gate,topics:frame.topics,newRecent:newRecent,spoken:text)
    }

    func alwaysOnRows() {
        if let prompt = always.prompt, controls.enabled, !controls.automatic {
            let item = row(prompt.promptTitle,#selector(approveOutput(_:)))
            item.image = NSImage(systemSymbolName:prompt.symbol,accessibilityDescription:nil)
            // The click approves the output this row names, checked again at click time.
            item.representedObject = prompt.uid
            row(prompt.promptDetail)
        }
        if let name = always.micBlocker, controls.enabled {
            row("Allow anyway for this session",#selector(allowMic(_:))).representedObject = name
            if !always.micBlockerBundle.isEmpty {
                // The row carries the app it names; the click is checked against the current blocker.
                row("Always allow while \(name) uses the mic",#selector(alwaysAllowMic(_:))).representedObject = always.micBlockerBundle
            }
        }
    }
    @objc func approveOutput(_ sender:NSMenuItem) {always.approvePrompt(uid:sender.representedObject as? String)}
    @objc func allowMic(_ sender:NSMenuItem) {always.allowMicAnyway(shown:sender.representedObject as? String ?? "")}
    @objc func alwaysAllowMic(_ sender:NSMenuItem) {always.alwaysAllowMic(bundle:sender.representedObject as? String ?? "")}

    // MARK: Skipped-answer notes on the pill (LastNote)

    /// Shows `note` on the pill while nothing plays (nil hides it). It hides by itself after a
    /// while, never takes focus, and VoiceOver reads it.
    func showNote(_ note:PillNote?) {
        guard display.note != note else {return}
        display.note = note
        panel.preferredScreen = nil
        panel.update(prefs,display,speech)
        guard let note else {return}
        let id = note.id
        let wait:Double = note.action == nil ? 10 : 20
        DispatchQueue.main.asyncAfter(deadline:.now()+wait) { [weak self] in
            guard let self, self.display.note?.id == id else {return}
            self.showNote(nil)
        }
        NSAccessibility.post(element:NSApp as Any,notification:.announcementRequested,
                             userInfo:[.announcement:note.message,.priority:NSAccessibilityPriorityLevel.high.rawValue])
    }
    func noteAction(_ action:PillNote.Action) {
        showNote(nil)
        switch action {
        case .copyInstruction:
            copyFormat(false)
            showNote(PillNote(id:-1,message:"Copied. Paste it into ChatGPT Settings > Skydive > Custom instructions.",action:nil))
        case let .speak(uid,_): always.approvePrompt(uid:uid)
        case let .replay(time): playRecent(time)
        case .resume:
            controls.resumeEcho()
            if message == "Frequent replies. Auto paused" {message = controls.automatic ? "Automatic replies on" : ""}
            icon()
        }
    }
    /// History deleted answers: they leave Recent answers and any open menu, and stop if they play.
    func forgotten(_ times:Set<Double>?,stop:Bool) {
        gate.forgetRecent(times)
        if gate.recent.isEmpty {lateReply = false}
        if stop {speech.stop()}
        if tracking {menu.cancelTracking()}
        menu.removeAllItems()
        icon()
    }
    /// The Recent answer with this time, as its menu row plays it.
    func playRecent(_ time:Double) {
        gate.expire(at:now())
        guard let match = gate.recent.first(where:{$0.1 == time}) else {return}
        panel.preferredScreen = nil
        speak(match.0,automatic:false,entry:always.entry(forRecent:time))
    }

    @objc func openHistory() {
        if always.window == nil {
            let model = always.makeHistoryModel()
            model.stop = { [weak self] in self?.stop() }
            always.window = HistoryWindow(model:model,settings:always.settings,display:display,
                                          playing:{ [weak self] in self?.always.nowPlaying })
        }
        always.window?.show()
    }
}
#endif
