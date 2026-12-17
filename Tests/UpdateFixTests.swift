import AppKit
import Combine

// Fix round 1 of 1.0.1 (final reviews): Sparkle's own Install and Relaunch, an abort of the held
// session, a termination that arrives after the watchdog, Skydive's quiet minutes per process,
// reads that cheap blockers make unnecessary, copy that tells the truth, deferrals and power-off,
// the rehearsal-only microphone switch, and What's new. Each case failed before its fix.
// UPDATE_CASE=<name> runs one of them alone (`.build/check updates`).

@MainActor
func updateFixTests(only: String? = nil) throws {
    let cases: [(String, () throws -> Void)] = [
        ("sparkleButton", sparkleButtonTests),
        ("heldAbort", heldAbortTests),
        ("lateTermination", lateTerminationTests),
        ("skydiveProcess", skydiveProcessTests),
        ("pausedClick", pausedClickTests),
        ("idleReads", idleReadTests),
        ("copyTruth", copyTruthTests),
        ("installMarker", installMarkerTests),
        ("refusedBuild", refusedBuildTests),
        ("deferral", deferralTests),
        ("powerOff", powerOffTests),
        ("rehearsalSwitch", rehearsalSwitchTests),
    ]
    for (name, body) in cases where only == nil || only == name { try body() }
}

// MARK: - F1: Sparkle's Install and Relaunch

@MainActor
func sparkleButtonTests() {
    let r = UpdateRig()
    defer { r.done() }
    let m = r.model, o = r.offer
    r.automatic = false
    m.found(o); m.choice(.install, offer: o); m.willDownload(o); m.extracted(o)
    precondition(m.phase == .ready(o, held: false))
    // Nothing in the way: the handler is kept and runs after the click's settle, never straight
    // through, so a cancelled termination still has it. Sparkle's window closes.
    var installs = 0
    precondition(m.postpone(o) { installs += 1 }, "Sparkle's handler is always kept")
    precondition(m.clickPending && m.phase == .ready(o, held: true) && m.heldBlock && m.settling && r.dismissed == 1 && installs == 0)
    r.clock.advance(1.1)
    precondition(installs == 1 && m.ownInstall == .click && m.phase == .restarting(o))
    // An answer starts in the few milliseconds before termination: cancelled; the handler stays,
    // the click waits with its reason, and it is not a failed install.
    r.snapshot.answer = true
    precondition(!m.shouldTerminate())
    precondition(m.phase == .ready(o, held: true) && m.heldBlock && m.clickPending && m.pending && m.blocker == .answer)
    precondition(UpdateCopy.menuTitle(m.state) == "Updating after this answer…" && !m.lastInstallFailed)
    r.clock.advance(20)
    precondition(installs == 1)
    // Clear: the same handler installs (a second call works, as for the staged block).
    r.snapshot.answer = false
    m.reevaluate()
    r.clock.advance(1.1)
    precondition(installs == 2 && m.ownInstall == .click && m.shouldTerminate())
    // Sparkle asks about the relaunch our own call started: it goes ahead.
    precondition(!m.postpone(o) {})

    // A click can never stay pending without a handler: the control becomes clickable again.
    let s = UpdateRig()
    defer { s.done() }
    s.model.preview(phase: .ready(s.offer, held: false), clickPending: true, blocker: .answer)
    s.model.reevaluate()
    precondition(!s.model.clickPending && s.model.blocker == nil && s.model.actionable)
    print("PASS Sparkle's Install and Relaunch: its handler is always kept and runs after the click settle, a blocker in the termination gap re-arms it, the same handler installs when clear, a click never stays pending without one")
}

// MARK: - F2: an abort ends the held session

