import AppKit
import CoreAudio

// Updates (1.0.1): the safe moment, the microphone read, the install lifecycle with its settle,
// final check, watchdog and termination gate, the indicator and its stored offer, the error
// chains measured in M0, the 1.0.0 migration against Sparkle's real prompt outcomes, the key
// registry, the Setup Guide's fourth toggle, the copy and the badged icon (plan 5.1).

/// Manual time for the model's settle, watchdog and probe.
@MainActor
final class FakeClock {
    struct Item { let id: Int; var due: Double; let every: Double?; let work: () -> Void }
    var now = 10_000.0
    private var items: [Item] = []
    private var next = 0
    var pending: Int { items.count }
    var repeating: Int { items.filter { $0.every != nil }.count }
    func after(_ seconds: Double, _ work: @escaping () -> Void) -> UpdateTimer { add(seconds, nil, work) }
    func every(_ seconds: Double, _ work: @escaping () -> Void) -> UpdateTimer { add(seconds, seconds, work) }
    private func add(_ seconds: Double, _ every: Double?, _ work: @escaping () -> Void) -> UpdateTimer {
        next += 1
        let id = next
        items.append(Item(id: id, due: now + seconds, every: every, work: work))
        return UpdateTimer { [weak self] in self?.items.removeAll { $0.id == id } }
    }
    /// Runs everything due within `seconds`, in time order.
    func advance(_ seconds: Double) {
        let end = now + seconds
        while let item = items.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) {
            now = max(now, item.due)
            if let every = item.every, let i = items.firstIndex(where: { $0.id == item.id }) { items[i].due += every }
            else { items.removeAll { $0.id == item.id } }
            item.work()
        }
        now = end
    }
}

@MainActor
final class UpdateRig {
    let clock = FakeClock()
    let defaults: UserDefaults
    let cleanup: () -> Void
    let store: UpdateStore
    var model: UpdateModel
    var snapshot = SafeSnapshot()
    var microphone = false
    var overlay: Bool? = false
    var lastSeen: Double?
    var automatic = true
    var session = false
    var micReliable = true
    var events: [String] = []
    var blockCalls = 0
    var checks = 0
    var backgroundChecks = 0
    var dismissed = 0
    var micReads = 0
    var overlayReads = 0
    var listening = false
    var watching = false
    let offer = UpdateOffer(build: 7, version: "1.0.2", critical: false, found: Date(timeIntervalSince1970: 1_800_000_000))
    var date = Date(timeIntervalSince1970: 1_800_000_000)

    init(running: Int = 6, prepare: (UserDefaults) -> Void = { _ in }) {
        (defaults, cleanup) = scratchDefaults()
        prepare(defaults)
        store = UpdateStore(defaults: defaults)
        model = UpdateModel(store: store, runningBuild: running, runningVersion: "1.0.1", now: date)
        connect()
    }
    func relaunch(running: Int = 6) {
        model = UpdateModel(store: store, runningBuild: running, runningVersion: "1.0.1", now: date)
        connect()
    }
    func connect() {
        model.started = true
        model.canCheck = true
        model.host = UpdateModel.Host(
            snapshot: { [unowned self] _ in self.snapshot },
            microphone: { [unowned self] in self.micReads += 1; return self.microphone },
            overlay: { [unowned self] in
                self.overlayReads += 1
                if self.overlay != false { self.lastSeen = self.clock.now }
                return (self.overlay, self.lastSeen)
            },
            clock: { [unowned self] in self.clock.now },
            date: { [unowned self] in self.date },
            after: { [unowned self] in self.clock.after($0, $1) },
            every: { [unowned self] in self.clock.every($0, $1) },
            sessionInProgress: { [unowned self] in self.session },
            checkInBackground: { [unowned self] in self.backgroundChecks += 1 },
            checkForUpdates: { [unowned self] in self.checks += 1 },
            dismissSparkle: { [unowned self] in self.dismissed += 1 },
            automatic: { [unowned self] in self.automatic },
            listenToMicrophone: { [unowned self] on in self.listening = on; return on && self.micReliable },
            watchWindows: { [unowned self] on in self.watching = on },
            event: { [unowned self] in self.events.append($0) },
            changed: {})
    }
    /// Sparkle staged the offer and handed over its block.
    func stage(_ item: UpdateOffer? = nil) {
        model.staged(item ?? offer) { [unowned self] in self.blockCalls += 1 }
    }
    func done() { cleanup() }
}

@MainActor
func updateTests() throws {
    // UPDATE_CASE=<name> runs one fix-round case alone (UpdateFixTests.swift).
    if let only = ProcessInfo.processInfo.environment["UPDATE_CASE"] {
        try updateFixTests(only: only)
        try whatsNewFeatureTests(only: only)
        try round2UpdateTests(only: only)
        return
    }
    safeMomentTests()
    microphoneTests()
    settleAndQuitTests()
    watchdogAndAbortTests()
    terminationGateTests()
    clickedPathTests()
    terminalTransitionTests()
    indicatorTests()
    probeTests()
    errorClassTests()
    try migrationTests()
    keyRegistryTests()
    setupToggleTests()
    copyTests()
    iconTests()
    micOverrideTests()
    try updateScriptTests()
    try updateFixTests()
    try whatsNewFeatureTests()
    try round2UpdateTests()
}

// MARK: - SafeMoment

@MainActor
func safeMomentTests() {
    let now = 50_000.0
    let quiet = SafeSnapshot(skydive: false)
    precondition(SafeMoment.blocker(quiet, click: false, now: now) == nil && SafeMoment.blocker(quiet, click: true, now: now) == nil)
    // Each blocker alone stops the automatic install.
    let alone: [(UpdateBlocker, SafeSnapshot)] = [
        (.quitting, SafeSnapshot(quitting: true)), (.answer, SafeSnapshot(answer: true)), (.paused, SafeSnapshot(paused: true)),
        (.setupGuide, SafeSnapshot(setupGuide: true)), (.microphone, SafeSnapshot(microphone: true)),
        (.modal, SafeSnapshot(modal: true)), (.modal, SafeSnapshot(sheet: true)),
        (.window, SafeSnapshot(windows: [.settings])), (.window, SafeSnapshot(windows: [.sparkle])), (.window, SafeSnapshot(windows: [.other])),
        (.menu, SafeSnapshot(menu: true)), (.voiceFiles, SafeSnapshot(voiceFiles: true)), (.notWritable, SafeSnapshot(writable: false)),
        (.skydiveOverlay, SafeSnapshot(skydive: true, overlay: true, lastOverlaySeen: now)),
        (.skydiveOverlay, SafeSnapshot(skydive: true, overlay: nil, lastOverlaySeen: now - 3600)),
        (.skydiveRecent, SafeSnapshot(skydive: true, overlay: false, lastOverlaySeen: now - 60)),
        (.skydiveRecent, SafeSnapshot(skydive: true, overlay: false, lastOverlaySeen: nil)),
    ]
    for (expected, snapshot) in alone {
        precondition(SafeMoment.blocker(snapshot, click: false, now: now) == expected, "automatic: \(expected)")
    }
    // A click skips the quiet minutes and a paused answer, and Settings (without a sheet or a
    // recording) and Sparkle's windows; never a modal, a sheet or another window. Only Sparkle's own
    // Install and Relaunch skips the writable check (fix round 2, Astra 1).
    for passes in [SafeSnapshot(paused: true), SafeSnapshot(writable: false, sparkleInstall: true), SafeSnapshot(windows: [.settings]),
                   SafeSnapshot(windows: [.sparkle]), SafeSnapshot(skydive: true, overlay: false, lastOverlaySeen: now - 60)] {
        precondition(SafeMoment.blocker(passes, click: true, now: now) == nil, "a click passes \(passes)")
    }
    for (expected, blocks) in [(UpdateBlocker.recording, SafeSnapshot(windows: [.settings], recording: true)),
                               (.notWritable, SafeSnapshot(writable: false)),
                               (.modal, SafeSnapshot(sheet: true, windows: [.settings])), (.modal, SafeSnapshot(modal: true)),
                               (.window, SafeSnapshot(windows: [.settings, .other])), (.answer, SafeSnapshot(answer: true)),
                               (.microphone, SafeSnapshot(microphone: true)), (.setupGuide, SafeSnapshot(setupGuide: true)),
                               (.voiceFiles, SafeSnapshot(voiceFiles: true)),
                               (.skydiveOverlay, SafeSnapshot(skydive: true, overlay: true, lastOverlaySeen: now)),
                               (.skydiveOverlay, SafeSnapshot(skydive: true, overlay: nil, lastOverlaySeen: now))] {
        precondition(SafeMoment.blocker(blocks, click: true, now: now) == expected, "a click waits: \(expected)")
    }
    // 29:59 blocks, 30:00 passes; an overlay on screen or unknown blocks even after 30 minutes.
    precondition(SafeMoment.blocker(SafeSnapshot(skydive: true, overlay: false, lastOverlaySeen: now - 1799), click: false, now: now) == .skydiveRecent)
    precondition(SafeMoment.blocker(SafeSnapshot(skydive: true, overlay: false, lastOverlaySeen: now - 1800), click: false, now: now) == nil)
    precondition(SafeMoment.blocker(SafeSnapshot(skydive: true, overlay: true, lastOverlaySeen: now - 7200), click: false, now: now) == .skydiveOverlay)
    // Skydive gone: nothing about it blocks, whatever was seen before.
    precondition(SafeMoment.blocker(SafeSnapshot(skydive: false, overlay: true, lastOverlaySeen: now), click: false, now: now) == nil)
    // A locked Mac is not a blocker (nothing in the snapshot is about it).
    print("PASS safe moment: every blocker alone holds the automatic install, a click skips the quiet minutes, a pause, Settings and Sparkle's windows (and writability only for Sparkle's own handler), 29:59 holds and 30:00 passes, an unknown overlay counts as on screen")
}

// MARK: - Microphone (U52)

func microphoneTests() {
    struct Proc { let pid: pid_t; let capturing: Bool? }
    func api(_ list: [Proc]?) -> InputActivity.ProcessAPI {
        InputActivity.ProcessAPI(addListListener: { _, _ in false }, removeListListener: { _, _ in },
                                 processes: { list.map { $0.indices.map { AudioObjectID($0 + 100) } } },
                                 addInputListener: { _, _, _ in false }, removeInputListener: { _, _, _ in },
                                 capturing: { list?[Int($0) - 100].capturing }, pid: { list?[Int($0) - 100].pid }, bundle: { _ in "" })
    }
    func devices(_ running: Bool?, readable: Bool = true) -> MicGuard.DeviceReader {
        MicGuard.DeviceReader(devices: { readable ? [1] : nil }, inputStreams: { _ in 1 }, running: { _ in running })
    }
    let own: pid_t = 500
    // Another process capturing: in use. Only this app: free. Nothing: free.
    precondition(MicGuard.inUseNow(api: api([Proc(pid: 42, capturing: true)]), devices: devices(false), own: own))
    precondition(!MicGuard.inUseNow(api: api([Proc(pid: own, capturing: true)]), devices: devices(true), own: own))
    precondition(!MicGuard.inUseNow(api: api([Proc(pid: 42, capturing: false), Proc(pid: 43, capturing: false)]), devices: devices(true), own: own))
    // Allowed mic apps, a session allowance and monitoring off do not exist for this read: any
    // other capturing process counts (its bundle and the switches are never consulted).
    precondition(MicGuard.inUseNow(api: api([Proc(pid: 77, capturing: true)]), devices: devices(false), own: own))
    // The process list or a process unreadable: any running input device counts; an unreadable
    // device list counts as in use.
    precondition(MicGuard.inUseNow(api: api(nil), devices: devices(true), own: own))
    precondition(!MicGuard.inUseNow(api: api(nil), devices: devices(false), own: own))
    precondition(MicGuard.inUseNow(api: api([Proc(pid: 42, capturing: nil)]), devices: devices(true), own: own))
    precondition(MicGuard.inUseNow(api: api(nil), devices: devices(false, readable: false), own: own))
    print("PASS microphone for installs: another process capturing blocks, this app alone and nothing pass, unreadable processes fall back to running devices, unreadable devices block (U52)")
}

// MARK: - Settle, final check and quit (U11)

@MainActor
func settleAndQuitTests() {
    let rig = UpdateRig()
    defer { rig.done() }
    let model = rig.model
    // Staged with nothing open: a 1 s settle, then the block, once.
    rig.stage()
    precondition(model.phase == .ready(rig.offer, held: true) && model.settling && rig.blockCalls == 0)
    rig.clock.advance(0.9)
    precondition(rig.blockCalls == 0)
    rig.clock.advance(0.2)
    precondition(rig.blockCalls == 1 && model.phase == .restarting(rig.offer) && model.ownInstall == .automatic)
    precondition(rig.store.installing == UpdateInstalling(from: 6, to: 7, version: "1.0.2", kind: "automatic"))
    precondition(model.shouldTerminate(), "nothing appeared: termination goes ahead")
    model.willTerminate()
    precondition(rig.clock.pending == 0, "no watchdog or probe left")

    // A blocker during the settle cancels it; it re-arms once the blocker clears.
    let second = UpdateRig()
    defer { second.done() }
    second.stage()
    second.clock.advance(0.5)
    second.snapshot.answer = true
    second.model.reevaluate()
    precondition(!second.model.settling && second.model.blocker == .answer)
    second.clock.advance(5)
    precondition(second.blockCalls == 0)
    second.snapshot.answer = false
    second.model.reevaluate()
    second.model.reevaluate()
    precondition(second.clock.pending == 1, "at most one settle")
    // A microphone or a window that appears between the settle and the call stops the call.
    second.microphone = true
    second.clock.advance(1.1)
    precondition(second.blockCalls == 0 && second.model.blocker == .microphone && second.model.phase.held)
    second.microphone = false
    second.model.reevaluate()
    second.snapshot.windows = [.other]
    second.clock.advance(1.1)
    precondition(second.blockCalls == 0 && second.model.blocker == .window)
    second.snapshot.windows = []
    second.model.reevaluate()
    // Quit during the settle: nothing is called; Sparkle installs on quit.
    second.model.quit()
    second.clock.advance(5)
    precondition(second.blockCalls == 0 && !second.model.pending && second.clock.pending == 0)
    precondition(second.model.shouldTerminate(), "an explicit quit is never held back")

    // A click's settle runs the click gate: a paused answer does not stop it.
    let click = UpdateRig()
    defer { click.done() }
    click.automatic = false
    click.stage()
    precondition(click.clock.pending == 0 && !click.model.pending, "automatic install off: nothing waits")
    click.snapshot.paused = true
    click.snapshot.windows = [.settings]
    click.model.click()
    precondition(click.model.clickPending && click.model.settling)
    click.clock.advance(1.1)
    precondition(click.blockCalls == 1 && click.model.ownInstall == .click)
    print("PASS settle and final check: 1 s settle, one block call, a blocker cancels and re-arms, a microphone or window before the call stops it, Quit stops everything, a click's settle uses the click gate")
}

// MARK: - Watchdog, abort, attempts (U11)