@MainActor
func heldAbortTests() {
    // The installer dies while Settings holds the staged update. Sparkle ended the session, so its
    // block is dead (M0 item 12): both handlers go, the click and the marker are cleared, the
    // update is available and the cycle's end stages it again with a fresh block.
    let r = UpdateRig()
    defer { r.done() }
    let m = r.model, o = r.offer
    var dead = 0
    r.snapshot.windows = [.settings]
    m.staged(o) { dead += 1 }
    precondition(m.blocker == .window && m.watchingWindows)
    m.aborted("SUSparkleErrorDomain 4005")
    precondition(m.phase == .available(o) && !m.heldBlock && !m.clickPending && m.blocker == nil && !m.pending)
    precondition(r.store.installing == nil && !m.watchingWindows && r.clock.pending == 0 && m.attempts == 1 && m.lastInstallFailed)
    m.cycleFinished()
    r.clock.advance(0.1)
    precondition(r.backgroundChecks == 1 && r.events.contains("restage"))
    r.stage()
    precondition(m.phase == .ready(o, held: true) && m.heldBlock && !m.lastInstallFailed)
    m.click()
    r.clock.advance(1.1)
    precondition(r.blockCalls == 1 && dead == 0, "the fresh block installs, never the dead one")

    // A click waiting on an answer when the abort arrives: the click goes too, and the next one
    // opens Sparkle's window.
    let c = UpdateRig()
    defer { c.done() }
    c.snapshot.answer = true
    c.stage()
    c.model.click()
    precondition(c.model.clickPending)
    c.model.aborted("SUSparkleErrorDomain 4005")
    precondition(!c.model.clickPending && c.model.phase == .available(c.offer) && c.model.actionable)
    c.model.click()
    precondition(c.checks == 1 && c.blockCalls == 0)

    // Sparkle's own postponed handler ends the same way.
    let p = UpdateRig()
    defer { p.done() }
    p.automatic = false
    p.snapshot.answer = true
    var postponed = 0
    _ = p.model.postpone(p.offer) { postponed += 1 }
    p.model.aborted("SUSparkleErrorDomain 4005")
    precondition(!p.model.heldBlock && !p.model.clickPending && p.model.phase == .available(p.offer))
    p.model.cycleFinished()
    p.clock.advance(0.1)
    precondition(p.backgroundChecks == 0, "automatic install off: nothing is staged again")

    // The watchdog keeps the block (no abort: it still works, M0 item 5); an abort after it is
    // terminal and the attempt is counted once. A second terminal abort uses the retry budget up.
    let w = UpdateRig()
    defer { w.done() }
    w.stage()
    w.clock.advance(1.1)
    w.snapshot.windows = [.other]
    w.clock.advance(15.1)
    precondition(w.model.attempts == 1 && w.model.heldBlock && w.model.phase.held && w.model.blocker == .window)
    w.model.aborted("SUSparkleErrorDomain 4005")
    precondition(w.model.phase == .available(w.offer) && !w.model.heldBlock && w.model.attempts == 1 && !w.model.pending)
    precondition(w.clock.pending == 0 && !w.model.watchingWindows)
    w.model.cycleFinished()
    w.clock.advance(0.1)
    precondition(w.backgroundChecks == 1)
    w.stage()
    w.model.aborted("SUSparkleErrorDomain 4005")
    w.model.cycleFinished()
    w.clock.advance(0.1)
    precondition(w.model.attempts == 2 && w.backgroundChecks == 1, "no re-stage once the budget is used")
    // A signature rejection at install ends idle, remembered, never staged again by itself.
    let j = UpdateRig()
    defer { j.done() }
    j.stage()
    j.clock.advance(1.1)
    j.model.aborted("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 3002 signature")
    j.model.cycleFinished()
    j.clock.advance(0.1)
    precondition(j.model.phase == .idle && j.model.rejected?.build == 7 && j.backgroundChecks == 0 && !j.model.heldBlock)
    print("PASS an abort of the held session drops both handlers, the pending click and the marker, shows the update as available and stages it again within the budget; the watchdog alone keeps the block")
}

// MARK: - F3: a termination after the watchdog keeps its gate