@MainActor
func watchdogAndAbortTests() {
    let rig = UpdateRig()
    defer { rig.done() }
    let model = rig.model
    rig.stage()
    rig.clock.advance(1.1)
    precondition(rig.blockCalls == 1)
    // A block that never terminates: the watchdog after 15 s keeps the block, ready(held), one more try.
    rig.clock.advance(14.8)
    precondition(model.phase == .restarting(rig.offer))
    rig.clock.advance(0.3)
    precondition(model.phase == .ready(rig.offer, held: true) && model.attempts == 1 && model.heldBlock && rig.events.contains("watchdog"))
    // The marker stays (the install may still finish, Neon 5 #2), and the next automatic call
    // waits until the first call's termination can no longer come.
    precondition(model.lastCheck?.result == .installFailed && rig.store.installing != nil)
    rig.clock.advance(1.1)
    precondition(rig.blockCalls == 1, "never on top of a call whose termination may still come")
    rig.clock.advance(44)
    rig.clock.advance(1.1)
    precondition(rig.blockCalls == 2, "one more automatic attempt")
    rig.clock.advance(15.1)
    precondition(model.attempts == 2 && !model.pending, "after a second failure no automatic attempt runs")
    // icon() and probe events never call it again.
    for _ in 0..<20 { model.reevaluate(); model.probeTick() }
    rig.clock.advance(60)
    precondition(rig.blockCalls == 2 && rig.clock.pending == 0)
    precondition(UpdateCopy.status(model.state) == "Update ready: 1.0.2. It installs the next time Skydive Voice quits or restarts.")
    // A click still calls the block.
    model.click()
    rig.clock.advance(1.1)
    precondition(rig.blockCalls == 3 && model.ownInstall == .click)

    // An abort after the call (4004, or the installer gone: 4005) counts the same; the block is
    // dead (M0 item 12), so the cycle's end re-stages it with a fresh one.
    let abort = UpdateRig()
    defer { abort.done() }
    abort.stage()
    abort.clock.advance(1.1)
    precondition(abort.blockCalls == 1)
    abort.model.aborted("SUSparkleErrorDomain 4004")
    precondition(abort.model.attempts == 1 && !abort.model.heldBlock && abort.model.phase == .available(abort.offer))
    abort.session = false
    abort.model.cycleFinished()
    abort.clock.advance(0.1)
    precondition(abort.backgroundChecks == 1 && abort.events.contains("restage"))
    abort.stage()
    abort.clock.advance(1.1)
    precondition(abort.blockCalls == 2, "the fresh block installs")
    abort.model.aborted("SUSparkleErrorDomain 4005")
    abort.model.cycleFinished()
    abort.clock.advance(0.1)
    precondition(abort.model.attempts == 2 && abort.backgroundChecks == 1, "no re-stage after the second failure")
    // shouldPostponeRelaunch returns false for our own install.
    let own = UpdateRig()
    defer { own.done() }
    own.stage()
    own.clock.advance(1.1)
    precondition(!own.model.postpone(own.offer) {}, "our own install is never postponed")
    print("PASS failed attempts: 15 s watchdog keeps the block and the marker, one more automatic try once the first call’s termination window passed, then none until relaunch while a click still works; an abort after the call re-stages once; our install is never postponed")
}

// MARK: - The termination gap (M0 item 14, lead round 3)

@MainActor
func terminationGateTests() {
    let rig = UpdateRig()
    defer { rig.done() }
    let model = rig.model
    rig.stage()
    rig.clock.advance(1.1)
    // A window opened in the few milliseconds before termination: cancelled, attempt counted once.
    rig.snapshot.windows = [.other]
    precondition(!model.shouldTerminate())
    precondition(model.phase == .ready(rig.offer, held: true) && model.attempts == 1 && model.ownInstall == nil)
    rig.clock.advance(20)
    precondition(model.attempts == 1, "the watchdog was stopped: no second count")
    // The next safe moment tries again with the same block.
    rig.snapshot.windows = []
    model.reevaluate()
    rig.clock.advance(1.1)
    precondition(rig.blockCalls == 2 && model.shouldTerminate())

    // A click's termination runs the click gate: Settings open and a paused answer do not cancel it.
    let click = UpdateRig()
    defer { click.done() }
    click.stage()
    click.snapshot.windows = [.settings]
    click.model.click()
    click.clock.advance(1.1)
    precondition(click.blockCalls == 1)
    click.snapshot.paused = true
    precondition(click.model.shouldTerminate(), "the click gate lets Settings and a pause through")
    // Explicit Quit, SIGTERM and logout are never cancelled, whatever is open.
    let quit = UpdateRig()
    defer { quit.done() }
    quit.stage()
    quit.clock.advance(1.1)
    quit.snapshot.modal = true
    quit.model.quit()
    precondition(quit.model.shouldTerminate())
    // Any quit while nothing was started by the updater goes ahead.
    let other = UpdateRig()
    defer { other.done() }
    other.snapshot.modal = true
    other.stage()
    precondition(other.model.shouldTerminate())
    print("PASS termination gate: a blocker in the gap cancels once and re-arms, a click uses the click gate, Quit and other quits always go ahead")
}

// MARK: - Sparkle's own window (U12, R4)

@MainActor
func clickedPathTests() {
    let rig = UpdateRig()
    defer { rig.done() }
    let model = rig.model
    rig.automatic = false
    model.found(rig.offer)
    precondition(model.phase == .available(rig.offer) && rig.store.offer == rig.offer)
    model.click()
    precondition(rig.checks == 1, "available: Sparkle's window")
    model.choice(.install, offer: rig.offer)
    model.willDownload(rig.offer)
    precondition(model.phase == .downloading(rig.offer))
    model.extracted(rig.offer)
    precondition(model.phase == .ready(rig.offer, held: false))
    // Install and Relaunch while an answer plays: postponed, Sparkle's window closed, we wait.
    rig.snapshot.answer = true
    var installed = 0
    precondition(model.postpone(rig.offer) { installed += 1 })
    precondition(rig.dismissed == 1 && model.clickPending && model.blocker == .answer && model.phase.held)
    precondition(UpdateCopy.menuTitle(model.state) == "Updating after this answer…")
    rig.snapshot.answer = false
    model.reevaluate()
    rig.clock.advance(1.1)
    precondition(installed == 1 && model.ownInstall == .click && model.phase == .restarting(rig.offer))
    // Nothing in the way: Sparkle's button goes through the click's 1 s settle too, with its
    // handler kept (fix round 1, F1).
    let direct = UpdateRig()
    defer { direct.done() }
    var directInstalls = 0
    precondition(direct.model.postpone(direct.offer) { directInstalls += 1 })
    direct.clock.advance(1.1)
    precondition(directInstalls == 1 && direct.model.ownInstall == .click && direct.model.phase == .restarting(direct.offer))
    print("PASS Sparkle's Install and Relaunch goes through the click gate: postponed with its window closed and the reason shown, installed when clear")
}

// MARK: - Terminal transitions (5.1)

@MainActor
func terminalTransitionTests() {
    let r = UpdateRig()
    defer { r.done() }
    let m = r.model, o = r.offer
    func clicked() {
        r.automatic = false
        m.found(o); m.choice(.install, offer: o); m.willDownload(o)
        precondition(m.phase == .downloading(o))
    }
    clicked(); m.downloadCancelled(); precondition(m.phase == .available(o), "cancel")
    clicked(); m.downloadFailed("SUSparkleErrorDomain 2001 < NSURLErrorDomain -1009"); precondition(m.phase == .available(o) && m.lastCheck?.result == .offline)
    clicked(); m.cycleFinished(); precondition(m.phase == .available(o), "a clean cycle end while downloading")
    clicked(); m.extracted(o); m.cycleFinished(); precondition(m.phase == .available(o), "a dismissed, extracted update (lead round 3)")
    clicked(); m.aborted("SUSparkleErrorDomain 2001 < SUSparkleErrorDomain 2001"); precondition(m.phase == .available(o) && m.lastCheck?.result == .server)
    clicked(); m.extracted(o)
    m.aborted("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 10 < SUSparkleErrorDomain 3002 < SUSparkleErrorDomain 3002 signature")
    precondition(m.phase == .idle && r.store.offer == nil && m.rejected?.build == 7, "a clicked update rejected after extraction ends idle (R18)")
    // Staged: any abort ends the held session (M0 item 12), before our call too: the block is
    // dropped and the update is available again (fix round 1, F2; heldAbortTests).
    for described in ["SUSparkleErrorDomain 4007", "SUSparkleErrorDomain 4008", "SUSparkleErrorDomain 4012", "SUSparkleErrorDomain 2001 < NSURLErrorDomain -1009"] {
        let a = UpdateRig()
        defer { a.done() }
        a.stage()
        a.model.aborted(described)
        precondition(a.model.phase == .available(a.offer) && !a.model.heldBlock && a.model.attempts == 1, "staged, then \(described)")
    }
    r.automatic = true
    r.stage()
    // Daily checks off and on while staged: the block stays, a click works.
    r.automatic = false
    m.automaticChanged()
    precondition(m.phase.held && m.heldBlock && !m.pending && r.clock.pending == 0)
    r.automatic = true
    m.automaticChanged()
    precondition(m.pending)
    r.snapshot.answer = true
    m.reevaluate()
    r.automatic = false
    m.automaticChanged()
    m.click()
    r.snapshot.answer = false
    m.reevaluate()
    r.clock.advance(1.1)
    precondition(r.blockCalls == 1 && m.phase == .restarting(o))
    // The watchdog brings it back to held; nothing stays in restarting or downloading.
    r.clock.advance(15.1)
    precondition(m.phase == .ready(o, held: true))
    // Skip and Dismiss, each no-update reason, a transport failure.
    let s = UpdateRig()
    defer { s.done() }
    s.automatic = false
    for reason in 1...5 {
        s.model.found(s.offer)
        s.model.notFound(reason: reason)
        precondition(s.model.phase == .idle && s.store.offer == nil, "no-update reason \(reason) clears the offer")
    }
    s.model.found(s.offer)
    s.model.notFound(reason: 0)
    precondition(s.model.phase == .available(s.offer), "an unknown reason keeps it")
    s.model.aborted("SUSparkleErrorDomain 2001 < SUSparkleErrorDomain 2001 < SUSparkleErrorDomain 2001 < NSURLErrorDomain -1004 < kCFErrorDomainCFNetwork -1004")
    precondition(s.model.phase == .available(s.offer) && s.store.offer == s.offer, "a transport failure keeps the offer")
    s.model.choice(.dismiss, offer: s.offer)
    precondition(s.model.phase == .available(s.offer))
    s.model.choice(.skip, offer: s.offer)
    precondition(s.model.phase == .idle && s.store.offer == nil)
    // 1001 is "no update", never a failure: the abort that comes with it records nothing.
    let n = UpdateRig()
    defer { n.done() }
    n.model.aborted("SUSparkleErrorDomain 1001")
    precondition(n.model.lastCheck == nil)
    n.model.notFound(reason: 1)
    precondition(n.model.lastCheck?.result == .noUpdate)
    print("PASS terminal transitions: cancel, failure, clean end, dismissed extraction, aborts, rejection, switches off and on while staged, watchdog, skip, dismiss, every no-update reason and a transport failure end where 3.2 says")
}

// MARK: - Indicator (U15 to U18, U51)

@MainActor
func indicatorTests() {
    let r = UpdateRig()
    defer { r.done() }
    let m = r.model, o = r.offer
    // Automatic on: nothing shown or stored before Sparkle staged it.
    m.found(o)
    m.willDownload(o)
    m.extracted(o)
    precondition(m.phase == .idle && r.store.offer == nil && !m.phase.showsUpdate)
    r.stage()
    precondition(m.phase.showsUpdate && r.store.offer == o)
    // Held: the control stays enabled whatever Sparkle's canCheckForUpdates says (M0 item 3).
    m.canCheck = false
    precondition(m.actionable)
    // The Downloaded stage alone never shows ready.
    let d = UpdateRig()
    defer { d.done() }
    d.model.showing(d.offer, stage: .downloaded, handled: false, userInitiated: false)
    precondition(d.model.phase == .available(d.offer))
    d.model.click()
    precondition(d.checks == 1, "an update left from an earlier run: Sparkle's window")
    // Automatic off: found shows it; a lower signed build replaces an unstaged offer.
    let off = UpdateRig()
    defer { off.done() }
    off.automatic = false
    off.model.found(off.offer)
    let lower = UpdateOffer(build: 7, version: "1.0.2", critical: true, found: off.date)
    let higher = UpdateOffer(build: 9, version: "1.0.4", critical: false, found: off.date)
    off.model.found(higher)
    precondition(off.model.phase == .available(higher) && off.store.offer == higher)
    off.model.found(lower)
    precondition(off.model.phase == .available(lower) && off.store.offer == lower, "follows a signed rollback")
    // Turning automatic install on while available downloads now, only without a session.
    off.automatic = true
    off.session = true
    off.model.automaticChanged()
    precondition(off.backgroundChecks == 0)
    off.session = false
    off.model.automaticChanged()
    precondition(off.backgroundChecks == 1)
    // Remembered across a relaunch; cleaned in init when installed or superseded by the running build.
    off.relaunch()
    precondition(off.model.phase == .available(lower))
    off.relaunch(running: 7)
    precondition(off.model.phase == .idle && off.store.offer == nil)
    // rejectedBuild: refused for scheduled checks only, retried on a click, cleared by a higher
    // build, by installing it, and after seven days.
    let rj = UpdateRig()
    defer { rj.done() }
    rj.model.found(rj.offer)
    rj.model.aborted("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 10 < SUSparkleErrorDomain 3002 < SUSparkleErrorDomain 3002 signature")
    precondition(rj.model.rejected?.build == 7 && !rj.model.phase.showsUpdate)
    precondition(!rj.model.shouldProceed(build: 7, background: true) && rj.model.shouldProceed(build: 7, background: false))
    precondition(rj.model.shouldProceed(build: 8, background: true))
    rj.date = rj.date.addingTimeInterval(UpdateStore.rejectedFor + 1)
    precondition(rj.model.shouldProceed(build: 7, background: true), "expires after 7 days")
    rj.date = rj.date.addingTimeInterval(-UpdateStore.rejectedFor - 1)
    rj.model.found(UpdateOffer(build: 8, version: "1.0.3", critical: false, found: rj.date))
    precondition(rj.model.rejected == nil && rj.store.rejected == nil, "a higher build clears it")
    rj.model.aborted("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 3002 signature")
    rj.relaunch(running: 8)
    precondition(rj.model.rejected == nil, "installing that build clears it")
    let old = UpdateRig { defaults in
        UpdateStore(defaults: defaults).rejected = RejectedBuild(build: 9, date: Date(timeIntervalSince1970: 1_800_000_000 - UpdateStore.rejectedFor - 5))
    }
    defer { old.done() }
    precondition(old.model.rejected == nil, "7 days old: dropped at launch")
    // A feed rejection never stores a rejected build.
    let feed = UpdateRig()
    defer { feed.done() }
    feed.model.aborted("SUSparkleErrorDomain 1000 < SUSparkleErrorDomain 3002 signature")
    precondition(feed.model.rejected == nil && feed.model.lastCheck?.result == .feedRejected)
    // Installed: the first launch on the new build shows nothing and says so (U17).
    let prepare = { (defaults: UserDefaults) in
        let store = UpdateStore(defaults: defaults)
        store.offer = UpdateOffer(build: 7, version: "1.0.2", critical: false, found: Date())
        store.installing = UpdateInstalling(from: 6, to: 7, version: "1.0.2")
    }
    let inst = UpdateRig(running: 7, prepare: prepare)
    defer { inst.done() }
    precondition(inst.model.phase == .idle && !inst.model.phase.showsUpdate && inst.model.lastCheck?.result == .installed)
    precondition(UpdateCopy.status(inst.model.state, now: inst.date).hasPrefix("Updated to 1.0.2"))
    // An install that did not happen (still the old build after quitting) says so.
    let failed = UpdateRig(running: 6, prepare: prepare)
    defer { failed.done() }
    precondition(failed.model.phase.offer?.build == 7 && failed.model.lastCheck?.result == .installFailed)
    print("PASS indicator: silent until staged with automatic install, shown at once without it, a held control ignores canCheck, Downloaded is not ready, offers follow the feed and survive relaunch, rejected builds expire and clear, installed shows nothing")
}