@MainActor
func lateTerminationTests() {
    let r = UpdateRig()
    defer { r.done() }
    r.stage()
    r.clock.advance(1.1)
    precondition(r.blockCalls == 1 && r.model.ownInstall == .automatic)
    r.snapshot.windows = [.settings]
    r.clock.advance(15.1)
    precondition(r.model.ownInstall == nil && r.model.attempts == 1 && r.model.blocker == .window)
    // Sparkle's termination arrives at 15.5 s, with Settings open: the automatic gate still
    // applies, so it is cancelled, counted once with the watchdog.
    r.clock.advance(0.3)
    precondition(!r.model.shouldTerminate(), "a late termination keeps the automatic gate")
    precondition(r.model.attempts == 1 && r.model.phase.held && r.model.heldBlock && r.model.lastInstallFailed)
    // A click's late termination keeps the click gate: Settings and a pause pass, an answer holds it.
    let c = UpdateRig()
    defer { c.done() }
    c.automatic = false
    c.snapshot.windows = [.settings]
    c.stage()
    c.model.click()
    c.clock.advance(1.1)
    precondition(c.model.ownInstall == .click)
    c.clock.advance(15.4)
    precondition(c.model.ownInstall == nil)
    c.snapshot.answer = true
    precondition(!c.model.shouldTerminate(), "an answer that started holds a late clicked termination")
    precondition(c.model.clickPending && c.model.blocker == .answer)
    c.snapshot.answer = false
    c.model.reevaluate()
    c.clock.advance(1.1)
    precondition(c.blockCalls == 2)
    c.clock.advance(15.5)
    precondition(c.model.shouldTerminate(), "Settings open never holds a clicked termination")
    print("PASS a termination after the 15 s watchdog still runs the gate of the install that asked for it (automatic or click)")
}

// MARK: - F4: Skydive's quiet minutes belong to one process

@MainActor
func skydiveProcessTests() {
    let rig = Rig()
    defer { rig.done() }
    let u = UpdateRig()
    defer { u.done() }
    rig.always.clock = { u.clock.now }
    var pid: pid_t? = 5000
    // Monitoring off: the watcher has not seen anything, the update gate asks itself.
    let model = u.model
    model.host.snapshot = { _ in
        var s = SafeSnapshot()
        rig.always.updateSkydive(&s, running: pid)
        return s
    }
    model.host.overlay = { rig.always.updateOverlay(running: pid) { _ in u.overlay } }
    // 10:00, Skydive in use; it quits at 10:05.
    u.clock.now = 36_000
    u.overlay = true
    _ = model.host.overlay()
    precondition(rig.always.lastOverlaySeen == 36_000)
    u.overlay = false
    u.clock.now = 36_300
    pid = nil
    _ = model.host.snapshot(false)
    precondition(rig.always.lastOverlaySeen == nil, "the process went away: its quiet minutes go with it")
    // 11:00: a new Skydive, panel not open yet, an update staged. Nothing for 30 quiet minutes.
    u.clock.now = 39_600
    pid = 5001
    u.stage()
    precondition(model.blocker == .skydiveRecent && rig.always.lastOverlaySeen == 39_600, "a new pid starts its quiet minutes now")
    u.clock.advance(SafeMoment.quietPeriod - 20)
    precondition(u.blockCalls == 0, "not before 30 quiet minutes of the new process")
    u.clock.advance(25)
    precondition(u.blockCalls == 1, "after them it installs")
    // The same pid seen again keeps its time; the watcher's stamp names its own pid.
    let again = Rig()
    defer { again.done() }
    var t = 100.0
    again.always.clock = { t }
    again.running = SkydiveProcess(pid: 6000, started: 1)
    again.launch()
    precondition(again.always.lastOverlaySeen == 100 && again.always.overlayPid == 6000)
    t = 200
    var s = SafeSnapshot()
    again.always.updateSkydive(&s, running: 6000)
    precondition(s.skydive && s.lastOverlaySeen == 100)
    again.running = nil
    again.always.watcher.refresh()
    precondition(again.always.lastOverlaySeen == nil)
    // Neon core 5: the same pid with another start time (reused, or a relaunch not observed) is a
    // new process with its own quiet minutes.
    var started = 7.0
    again.always.identity = { SkydiveProcess(pid: $0, started: started) }
    t = 300
    again.always.updateSkydive(&s, running: 6100)
    precondition(s.lastOverlaySeen == 300)
    t = 400
    again.always.updateSkydive(&s, running: 6100)
    precondition(s.lastOverlaySeen == 300, "the same process keeps its time")
    started = 9
    again.always.updateSkydive(&s, running: 6100)
    precondition(s.lastOverlaySeen == 400, "a reused pid starts over")
    again.always.updateSkydive(&s, running: nil)
    precondition(again.always.lastOverlaySeen == nil && !s.skydive)
    print("PASS Skydive's quiet minutes belong to one process: a new pid starts them at once with monitoring off, the process going away clears them")
}