// MARK: - Probe and listeners (U13, lead round 3)

@MainActor
func probeTests() {
    // Nothing staged: no timer, no observer, no read.
    let idle = UpdateRig()
    defer { idle.done() }
    for _ in 0..<5 { idle.model.reevaluate() }
    precondition(idle.clock.pending == 0 && !idle.watching && idle.micReads == 0 && idle.overlayReads == 0)
    // Staged with a window open and no Skydive: window observers only, no probe.
    let window = UpdateRig()
    defer { window.done() }
    window.snapshot.windows = [.other]
    window.stage()
    precondition(window.watching && !window.model.probeRunning && window.clock.repeating == 0, "a window that stays open runs no probe")
    // Lead round 3, regression: monitoring off, Settings open, Skydive's panel shown then
    // hidden, Settings closed within 30 minutes: no install.
    let r = UpdateRig()
    defer { r.done() }
    r.snapshot.skydive = true
    r.lastSeen = r.clock.now - 7200
    r.snapshot.windows = [.settings]
    r.stage()
    precondition(r.model.probeRunning && r.model.blocker == .window, "a Skydive process exists: the probe runs whatever else blocks")
    r.overlay = true
    r.clock.advance(10.5)
    precondition(r.lastSeen == r.clock.now - 0.5 || r.lastSeen! > r.clock.now - 11, "the probe saw the panel")
    r.overlay = false
    r.clock.advance(60)
    r.snapshot.windows = []
    r.snapshot.lastOverlaySeen = r.lastSeen
    r.model.reevaluate()
    precondition(r.model.blocker == .skydiveRecent && r.blockCalls == 0, "closing Settings within 30 minutes installs nothing")
    r.clock.advance(SafeMoment.quietPeriod - 75)
    precondition(r.blockCalls == 0, "not before")
    r.clock.advance(25)
    precondition(r.blockCalls == 1, "after 30 quiet minutes it installs")
    // Microphone the remaining blocker: listeners while it lasts; if they cannot report, the
    // probe covers it (Skydive closed), and both stop when it clears.
    let mic = UpdateRig()
    defer { mic.done() }
    mic.microphone = true
    mic.stage()
    precondition(mic.listening && !mic.model.probeRunning && mic.model.blocker == .microphone)
    mic.microphone = false
    mic.model.reevaluate()
    precondition(!mic.listening)
    let deaf = UpdateRig()
    defer { deaf.done() }
    deaf.micReliable = false
    deaf.microphone = true
    deaf.stage()
    precondition(deaf.listening && deaf.model.probeRunning, "no reliable listeners: the probe runs")
    deaf.clock.advance(25)
    precondition(deaf.blockCalls == 0 && deaf.micReads >= 3)
    deaf.microphone = false
    deaf.clock.advance(10.1)
    precondition(!deaf.model.probeRunning && !deaf.listening, "the call ended: the probe and listeners stop")
    deaf.clock.advance(1.1)
    precondition(deaf.blockCalls == 1)
    // A click waiting on Skydive's panel is probed (it cannot get stuck).
    let panel = UpdateRig()
    defer { panel.done() }
    panel.automatic = false
    panel.snapshot.skydive = true
    panel.overlay = true
    panel.stage()
    panel.model.click()
    precondition(panel.model.blocker == .skydiveOverlay && panel.model.probeRunning)
    panel.overlay = false
    panel.clock.advance(10.1)
    panel.clock.advance(1.1)
    precondition(panel.blockCalls == 1, "the panel closed: the click installs without the 30 minutes")
    print("PASS probe: none while nothing waits or a window stays open; runs while a Skydive process exists so the quiet minutes are real; listeners for the microphone and the probe when they fail; a click on the panel is never stuck")
}

// MARK: - Errors (3.6, M0 item 10)

func errorClassTests() {
    let measured: [(String, UpdateResult)] = [
        ("SUSparkleErrorDomain 2001 < SUSparkleErrorDomain 2001 < SUSparkleErrorDomain 2001 < NSURLErrorDomain -1004 < kCFErrorDomainCFNetwork -1004", .offline),
        ("SUSparkleErrorDomain 2001 < SUSparkleErrorDomain 2001 < SUSparkleErrorDomain 2001", .server),
        ("SUSparkleErrorDomain 1000 < SUSparkleErrorDomain 3002 signature", .feedRejected),
        ("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 10 < SUSparkleErrorDomain 3002 < SUSparkleErrorDomain 3002 signature", .updateRejected),
        ("SUSparkleErrorDomain 4005", .installFailed),
        ("SUSparkleErrorDomain 1001", .noUpdate),
        ("SUSparkleErrorDomain 4012", .notWritable),
        ("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 4012", .notWritable),
        ("SUSparkleErrorDomain 4007", .canceled),
        ("SUSparkleErrorDomain 4008", .canceled),
        ("SUSparkleErrorDomain 4004", .installFailed),
        ("SUSparkleErrorDomain 2001 < NSPOSIXErrorDomain 28", .diskFull),
        ("SUSparkleErrorDomain 1002", .server),
        ("SUSparkleErrorDomain 3002", .failed),
        ("SUSparkleErrorDomain 2000", .failed),
        ("", .failed),
    ]
    for (chain, expected) in measured {
        precondition(UpdateErrors.classify(chain) == expected, "\(chain) -> \(expected)")
    }
    print("PASS error chains from M0: offline, 404, bad feed and bad update signatures, installer gone, no update, permissions, cancel, disk full")
}

// MARK: - Migration (U21, U22)