// MARK: - S1: a paused answer never holds a click

@MainActor
func pausedClickTests() {
    // Speech keeps `playing` true while paused, so the snapshot is read from it as the app does.
    let speech = Speech(player: QuietPlayer(), makeWorker: { QuietVoice() })
    speech.start("A", valid: { _ in true })
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
    precondition(speech.playing)
    var s = SafeSnapshot()
    s.read(speech)
    precondition(SafeMoment.blocker(s, click: true, now: 0) == .answer && SafeMoment.blocker(s, click: false, now: 0) == .answer)
    speech.togglePause()
    precondition(speech.paused && speech.inUse)
    s.read(speech)
    precondition(SafeMoment.blocker(s, click: true, now: 0) == nil, "a paused answer never holds a click")
    precondition(SafeMoment.blocker(s, click: false, now: 0) == .paused, "the automatic install waits for it")
    speech.stop()
    s.read(speech)
    precondition(SafeMoment.blocker(s, click: false, now: 0) == nil)
    print("PASS a paused answer, read from Speech as the app reads it, holds the automatic install and never a click")
}

/// Speech's player and worker without audio or a process (nothing is ever heard).
private final class QuietPlayer: PCMPlayer {
    var rate: Float = 1
    var position = 0
    var output: OutputTarget?
    var count = 0
    func pause(_ value: Bool) {}
    func seek(_ seconds: Int) throws {}
    func stop() {}
    func enqueue(_ samples: [Float], last: Bool, finished: @escaping (Bool) -> Void) throws { count += samples.count }
}
private final class QuietVoice: VoiceBackend {
    var loaded = true
    func close() {}
    func load() throws {}
    func synthesize(_ text: String) throws -> [Float] { [0] }
}

// MARK: - S2: nothing is read that a cheap blocker makes unnecessary