@MainActor
func migrationTests() throws {
    func fixture(_ name: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: "Tests/Fixtures/sparkle-2.9.6-prompt-\(name).plist")
        let data = try Data(contentsOf: url)
        return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
    }
    func run(_ values: [String: Any], completed: Bool = true, upgrading: Bool = false)
        -> (notice: Bool, install: Bool?, checks: Bool?, defaults: UserDefaults, cleanup: () -> Void) {
        let (defaults, cleanup) = scratchDefaults()
        for (key, value) in values { defaults.set(value, forKey: key) }
        if completed { defaults.set(true, forKey: SetupState.completedKey) }
        if upgrading { defaults.set(true, forKey: "setup.upgradingFrom04") }
        let notice = UpdateStore(defaults: defaults).migrate()
        return (notice, defaults.object(forKey: UpdateStore.installKey) as? Bool, defaults.object(forKey: UpdateStore.checksKey) as? Bool, defaults, cleanup)
    }
    let info: [String: Any] = [UpdateStore.checksKey: true, UpdateStore.installKey: true]
    // Check with the box ticked: already on, nothing changes, no note.
    var r = run(try fixture("check-ticked"))
    precondition(!r.notice && r.install == true && r.checks == true); r.cleanup()
    // Check with the box unticked: turned on once, the note shows.
    r = run(try fixture("check-unticked"))
    precondition(r.notice && r.install == true && r.checks == true && UpdatePreferences(defaults: r.defaults, info: info).automatic)
    // A second launch changes nothing; turning it off later sticks.
    r.defaults.set(false, forKey: UpdateStore.installKey)
    precondition(!UpdateStore(defaults: r.defaults).migrate() && r.defaults.bool(forKey: UpdateStore.installKey) == false); r.cleanup()
    // Don't Check: nothing changes, no note; automatic install stays effectively off.
    r = run(try fixture("dont-check"))
    precondition(!r.notice && r.install == nil && r.checks == false && !UpdatePreferences(defaults: r.defaults, info: info).automatic); r.cleanup()
    // Prompt never shown (one 1.0.0 launch): absent keys need no write; Info.plist turns both
    // on, which is a move from off to on: the note shows.
    r = run(try fixture("never-shown"))
    precondition(r.notice && r.install == nil && r.checks == nil && UpdatePreferences(defaults: r.defaults, info: info).automatic); r.cleanup()
    // Fresh install: nothing written but the marker, no note (the Setup Guide asks).
    r = run([:], completed: false)
    precondition(!r.notice && r.install == nil && r.defaults.integer(forKey: UpdateStore.migratedKey) == 1); r.cleanup()
    // A 0.4 upgrade that has not finished the 1.0 setup chooses in the guide.
    r = run(["SUHasLaunchedBefore": true], completed: false, upgrading: true)
    precondition(!r.notice); r.cleanup()
    // A 1.0.0 install that skipped setup is an existing install.
    r = run(try fixture("check-unticked").merging(["setup.dismissed": true]) { $1 }, completed: false)
    precondition(r.notice); r.cleanup()
    // The note shows exactly while it applies, until Settings is opened and closed.
    let rig = UpdateRig { defaults in
        defaults.set(true, forKey: SetupState.completedKey)
        defaults.set(false, forKey: UpdateStore.installKey)
        defaults.set(true, forKey: UpdateStore.checksKey)
        _ = UpdateStore(defaults: defaults).migrate()
    }
    defer { rig.done() }
    precondition(rig.model.notice)
    rig.model.noticeSeen()
    precondition(rig.model.notice, "stays while Settings is open")
    rig.model.settingsClosed()
    precondition(!rig.model.notice && !rig.store.notice)
    rig.relaunch()
    precondition(!rig.model.notice)
    print("PASS migration from 1.0.0 with Sparkle's real prompt outcomes: ticked, unticked, Don't Check, never shown, fresh, 0.4 upgrade, skipped setup, second run, turned off later; the note shows once (U21, U22)")
}

// MARK: - Key registry (U24)

@MainActor
func keyRegistryTests() {
    // 1.0.0's keys keep their names and meaning; the new ones are exactly these.
    let new = Set(UpdateStore.keys + [AlwaysOn.micOverrideKey])
    precondition(new == ["updates.offer", "updates.rejectedBuild", "updates.installing", "updates.migratedTo", "updates.notice",
                         "updates.lastCheck", "updates.whatsNew", "updates.lastVersion", "updates.showAfterUpdate", "autoStart.micOverride"])
    precondition(UpdateStore.keys.allSatisfy { $0.hasPrefix("updates.") })
    let old = ["setup.completed", "setup.dismissed", "setup.upgradingFrom04", "history.enabled", "autoStart.enabled", "autoStart.latch",
               "autoStart.pauseForMic", "autoStart.micAllowedApps", "autoStart.micAllowedNames", "autoStart.outputNames",
               "autoStart.approvedOutputUIDs", "history.keepDays", "loginItem.offered", "speed", "appearance", "shortcuts", "welcomed",
               SkydiveCompatibility.dismissedKey]
    precondition(new.isDisjoint(with: old))
    precondition(SetupState.completedKey == "setup.completed" && SetupState.historyEnabledKey == "history.enabled"
                 && GeneralSettings.autoStartKey == "autoStart.enabled" && GeneralSettings.loginOfferedKey == "loginItem.offered")
    // autoStart.micOverride holds the Skydive process identity only.
    let data = try! JSONEncoder().encode(SkydiveProcess(pid: 4242, started: 77))
    let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    precondition(Set(object.keys) == ["pid", "started"])
    print("PASS key registry: 1.0.0's keys unchanged, new keys exactly updates.* and autoStart.micOverride, which holds no text (U24)")
}

// MARK: - The Setup Guide's fourth toggle (U28)

@MainActor
func setupToggleTests() {
    let (defaults, cleanup) = scratchDefaults()
    defer { cleanup() }
    let info: [String: Any] = [UpdateStore.checksKey: true, UpdateStore.installKey: true]
    let switches = UpdatePreferences(defaults: defaults, info: info)
    let settings = GeneralSettings(defaults: defaults, login: FakeLogin(), needsMove: { false }, updates: switches)
    let guide = SetupGuideModel(defaults: defaults, general: settings)
    guide.voiceReady = { true }
    guide.checkPermission = { true }
    precondition(guide.installUpdates, "shows what is in effect")
    // Untouched: Done writes nothing.
    guide.finish()
    precondition(defaults.object(forKey: UpdateStore.installKey) == nil && defaults.object(forKey: UpdateStore.checksKey) == nil)
    // Flipped off: applied at Done.
    defaults.set(false, forKey: SetupState.completedKey)
    guide.loadChoices()
    guide.installUpdates = false
    guide.finish()
    precondition(defaults.object(forKey: UpdateStore.installKey) as? Bool == false && !settings.installUpdates)
    // Flipped, then changed in Settings meanwhile: Settings wins (INS-05).
    defaults.set(false, forKey: SetupState.completedKey)
    guide.loadChoices()
    guide.installUpdates = true
    settings.installUpdates = false
    settings.installUpdates = true
    settings.installUpdates = false
    guide.finish()
    precondition(!settings.installUpdates && !guide.installUpdates, "a newer change in Settings wins")
    // On with daily checks off: both turn on.
    defaults.set(false, forKey: SetupState.completedKey)
    settings.checkDaily = false
    guide.loadChoices()
    precondition(!guide.installUpdates, "off while checks are off")
    guide.installUpdates = true
    var appliedBeforeComplete = false
    guide.didComplete = { appliedBeforeComplete = switches.automatic }
    guide.finish()
    precondition(settings.checkDaily && settings.installUpdates && appliedBeforeComplete, "applied before didComplete starts the updater")
    print("PASS Setup Guide's fourth toggle: shows what is in effect, applies only when flipped, a change in Settings wins, applied before the updater starts (U28)")
}

// MARK: - Copy (3.4)

@MainActor
func copyTests() {
    let o = UpdateOffer(build: 7, version: "1.0.2", critical: false, found: Date())
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var s = UpdateModelState()
    precondition(UpdateCopy.menuTitle(s) == "Check for Updates…" && UpdateCopy.footerTitle(s) == "Check for Updates")
    precondition(UpdateCopy.status(s, now: now) == "Not checked yet.")
    s.phase = .available(o)
    precondition(UpdateCopy.menuTitle(s) == "Update to 1.0.2…" && UpdateCopy.footerTitle(s) == "Update to 1.0.2")
    s.phase = .ready(o, held: true)
    precondition(UpdateCopy.status(s, now: now) == "Update ready: 1.0.2." && UpdateCopy.accessibilityLabel(s) == "Update Skydive Voice to 1.0.2")
    precondition(UpdateCopy.accessibilityHint(s) == "Restarts Skydive Voice in a few seconds. Your settings stay.")
    s.phase = .ready(UpdateOffer(build: 7, version: "1.0.2", critical: true, found: now), held: true)
    precondition(UpdateCopy.accessibilityHint(s).hasSuffix("Important fix.") && UpdateCopy.help(s).hasSuffix("Important fix."))
    s.phase = .downloading(o)
    precondition(UpdateCopy.menuTitle(s) == "Downloading 1.0.2…")
    s.phase = .restarting(o)
    precondition(UpdateCopy.menuTitle(s) == "Restarting…")
    s.phase = .ready(o, held: true)
    s.clickPending = true
    let reasons: [(UpdateBlocker, String, String)] = [
        (.answer, "Updating after this answer…", "Updates after this answer"),
        (.skydiveOverlay, "Updating when Skydive’s panel closes…", "Updates when Skydive’s panel closes"),
        (.microphone, "Updating when the microphone is free…", "Updates when the microphone is free"),
        (.setupGuide, "Updating when setup is closed…", "Updates when setup is closed"),
        (.window, "Updating when the other window closes…", "Updates when the other window closes"),
        (.modal, "Updating when the other window closes…", "Updates when the other window closes"),
        (.voiceFiles, "Updating when the voice files are ready…", "Updates when the voice files are ready"),
        (.menu, "Updating when the menu closes…", "Updates when the menu closes"),
        (.recording, "Updating when shortcut recording ends…", "Updates when shortcut recording ends"),
        (.notWritable, "Updating when the app folder is writable…", "Updates when the app folder is writable"),
    ]
    for (blocker, menu, footer) in reasons {
        s.blocker = blocker
        precondition(UpdateCopy.menuTitle(s) == menu && UpdateCopy.footerTitle(s) == footer, "\(blocker)")
    }
    // "You have the latest version" only after a check that found nothing.
    var t = UpdateModelState()
    let results: [UpdateResult] = [.offline, .server, .feedRejected, .updateRejected, .diskFull, .notWritable, .canceled, .installFailed, .failed, .installed]
    for result in results {
        t.lastCheck = UpdateCheckRecord(date: now, result: result, version: "1.0.1")
        precondition(!UpdateCopy.status(t, now: now).contains("latest"), "\(result)")
    }
    t.lastCheck = UpdateCheckRecord(date: now, result: .noUpdate)
    precondition(UpdateCopy.status(t, now: now).hasPrefix("Checked today at ") && UpdateCopy.status(t, now: now).hasSuffix("You have the latest version."))
    t.lastCheck = UpdateCheckRecord(date: now.addingTimeInterval(-86_400), result: .noUpdate)
    precondition(UpdateCopy.status(t, now: now).hasPrefix("Checked yesterday at "))
    t.lastCheck = UpdateCheckRecord(date: now, result: .offline)
    precondition(UpdateCopy.status(t, now: now) == "Last check didn’t work: no internet connection.")
    t.lastCheck = UpdateCheckRecord(date: now, result: .updateRejected)
    precondition(UpdateCopy.status(t, now: now) == "An update was rejected because its signature didn’t match. You still have the version that works.")
    t.phase = .ready(o, held: true)
    t.lastInstallFailed = true
    precondition(UpdateCopy.status(t, now: now) == "The last update didn’t install. Choose Update to try again.")
    t.attempts = 2
    precondition(UpdateCopy.status(t, now: now) == "Update ready: 1.0.2. It installs the next time Skydive Voice quits or restarts.")
    // No em dash and no hype anywhere in what the controls can show.
    var all = [UpdateCopy.check, UpdateCopy.checkHelp, UpdateCopy.unavailableHelp, UpdateCopy.updateHelp, UpdateCopy.notice,
               UpdateCopy.checksTitle, UpdateCopy.installTitle, UpdateCopy.installHint, UpdateCopy.checksOffHint]
    for blocker in UpdateBlocker.allCases { all.append(UpdateCopy.reason(blocker)) }
    for result in results + [.noUpdate] {
        t = UpdateModelState(); t.lastCheck = UpdateCheckRecord(date: now, result: result); all.append(UpdateCopy.status(t, now: now))
        all.append(UpdateCopy.result(result))
    }
    precondition(all.allSatisfy { !$0.contains("—") && !$0.contains("–") }, "no dashes")
    precondition(UpdateCopy.installHint.contains("Quitting Skydive Voice also installs an update that is ready"))
    print("PASS copy: menu, footer, waiting reasons, status lines, VoiceOver text and critical hint as in 3.4; the latest version only after a successful check; no dashes")
}

// MARK: - Icon (3.4)

@MainActor
func iconTests() {
    for (plain, badged) in [(VoiceIcon.outline, VoiceIcon.outlineBadged), (VoiceIcon.filled, VoiceIcon.filledBadged)] {
        precondition(badged.isTemplate && badged.size == NSSize(width: 21, height: 18) && plain.size == badged.size)
        precondition(badged.accessibilityDescription == "Skydive Voice, update available" && plain.accessibilityDescription == "Skydive Voice")
        func pixels(_ image: NSImage) -> [UInt8] {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 42, pixelsHigh: 36, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 42 * 4, bitsPerPixel: 32)!
            rep.size = NSSize(width: 21, height: 18)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: 21, height: 18))
            NSGraphicsContext.restoreGraphicsState()
            return Array(UnsafeBufferPointer(start: rep.bitmapData, count: 42 * 36 * 4))
        }
        let a = pixels(plain), b = pixels(badged)
        var changed = 0
        for y in 0..<36 { for x in 0..<42 where a[(y * 42 + x) * 4 + 3] != b[(y * 42 + x) * 4 + 3] {
            changed += 1
            // Rows count from the top: the dot sits in the top right quarter.
            precondition(x >= 26 && y <= 16, "badge pixel outside the top right at \(x),\(y)")
        } }
        precondition(changed > 20, "the dot is drawn")
    }
    precondition(VoiceIcon.icon(filled: true, badge: true) === VoiceIcon.filledBadged && VoiceIcon.icon(filled: false, badge: false) === VoiceIcon.outline)
    print("PASS badged menu bar icons: template images, 21x18, differ from the plain ones only at the top right, with their own VoiceOver text")
}

// MARK: - Session allowance survives a relaunch (U14)

@MainActor
func micOverrideTests() {
    let rig = Rig()
    defer { rig.done() }
    rig.settings.approve(rig.output!)
    rig.launch()
    rig.defaults.set(true, forKey: SetupState.completedKey)
    rig.always.defaultsChanged()
    let call = [InputActivity.Entry(object: 3, pid: 999_999, bundle: "us.zoom.xos", capturing: true)]
    rig.always.micEntries = { call }
    precondition(!rig.always.automaticAllowed() && rig.always.micMessage != nil)
    rig.always.allowMicAnyway(shown: "Zoom")
    precondition(rig.always.automaticAllowed())
    let stored = rig.defaults.data(forKey: AlwaysOn.micOverrideKey).map(AlwaysOn.decodeOverride)
    precondition(stored == [SkydiveProcess(pid: 999_999, started: 0)], "stored as the call process identity (Astra 4)")
    // An update's relaunch: a new controller with the same Skydive process keeps the allowance.
    let again = AlwaysOn(settings: rig.settings, archive: rig.archive)
    again.watcher.find = { rig.running }
    again.locked = { false }
    again.output = { rig.output }
    again.micEntries = { call }
    again.install()
    precondition(again.automaticAllowed(), "kept across a relaunch")
    // Skydive quits: the allowance and its record go.
    rig.running = nil
    again.watcher.refresh()
    precondition(rig.defaults.data(forKey: AlwaysOn.micOverrideKey) == nil)
    again.watcher.stop()
    print("PASS Allow anyway for this session survives a relaunch for the same call and Skydive process and ends with Skydive (U14)")
    overlayStampTests()
}