@MainActor
func idleReadTests() {
    // A window, an unwritable folder, the guide, the menu or the voice files hold an automatic
    // install: the microphone and the overlay are not read for every icon refresh.
    for hold in [SafeSnapshot(windows: [.other]), SafeSnapshot(writable: false), SafeSnapshot(setupGuide: true),
                 SafeSnapshot(menu: true), SafeSnapshot(voiceFiles: true)] {
        let r = UpdateRig()
        defer { r.done() }
        r.snapshot = hold
        r.stage()
        for _ in 0..<20 { r.model.reevaluate() }
        precondition(r.micReads == 0 && r.overlayReads == 0 && r.model.blocker != nil, "\(hold)")
    }
    // Clear: the gate and the settle's final check read them fresh.
    let r = UpdateRig()
    defer { r.done() }
    r.snapshot.windows = [.other]
    r.stage()
    r.snapshot.windows = []
    r.model.reevaluate()
    precondition(r.micReads == 1)
    r.clock.advance(1.1)
    precondition(r.micReads == 2 && r.blockCalls == 1)
    // Near the end of the quiet minutes the overlay is read first: on screen, no microphone read.
    let q = UpdateRig()
    defer { q.done() }
    q.snapshot.skydive = true
    q.snapshot.lastOverlaySeen = q.clock.now - SafeMoment.quietPeriod + 5
    q.lastSeen = q.snapshot.lastOverlaySeen
    q.overlay = true
    q.stage()
    precondition(q.model.blocker == .skydiveOverlay && q.micReads == 0 && q.overlayReads == 1)
    // Voice-file progress does not ask again; only the start and the end of the work do.
    let installer = VoiceInstaller(root: FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-none-\(UUID().uuidString)/Models"))
    var changes: [Bool] = []
    let watch = installer.busyChanges.sink { changes.append($0) }
    for received in stride(from: Int64(0), to: 5_000_000, by: 100_000) { installer.preview(.installing, received: received) }
    installer.preview(.installed)
    installer.preview(.installed, importing: true)
    installer.preview(.installed, importing: false)
    watch.cancel()
    precondition(changes == [true, false, true, false], "\(changes)")
    print("PASS a cheap blocker holds the automatic install without reading the microphone or the overlay; the overlay is read before the microphone near the end of the quiet minutes; voice-download progress asks nothing")
}

// MARK: - S3: copy that tells the truth

@MainActor
func copyTruthTests() {
    let o = UpdateOffer(build: 7, version: "1.0.2", critical: false, found: Date())
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var s = UpdateModelState(phase: .ready(o, held: true), clickPending: true, blocker: .microphone)
    precondition(UpdateCopy.menuTitle(s) == "Updating when the microphone is free…" && UpdateCopy.footerTitle(s) == "Updates when the microphone is free")
    s.blocker = .quitting
    precondition(UpdateCopy.menuTitle(s) == "Quitting…" && UpdateCopy.footerTitle(s) == "Quitting…")
    // Available opens Sparkle's window; ready installs: the tooltip, help and VoiceOver say which.
    s = UpdateModelState(phase: .available(o))
    precondition(UpdateCopy.tooltip(s.phase) == " · Update available" && UpdateCopy.tooltip(.ready(o, held: true)) == " · Update ready")
    precondition(UpdateCopy.tooltip(.idle) == "" && UpdateCopy.tooltip(.downloading(o)) == "")
    precondition(!UpdateCopy.help(s).contains("restarts") && !UpdateCopy.accessibilityHint(s).contains("Restarts"))
    precondition(UpdateCopy.help(s) == UpdateCopy.availableHelp)
    s.phase = .ready(o, held: true)
    precondition(UpdateCopy.help(s) == UpdateCopy.updateHelp && UpdateCopy.accessibilityHint(s).hasPrefix("Restarts"))
    // A Mac the newest build does not support never hears it has the latest version.
    let r = UpdateRig()
    defer { r.done() }
    for (reason, latest) in [(1, true), (2, true), (3, false), (4, false), (5, false)] {
        r.model.notFound(reason: reason)
        let line = UpdateCopy.status(r.model.state, now: r.date)
        precondition(line.contains("You have the latest version.") == latest, "reason \(reason): \(line)")
    }
    precondition(r.model.lastCheck?.result == .unsupported)
    precondition(UpdateCopy.status(r.model.state, now: r.date).hasSuffix("The newest update doesn’t run on this Mac."))
    // After two failed attempts.
    var t = UpdateModelState(phase: .ready(o, held: true), attempts: 2, lastInstallFailed: true)
    precondition(UpdateCopy.status(t, now: now) == "Update ready: 1.0.2. It installs the next time Skydive Voice quits or restarts.")
    t.attempts = 1
    precondition(UpdateCopy.status(t, now: now) == "The last update didn’t install. Choose Update to try again.")
    for line in [UpdateCopy.availableHelp, UpdateCopy.reason(.microphone), UpdateCopy.status(t, now: now)] {
        precondition(!line.contains("—") && !line.contains("–"))
    }
    print("PASS copy: the microphone reason, Quitting…, available vs ready in the tooltip, help and VoiceOver, no latest version on an unsupported Mac, the two-failures line")
}

// MARK: - S4, S5, S6: what is recorded

@MainActor
func installMarkerTests() {
    // S4: an abort after our call clears the install marker at once and records what went wrong.
    let r = UpdateRig()
    defer { r.done() }
    r.stage()
    r.clock.advance(1.1)
    precondition(r.store.installing != nil)
    r.model.aborted("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 4012")
    precondition(r.store.installing == nil && r.model.lastCheck?.result == .notWritable && r.model.lastInstallFailed)
    r.model.found(r.offer)
    precondition(!r.model.lastInstallFailed, "a fresh find clears it")
    r.model.notFound(reason: 1)
    r.relaunch()
    precondition(r.model.lastCheck?.result == .noUpdate, "no install failure invented at the next launch")
    print("PASS an abort after the call clears the install marker at once and records its own result")
}

@MainActor
func refusedBuildTests() {
    // S5: the next day's scheduled check refuses the rejected build: still "rejected", same date.
    let j = UpdateRig()
    defer { j.done() }
    j.model.found(j.offer)
    j.model.aborted("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 10 < SUSparkleErrorDomain 3002 < SUSparkleErrorDomain 3002 signature")
    let first = j.model.rejected
    j.date = j.date.addingTimeInterval(86_400)
    precondition(!j.model.shouldProceed(build: 7, background: true))
    j.model.aborted("SkydiveVoiceUpdates 1")
    precondition(j.model.lastCheck?.result == .updateRejected && j.model.rejected == first)
    precondition(UpdateErrors.classify("SUSparkleErrorDomain 1001 < SkydiveVoiceUpdates 1") == .updateRejected)
    precondition(UpdateCopy.status(j.model.state, now: j.date).hasPrefix("An update was rejected"))
    print("PASS a scheduled check that refuses a rejected build keeps the rejection and its date")
}

@MainActor
func deferralTests() {
    // S6: a deferral at termination is not a failed install; a real failure is, until a new
    // check finds something or nothing.
    let d = UpdateRig()
    defer { d.done() }
    d.stage()
    d.clock.advance(1.1)
    d.snapshot.windows = [.other]
    precondition(!d.model.shouldTerminate())
    precondition(!d.model.lastInstallFailed && d.model.lastCheck == nil && d.model.attempts == 1)
    precondition(UpdateCopy.status(d.model.state, now: d.date) == "Update ready: 1.0.2.")
    d.snapshot.windows = []
    d.model.reevaluate()
    d.clock.advance(1.1)
    d.clock.advance(15.1)
    precondition(d.model.lastInstallFailed && d.model.lastCheck?.result == .installFailed)
    print("PASS a deferral at termination is not a failed install; a real failure is, until a fresh check")
}

// MARK: - S7: a cancelled logout

@MainActor
func powerOffTests() {
    let r = UpdateRig()
    defer { r.done() }
    r.snapshot.windows = [.other]
    r.stage()
    // Logout starts (NSWorkspace.willPowerOffNotification), then another app cancels it: this
    // app is never asked to terminate.
    r.model.powerOff()
    precondition(r.model.quitting && !r.model.pending)
    r.snapshot.windows = []
    r.model.reevaluate()
    r.clock.advance(59)
    precondition(r.model.quitting && r.blockCalls == 0, "still logging out")
    r.clock.advance(2)
    precondition(!r.model.quitting && r.events.contains("quit-cancelled"))
    r.clock.advance(1.1)
    precondition(r.blockCalls == 1, "the logout was cancelled: the safe moment counts again")
    // An explicit Quit never comes back.
    let q = UpdateRig()
    defer { q.done() }
    q.stage()
    q.model.quit()
    q.clock.advance(120)
    precondition(q.model.quitting && q.blockCalls == 0)
    print("PASS a logout someone cancelled stops holding updates back after about 60 s; Quit never does")
}

// MARK: - S9: the rehearsal-only microphone switch is not in the app

func rehearsalSwitchTests() throws {
    guard let path = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_APP"] else { print("SKIP rehearsal switch: no app"); return }
    let binary = try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent("Contents/MacOS/SkydiveVoice"))
    for key in ["rehearsal.ignoreMicrophone", "rehearsal.ignoreSkydive"] {
        precondition(binary.range(of: Data(key.utf8)) == nil, "the rehearsal switch \(key) is compiled in")
    }
    print("PASS the rehearsal-only microphone and Skydive switches are compiled out of this build")
}