/// lastOverlaySeen (U10): a new Skydive process, a verified overlay and the standby probe's
/// sighting each restart the quiet minutes.
@MainActor
func overlayStampTests() {
    let rig = Rig()
    defer { rig.done() }
    var t = 100.0
    rig.always.clock = { t }
    rig.running = nil
    rig.launch()
    precondition(rig.always.lastOverlaySeen == nil)
    t = 200
    rig.running = SkydiveProcess(pid: 5000, started: 1)
    rig.always.watcher.refresh()
    precondition(rig.always.lastOverlaySeen == 200, "a new Skydive process starts the quiet minutes")
    t = 300
    rig.running = SkydiveProcess(pid: 5001, started: 2)
    rig.always.watcher.refresh()
    precondition(rig.always.lastOverlaySeen == 300, "another new pid restarts them")
    t = 400
    rig.always.overlayVerified()
    precondition(rig.always.lastOverlaySeen == 400)
    t = 500
    rig.overlay = true
    rig.always.probeTick()
    precondition(rig.always.lastOverlaySeen == 500)
    print("PASS Skydive's quiet minutes restart with a new process, a verified overlay and the probe's sighting (U10)")
}

// MARK: - Rehearsal and release script pieces (U39, U2, U42)

/// Runs a command and returns its exit status and output.
private func run(_ path: String, _ arguments: [String]) -> (Int32, String) {
    let process = Process(), out = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = out
    process.standardError = out
    try? process.run()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
}

func updateScriptTests() throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appendingPathComponent("skydive-voice-update-scripts-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: folder) }
    func lib(_ command: String) -> (Int32, String) {
        run("/bin/bash", ["-c", "set -euo pipefail; source scripts/rehearsal-lib.sh; \(command)"])
    }
    func port() -> Int {
        Int(run("/usr/bin/python3", ["-c", "import socket; s=socket.socket(); s.bind(('127.0.0.1',0)); print(s.getsockname()[1])"]).1)!
    }
    // Two servers: stopping one stops exactly it (its pid is Python's own), never the other
    // port's, and nothing is left afterwards (U39).
    let a = port(), b = port(), c = a * 10 + 1
    let started = lib("""
        start_server \(a) '\(folder.path)' '\(folder.path)/a.log'; first=$server_pid
        start_server \(b) '\(folder.path)' '\(folder.path)/b.log'; second=$server_pid
        [[ "$(ps -o command= -p $first)" == *"http.server \(a) --bind 127.0.0.1"* ]] || { echo notpython; exit 1; }
        stop_server $first \(a) || { echo stuck; exit 1; }
        server_running \(b) || { echo other-port-stopped; exit 1; }
        ! server_running \(c) || { echo substring; exit 1; }
        stop_server $second \(b) || { echo stuck2; exit 1; }
        ! server_running \(a) && ! server_running \(b) && echo clean
        """)
    precondition(started == (0, "clean"), "servers: \(started.1)")
    precondition(lib("server_running 'not a port'").0 != 0)
    // Set-or-Add for Info.plist keys a copy changes.
    let info = folder.appendingPathComponent("Info.plist")
    try PropertyListSerialization.data(fromPropertyList: ["SUEnableAutomaticChecks": true], format: .xml, options: 0).write(to: info)
    precondition(lib("plist_set '\(info.path)' SUEnableAutomaticChecks bool false && plist_set '\(info.path)' SVUpdateRehearsal bool true").0 == 0)
    let values = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as! [String: Any]
    precondition(values["SUEnableAutomaticChecks"] as? Bool == false && values["SVUpdateRehearsal"] as? Bool == true)
    // The packaged plist must turn on daily checks and automatic install (U2, U20).
    let app = folder.appendingPathComponent("Fixture.app/Contents", isDirectory: true)
    try manager.createDirectory(at: app, withIntermediateDirectories: true)
    let canonical = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: "Info.plist")), format: nil) as! [String: Any]
    precondition(canonical["CFBundleShortVersionString"] as? String == "1.0.1" && canonical["CFBundleVersion"] as? String == "6")
    func plistCheck(_ change: (inout [String: Any]) -> Void) -> Int32 {
        var copy = canonical
        change(&copy)
        try! PropertyListSerialization.data(fromPropertyList: copy, format: .xml, options: 0).write(to: app.appendingPathComponent("Info.plist"))
        return run("scripts/check-release-plist.sh", [app.deletingLastPathComponent().path, "1.0.1", "6",
                                                      canonical["SUPublicEDKey"] as! String, canonical["SUFeedURL"] as! String]).0
    }
    precondition(plistCheck { _ in } == 0, "the repository's Info.plist passes")
    for key in ["SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "SUScheduledCheckInterval"] {
        precondition(plistCheck { $0[key] = nil } != 0, "missing \(key) fails")
    }
    precondition(plistCheck { $0["SUAutomaticallyUpdate"] = false } != 0 && plistCheck { $0["SUScheduledCheckInterval"] = 3600 } != 0)
    // What an update must keep: a changed preference fails unless allowed or expected; History,
    // modes and voice files must match.
    let support = folder.appendingPathComponent("support", isDirectory: true)
    try manager.createDirectory(at: support.appendingPathComponent("Models"), withIntermediateDirectories: true)
    try Data("voice".utf8).write(to: support.appendingPathComponent("Models/x.bin"))
    let prefs = folder.appendingPathComponent("prefs.plist")
    func snap(_ values: [String: Any], _ name: String) {
        try! PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: prefs)
        precondition(run("/usr/bin/python3", ["scripts/rehearsal-state.py", "snapshot", prefs.path, support.path, folder.appendingPathComponent(name).path]).0 == 0)
    }
    snap(["speed": 1.35, "SUAutomaticallyUpdate": false], "before.json")
    snap(["speed": 1.35, "SUAutomaticallyUpdate": true, "updates.migratedTo": 1], "after.json")
    let before = folder.appendingPathComponent("before.json").path, after = folder.appendingPathComponent("after.json").path
    let diff = { (extra: [String]) in run("/usr/bin/python3", ["scripts/rehearsal-state.py", "diff", before, after] + extra).0 }
    precondition(diff([]) != 0, "unexpected changes fail")
    precondition(diff(["--allow", "updates.migratedTo", "--expect", "SUAutomaticallyUpdate=true"]) == 0)
    precondition(diff(["--allow", "updates.migratedTo", "--expect", "SUAutomaticallyUpdate=false"]) != 0, "an expectation that does not hold fails")
    try Data("other".utf8).write(to: support.appendingPathComponent("Models/x.bin"))
    snap(["speed": 1.35, "SUAutomaticallyUpdate": true, "updates.migratedTo": 1], "after.json")
    precondition(diff(["--allow", "updates.migratedTo", "--allow", "SUAutomaticallyUpdate"]) != 0, "changed voice files fail")
    print("PASS rehearsal pieces: servers stopped by their own pid, never another port's, none left; Set-or-Add plist edits; the release plist requires the new update keys; the kept-state diff")
}
