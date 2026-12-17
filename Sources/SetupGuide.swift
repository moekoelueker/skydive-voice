import AppKit
import Combine
import SwiftUI

/// The guide's Try it step watches for one real marked answer through this. The
/// implementation must be user-initiated and foreground-only: a silent baseline, then
/// exactly one final callback on the main queue (the first newly recognized marked answer,
/// or the timeout), no automatic mode, no speech of its own, and full teardown on
/// cancel or timeout. `onUnmarked` may come once before that, while the watch goes on: an
/// answer without the marker stayed on screen for a few seconds. `onTimeout` carries the
/// reason when the observer knows it (Screen Recording stopped working); nil means nothing
/// came, and the guide finds out why. The live implementation is SetupObserverAdapter
/// (SetupObserver.swift).
@MainActor
protocol SetupObserving: AnyObject {
    func start(onAnswer: @escaping (String) -> Void, onUnmarked: @escaping () -> Void,
               onTimeout: @escaping (TryItProblem?) -> Void)
    func cancel()
}

/// Why Try it heard nothing, checked in this order.
enum TryItProblem: Equatable {
    case permission, noVoice, notInstalled, notRunning, noOverlay, noMarker
}

/// First-run setup. SetupState owns the shared keys: the step is saved on every change
/// so the guide resumes after macOS relaunches the app for Screen Recording, and
/// `completed` is set only by Done once the voice and the permission are in place.
@MainActor
final class SetupGuideModel: ObservableObject {
    enum Step: Int, CaseIterable {
        case move, welcome, voice, permission, instructions, test, tryIt, done
        var title: String {
            switch self {
            case .move: return "Move"
            case .welcome: return "Welcome"
            case .voice: return "Voice"
            case .permission: return "Permission"
            case .instructions: return "Instructions"
            case .test: return "Test"
            case .tryIt: return "Try it"
            case .done: return "Done"
            }
        }
    }
    /// Try it's states. `heard` is "Answer seen": the marked answer was recognized. `spoken` is
    /// "Voice confirmed": its audio really played on the output (Speech's audible event, or the
    /// person's "I heard it" when playback could not be confirmed). `unmarked`: still listening,
    /// but an answer without the marker stayed on screen, so the step already says why.
    enum TryIt: Equatable {
        case idle, watching, unmarked
        case heard(String, spoken: Bool)
        case problem(TryItProblem)
    }
    /// A sample or Try it answer the guide asked to play (its Speech ticket), bound to
    /// the output it was asked for. `approves` is true only for outputs known to be
    /// headphones on the Test step, and for the Try it button that names the output.
    /// Approval happens once this exact request is heard on that output, never earlier.
    struct GuidePlay: Equatable {
        let ticket: Int
        let uid: String?
        let approves: Bool
        let tryIt: Bool
    }

    /// Finish later closes the guide without completing it. It stays closed at launch after that.
    static let dismissedKey = "setup.dismissed"
    /// ScreenCaptureKit listed the screen for this app in an earlier run of the Permission step:
    /// the switch was on. Still off after the relaunch, that points to an older copy's switch.
    static let screenSeenKey = "setup.screenSeenOn"
    /// Decided once on the first 1.0 launch: this Mac ran 0.4 before.
    static let upgradingKey = "setup.upgradingFrom04"
    /// Preferences only 0.4 wrote.
    static let legacyKeys = ["speed", "appearance", "shortcuts", "welcomed"]

    /// The Permission step, worked out from the checks below (access).
    enum Access: Equatable {
        /// Not asked yet: the Allow button.
        case notAsked
        /// Asked in this run: the step checks by itself while it is on screen.
        case waiting
        /// macOS lists the screen for this app, but this run only sees it after a relaunch.
        case relaunchNeeded
        /// Asked in an earlier run and still off after the relaunch: most likely the switch in
        /// System Settings belongs to an older copy (another signature), so the step offers a reset.
        case stale
        case granted
    }
    /// What "Check again" or the reset found, shown under the step's buttons.
    enum CheckResult: Equatable { case on, onAfterRelaunch, stillOff, resetDone, resetFailed }

    @Published private(set) var step: Step = .welcome
    @Published var permission = false
    /// Asked macOS for Screen Recording in this run of the app.
    @Published var askedPermission = false
    /// Asked in an earlier run (SetupState.screenAskedKey): the relaunch has happened since.
    @Published var askedEarlier = false
    /// The switch was seen on in an earlier run (screenSeenKey). With access still off, the reset
    /// is the step's main action; without it, turning the switch on in System Settings is.
    @Published var seenEarlier = false
    /// ScreenCaptureKit lists the screen while the preflight still says no.
    @Published var probeGranted = false
    /// "Check again" is running: the button reads "Checking…" for a moment.
    @Published var checking = false
    @Published var checkResult: CheckResult?
    @Published var resetting = false
    var access: Access {
        if permission { return .granted }
        if probeGranted { return .relaunchNeeded }
        if askedPermission { return .waiting }
        if askedEarlier { return .stale }
        return .notAsked
    }
    /// Access arrived while the Permission step was on screen: the next tick moves on, after a
    /// second of "Screen Recording is on".
    private(set) var advancePending = false
    private var probeInFlight = false
    private var probeTicks = 0
    @Published var copied = false
    @Published var tested = false
    @Published var tryIt: TryIt = .idle
    /// Try it watches now (no answer yet, with or without an unmarked one on screen).
    var listening: Bool { tryIt == .watching || tryIt == .unmarked }
    @Published private(set) var pendingPlay: GuidePlay?
    /// A Try it answer whose playback ended without confirmed audio (failed, cut off, or audio the
    /// app could not confirm): the step offers "I heard it" for exactly that request and output.
    @Published private(set) var unconfirmedPlay: GuidePlay?
    /// The output Try it's answer last played on, for "Voice confirmed".
    @Published private(set) var playedOn: OutputInfo?
    /// The Try it answer that is playing without a click, until it ends.
    private(set) var automaticTicket: Int?
    /// The output the Try it button names, refreshed while the guide is on screen.
    @Published private(set) var shownOutput: OutputInfo?
    @Published var moveError: String?
    /// A Done-screen switch the person flipped, with the GeneralSettings revision of that
    /// choice when they flipped it. It counts only while nothing else changed the choice
    /// since (Settings, or macOS for Open at login); a newer change wins and the switch shows
    /// it. Untouched switches always show what is in effect, and Done applies only flipped
    /// ones (INS-05).
    struct Choice: Equatable {
        let value: Bool
        let revision: Int
    }
    @Published private var historyChoice: Choice?
    @Published private var loginChoice: Choice?
    @Published private var autoSpeakChoice: Choice?
    @Published private var updatesChoice: Choice?
    private static func current(_ choice: Choice?, _ revision: Int) -> Choice? {
        guard let choice, choice.revision == revision else { return nil }
        return choice
    }
    /// Save history, as the Done screen shows it.
    var history: Bool {
        get { Self.current(historyChoice, general.historyRevision)?.value ?? general.saveHistory }
        set { historyChoice = Choice(value: newValue, revision: general.historyRevision) }
    }
    /// Open at login, as the Done screen shows it.
    var openAtLogin: Bool {
        get { Self.current(loginChoice, general.loginRevision)?.value ?? general.openAtLoginSuggestion }
        set { loginChoice = Choice(value: newValue, revision: general.loginRevision) }
    }
    /// Speak automatically when Skydive opens, as the Done screen shows it.
    var autoSpeak: Bool {
        get { Self.current(autoSpeakChoice, general.autoStartRevision)?.value ?? general.autoStart }
        set { autoSpeakChoice = Choice(value: newValue, revision: general.autoStartRevision) }
    }
    /// Install updates automatically, as the Done screen shows it: on only while daily checks
    /// are on too (U28).
    var installUpdates: Bool {
        get { Self.current(updatesChoice, general.updatesRevision)?.value ?? (general.checkDaily && general.installUpdates) }
        set { updatesChoice = Choice(value: newValue, revision: general.updatesRevision) }
    }
    private var generalChanges: AnyCancellable?
    let upgrading: Bool
    let needsMove: Bool
    /// Settings > General owns what the Done screen offers: automatic start
    /// (autoStart.enabled), Open at login (SMAppService, loginItem.offered) and the
    /// approved outputs. The guide writes through it, so both stay in step.
    let general: GeneralSettings
    /// The current default output, approved by UID after Test or Try it.
    var output: () -> OutputInfo? = { OutputInfo.current() }

    var voiceReady: () -> Bool = { false }
    var checkPermission: () -> Bool = { ScreenAccess.preflight() }
    var askPermission: () -> Bool = { CGRequestScreenCaptureAccess() }
    /// A real ScreenCaptureKit query (ScreenAccess.probe), used only after asking in this run.
    var probeAccess: () async -> Bool = { await ScreenAccess.probe() }
    /// tccutil for this app only (ScreenAccess.reset); reports success on the main queue.
    var resetAccess: (@escaping @MainActor (Bool) -> Void) -> Void = { ScreenAccess.reset($0) }
    /// Privacy & Security > Screen & System Audio Recording.
    var openSettings: () -> Void = { NSWorkspace.shared.open(Links.screenRecording) }
    /// The least time "Checking…" stays on screen, so every click visibly does something.
    var checkPause: Duration = .milliseconds(700)
    var copy: () -> Void = {}
    /// Plays the sample; returns its playback ticket, or nil when nothing started.
    var test: () -> Int? = { nil }
    /// Plays a found answer; returns its playback ticket, or nil when nothing started
    /// (for example while the Mac is locked). `automatic` is true when the answer plays
    /// without a click: the app then treats it as an automatic request (approved output,
    /// call guard listening until it ends and rechecked before every chunk). A click on
    /// the button that names the output is the person's own choice (false), and `output` is
    /// the UID that button named: the answer plays only on that output, never on one the
    /// route moved to in the meantime (FINAL-02). nil for automatic answers.
    var speak: (_ text: String, _ automatic: Bool, _ output: String?) -> Int? = { _, _, _ in nil }
    /// Try it recognized this answer, whether or not it plays: monitoring's record of the same
    /// note is then marked spoken once Try it's playback is heard (AlwaysOn.tryItFound, FINAL-04).
    var found: (String) -> Void = { _ in }
    var outputApproved: () -> Bool = { false }
    /// Whether a found answer may play without a click (the call guard). The button stays.
    var mayAutoPlay: () -> Bool = { true }
    var diagnose: () -> TryItProblem = { .noOverlay }
    var move: () -> Void = {}
    var relaunch: () -> Void = {}
    /// The Move step's Quit: the app delegate's quit, so an update never starts on the way out (U11).
    var quit: () -> Void = { NSApp.terminate(nil) }
    /// Hides the window. Done and Skip both end here.
    var close: () -> Void = {}
    var didComplete: () -> Void = {}
    /// Skip from a copy that may stay (not the disk image): updates can start now.
    var didDismiss: () -> Void = {}
    /// Re-reads the voice files (VoiceInstaller.refresh) while the Voice step is open.
    var refreshVoice: () -> Void = {}
    /// Stops the guide's own request with this ticket if it is still playing (an answer
    /// Try it played by itself, when the guide closes, the Mac locks or data is removed).
    var cancelPlay: (Int) -> Void = { _ in }
    var observer: SetupObserving?
    private let defaults: UserDefaults
    /// This run of the app (SetupState.launch); tests pass their own to stand for a relaunch.
    let launch: String

    init(defaults: UserDefaults = SetupState.defaults, needsMove: Bool = false, general: GeneralSettings,
         launch: String = SetupState.launch) {
        self.defaults = defaults
        self.needsMove = needsMove
        self.general = general
        self.launch = launch
        upgrading = Self.upgrading(defaults)
        loadChoices()
        // The Done screen shows Settings' changes as they happen.
        generalChanges = general.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        outputApproved = { [weak self] in self.map { $0.general.isApproved($0.output()?.uid) } ?? false }
    }

    /// The Done screen's switches start from what is in effect now.
    func loadChoices() {
        general.reload()
        general.refreshLogin()
        historyChoice = nil
        loginChoice = nil
        autoSpeakChoice = nil
        updatesChoice = nil
    }

    // MARK: Shared state

    var completed: Bool { defaults.bool(forKey: SetupState.completedKey) }
    var dismissed: Bool { defaults.bool(forKey: Self.dismissedKey) }
    var requirementsMet: Bool { voiceReady() && permission }

    /// True when this Mac ran 0.4: no 1.0 setup record yet, and a 0.4 preference exists.
    /// Recorded on first look so later 1.0 preferences cannot change the answer.
    static func upgrading(_ defaults: UserDefaults) -> Bool {
        if let known = defaults.object(forKey: upgradingKey) as? Bool { return known }
        let value = defaults.object(forKey: SetupState.completedKey) == nil
            && legacyKeys.contains { defaults.object(forKey: $0) != nil }
        defaults.set(value, forKey: upgradingKey)
        return value
    }

    /// Opens by itself while setup is unfinished and not skipped, and always when the app
    /// must first move to Applications.
    static func opensAtLaunch(_ defaults: UserDefaults, needsMove: Bool) -> Bool {
        needsMove || (!defaults.bool(forKey: SetupState.completedKey) && !defaults.bool(forKey: dismissedKey))
    }

    /// Opening the app again while it runs (Finder, Spotlight, macOS's Quit & Reopen after Screen
    /// Recording, a second copy stepping aside) continues the guide while setup is unfinished and
    /// not skipped, at the step it stopped. Settings only once setup is done or skipped.
    static func reopensGuide(_ defaults: UserDefaults, needsMove: Bool) -> Bool {
        opensAtLaunch(defaults, needsMove: needsMove)
    }

    /// Updates start only from Applications, after setup is done or skipped, so no update
    /// prompt lands in the middle of setup.
    static func startsUpdates(_ defaults: UserDefaults, needsMove: Bool) -> Bool {
        !needsMove && (defaults.bool(forKey: SetupState.completedKey) || defaults.bool(forKey: dismissedKey))
    }

    // A 0.4 upgrade completes like any setup, from Done: never by itself at launch, so
    // the relaunch macOS asks for after Screen Recording resumes the guide at its step
    // and the person still sees History, Open at login and automatic start (R12, R16).

    // MARK: Moving between steps

    /// Where to open: the move gate, the saved step after a relaunch, or the start.
    func begin(fromMenu: Bool = false) {
        permission = checkPermission()
        loadChoices()
        // Asked in another run: the relaunch Screen Recording needs has happened since.
        askedEarlier = defaults.string(forKey: SetupState.screenAskedKey).map { $0 != launch } ?? false
        seenEarlier = defaults.bool(forKey: Self.screenSeenKey)
        if needsMove { show(.move); return }
        if completed { show(fromMenu ? .welcome : .done); return }
        // Reopened from the menu: the person is continuing setup, so an earlier Skip no
        // longer keeps it closed; a Screen Recording relaunch reopens it (REV-12, R16).
        if fromMenu { defaults.removeObject(forKey: Self.dismissedKey) }
        let saved = Step(rawValue: defaults.integer(forKey: SetupState.stepKey)) ?? .welcome
        // Back from the relaunch Screen Recording asks for: with access on, the guide goes on to
        // the next step; without it, the Permission step says what is still missing.
        if saved == .permission && permission { show(.instructions); return }
        show(saved == .move ? .welcome : saved)
    }

    func show(_ next: Step) {
        // Leaving Try it, or coming back to it, starts from a clean slate: no earlier
        // recognized answer is shown again (REV-11).
        if (step == .tryIt) != (next == .tryIt) { clearTryIt(stopAudio: false) }
        // Leaving a step drops any approval still waiting for its audio, and the Permission
        // step's last check result and pending move.
        if next != step {
            pendingPlay = nil
            checkResult = nil
            advancePending = false
        }
        step = needsMove ? .move : next
        shownOutput = output()
        if step != .move { defaults.set(step.rawValue, forKey: SetupState.stepKey) }
        if step == .permission || step == .tryIt || step == .done { permission = checkPermission() }
    }
    func next() { show(Step(rawValue: step.rawValue + 1) ?? .done) }
    func back() { show(Step(rawValue: max(Step.welcome.rawValue, step.rawValue - 1)) ?? .welcome) }

    /// Finish later, or the close button: remember it, keep `completed` false.
    func dismiss() {
        clearTryIt(stopAudio: true)
        guard !needsMove else { close(); return }
        if !completed { defaults.set(true, forKey: Self.dismissedKey) }
        close()
        didDismiss()
    }

    /// Every second while the guide is on screen (SetupGuideWindow owns the timer and
    /// stops it whenever the window is hidden, closed or minimized).
    func tick() {
        switch step {
        case .permission:
            // Access arrived on the last check: move on now, a second later.
            if advancePending && permission { advancePending = false; next(); return }
            refreshPermission()
            // Every other second, ScreenCaptureKit too: it can see a switch turned on since
            // launch even where the preflight only changes after a relaunch.
            probeTicks += 1
            if probeTicks % 2 == 1 { probe() }
        case .voice: refreshVoice()
        case .test: refreshOutput()
        case .tryIt: refreshPermission(); refreshOutput()
        // The Done screen follows the permission, so it shows the three choices once both
        // requirements are met, and "Almost there" again if one goes away.
        case .done: refreshPermission()
        default: break
        }
    }

    /// The Done screen's footer button, bound to what that screen showed when it was drawn
    /// (FINAL-01). With the three choices on screen it is "Done" and completes setup. Without
    /// them it is "Finish later" and only closes the guide, even if the voice or the
    /// permission became ready in the meantime: setup never completes, registers the login
    /// item, arms monitoring or starts saving history from a screen that did not show those
    /// choices.
    func doneAction(choicesShown: Bool) -> () -> Void {
        choicesShown ? { [weak self] in self?.finish() } : { [weak self] in self?.finishLater() }
    }

    /// "Finish later": closes the guide like Skip; setup stays unfinished.
    func finishLater() { dismiss() }

    /// Done: completes setup only when the voice and the permission are in place, then
    /// applies the switches the person flipped here, and only those (INS-05): a choice
    /// changed in Settings (or Open at login in macOS) while the guide was open stays as it
    /// is. Completion comes first: automatic start may arm and the login item may be
    /// registered only once setup is complete (GeneralSettings also refuses both from a
    /// copy that must move first). macOS's login state is read again before deciding.
    /// If a requirement went away since the choices were drawn, nothing completes and the
    /// guide stays open on Done, which now shows what is missing (FINAL-01).
    func finish() {
        permission = checkPermission()
        guard !needsMove else { dismiss(); return }
        guard requirementsMet else { show(.done); return }
        clearTryIt(stopAudio: false)
        general.refreshLogin()
        let history = Self.current(historyChoice, general.historyRevision)?.value
        let login = Self.current(loginChoice, general.loginRevision)?.value
        let autoSpeak = Self.current(autoSpeakChoice, general.autoStartRevision)?.value
        let updates = Self.current(updatesChoice, general.updatesRevision)?.value
        if upgrading { defaults.set(true, forKey: SetupState.migratedFrom04Key) }
        defaults.set(true, forKey: SetupState.completedKey)
        defaults.removeObject(forKey: Self.dismissedKey)
        defaults.removeObject(forKey: SetupState.screenAskedKey)
        defaults.removeObject(forKey: Self.screenSeenKey)
        general.applySetupChoices(history: history, autoStart: autoSpeak, openAtLogin: login, installUpdates: updates)
        historyChoice = nil
        loginChoice = nil
        autoSpeakChoice = nil
        updatesChoice = nil
        close()
        didComplete()
    }

    // MARK: Playback and approval

    /// Test: play the sample. Hearing it on an output known to be headphones approves
    /// that output. Speakers, and any output Core Audio cannot identify as headphones
    /// (Bluetooth and USB devices included), are never approved from here: people nearby
    /// may hear answers, so that takes the explicit question (Try it or the menu) (INS-01).
    func playSample() {
        tested = true
        let current = output()
        shownOutput = current
        guard let ticket = test() else { pendingPlay = nil; return }
        pendingPlay = GuidePlay(ticket: ticket, uid: current?.uid, approves: current?.isPrivate ?? false, tryIt: false)
    }

    /// Speech's per-request events, forwarded by the app. Only the guide's own pending
    /// request counts; anything else playing (History replay, monitoring) never approves.
    func playback(_ event: PlaybackEvent) {
        if case let .ended(request, _) = event, request.id == automaticTicket { automaticTicket = nil }
        guard let play = pendingPlay else { return }
        switch event {
        case .queued: break
        case let .audible(request):
            guard request.id == play.ticket else { return }
            confirm(play)
        case let .ended(request, _):
            // Cancelled, failed, stopped or ended before its audio was confirmed: nothing
            // approved, the button comes back, and Try it offers "I heard it" for this play.
            guard request.id == play.ticket else { return }
            pendingPlay = nil
            if play.tryIt, case .heard(_, false) = tryIt { unconfirmedPlay = play }
        }
    }

    /// The play's audio was confirmed: its output is approved if the play approves it and the
    /// output is still that one, and Try it's answer counts as spoken ("Voice confirmed").
    private func confirm(_ play: GuidePlay) {
        pendingPlay = nil
        unconfirmedPlay = nil
        if play.approves, let uid = play.uid, let current = output(), current.uid == uid { general.approve(current) }
        if play.tryIt, case .heard(let text, _) = tryIt { tryIt = .heard(text, spoken: true) }
    }

    /// "I heard it": the person confirms an answer whose audio the app could not confirm. It
    /// counts exactly like confirmed audio for that request: the output it played on is approved
    /// only if that play approves it (the button that named the output) and it is still the output.
    func heardIt() {
        guard case .heard(_, false) = tryIt, pendingPlay == nil, let play = unconfirmedPlay else { return }
        confirm(play)
    }

    /// Re-reads the current output for the Try it button. Called every second while the
    /// guide is on screen.
    func refreshOutput() {
        let current = output()
        if current != shownOutput { shownOutput = current }
    }

    /// Plays a found answer. `confirmed` is the output the person clicked to approve (playHeard):
    /// it is carried to the playback request, which refuses any other output, and it is the
    /// only output approved once the answer is heard (FINAL-02). The output is never read
    /// again here, so a route change after the click cannot become the approved one.
    private func play(_ text: String, approves: Bool, automatic: Bool, confirmed: String? = nil) {
        unconfirmedPlay = nil
        guard let ticket = speak(text, automatic, confirmed) else {
            pendingPlay = nil
            shownOutput = output()
            return
        }
        playedOn = output()
        pendingPlay = GuidePlay(ticket: ticket, uid: confirmed, approves: approves && confirmed != nil, tryIt: true)
        if automatic { automaticTicket = ticket }
    }

    // MARK: Screen Recording

    /// Reads the preflight. Turning on while the Permission step is on screen moves the guide on
    /// at the next tick.
    func refreshPermission() {
        let was = permission
        permission = checkPermission()
        if permission { probeGranted = false }
        if step == .permission && permission && !was {
            advancePending = true
            ScreenAccess.log.notice("Screen Recording on: the preflight turned true without a relaunch")
        }
    }

    /// The app or the guide's window came forward: check at once, without "Checking…".
    func checkAccess() {
        switch step {
        case .permission: refreshPermission(); probe()
        case .tryIt, .done: refreshPermission()
        default: break
        }
    }

    /// ScreenCaptureKit, only after asking in this run (never before: it could bring up macOS's
    /// request) and only while the preflight says no. After a relaunch the preflight is fresh, so
    /// a step still off then needs no second opinion.
    private func probe() {
        guard askedPermission, !permission, !probeInFlight else { return }
        probeInFlight = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let listed = await self.probeAccess()
            self.probeInFlight = false
            self.noteProbe(listed)
        }
    }
    private func noteProbe(_ listed: Bool) {
        let relaunch = listed && !permission
        if relaunch && !probeGranted {
            ScreenAccess.log.notice("Screen Recording on for ScreenCaptureKit; the preflight still says no until a relaunch")
            // The switch is on: if access is still off after the relaunch, the reset is the fix.
            defaults.set(true, forKey: Self.screenSeenKey)
        }
        probeGranted = relaunch
    }

    func requestPermission() {
        askedPermission = true
        // The step is already saved, so a quit and reopen lands back here, and this run is
        // remembered so the relaunched guide can tell that access is still off.
        defaults.set(launch, forKey: SetupState.screenAskedKey)
        permission = askPermission()
    }
    func openPrivacySettings() { openSettings() }

    /// "Check again": "Checking…" for a moment, then a result line, every time.
    func checkAgain() {
        guard !checking else { return }
        checking = true
        checkResult = nil
        let started = ContinuousClock.now
        refreshPermission()
        // Asked in this run, or in an earlier one (the stale state, or after a reset the person
        // finished by hand in System Settings): the click asks ScreenCaptureKit, so a switch turned
        // on after the relaunch is seen and the step offers the next relaunch (Neon 3 #5).
        let ask = (askedPermission || askedEarlier) && !permission
        Task { @MainActor [weak self] in
            guard let self else { return }
            if ask { self.noteProbe(await self.probeAccess()) }
            let left = self.checkPause - (ContinuousClock.now - started)
            if left > .zero { try? await Task.sleep(for: left) }
            self.checking = false
            guard self.step == .permission else { return }
            self.checkResult = self.permission ? .on : self.probeGranted ? .onAfterRelaunch : .stillOff
        }
    }

    /// The fix for an older copy's switch, only after the person clicked it: macOS forgets this
    /// app's Screen Recording entry (tccutil, this bundle identifier only) and the guide asks
    /// again, so macOS lists this copy and shows its own request with a way to System Settings.
    /// One thing at a time: System Settings does not open as well (Opus F6); the step's Open
    /// Settings button is there if macOS shows no request.
    func resetPermission() {
        guard !resetting else { return }
        resetting = true
        checkResult = nil
        resetAccess { [weak self] succeeded in
            guard let self else { return }
            self.resetting = false
            guard succeeded else { self.checkResult = .resetFailed; return }
            self.askedEarlier = false
            self.seenEarlier = false
            self.defaults.removeObject(forKey: Self.screenSeenKey)
            self.probeGranted = false
            self.requestPermission()
            self.checkResult = .resetDone
        }
    }

    // MARK: Try it

    func startWatching() {
        permission = checkPermission()
        guard permission else { tryIt = .problem(.permission); return }
        guard voiceReady() else { tryIt = .problem(.noVoice); return }
        observer?.cancel()
        // A new session: an earlier answer's approval no longer waits for its audio.
        pendingPlay = nil
        unconfirmedPlay = nil
        playedOn = nil
        tryIt = .watching
        observer?.start(onAnswer: { [weak self] text in
            guard let self, self.listening else { return }
            self.shownOutput = self.output()
            self.tryIt = .heard(text, spoken: false)
            self.found(text)
            // On an approved output the answer plays at once, like automatic replies, and
            // under the same rules (REV-04). It counts as spoken only once it is heard.
            if self.outputApproved() && self.mayAutoPlay() { self.play(text, approves: false, automatic: true) }
        }, onUnmarked: { [weak self] in
            // Said within a few seconds, not after the minute: Skydive answered without the
            // marker. The watch goes on in case a marked answer still comes (Opus F5).
            guard let self, self.tryIt == .watching else { return }
            self.tryIt = .unmarked
        }, onTimeout: { [weak self] problem in
            guard let self, self.listening else { return }
            self.tryIt = .problem(problem ?? (self.tryIt == .unmarked ? .noMarker : self.diagnose()))
        })
    }

    /// The person clicked the button that names the output (OutputInfo.promptTitle, with
    /// the speaker warning under it). `shown` is the UID that button showed: if the output
    /// changed under it, the label refreshes and nothing plays. The output is approved
    /// only once this answer is heard on it.
    func playHeard(on shown: String?) {
        guard case .heard(let text, false) = tryIt, pendingPlay == nil else { return }
        guard let current = output(), current.uid == shown else { shownOutput = output(); return }
        play(text, approves: true, automatic: false, confirmed: current.uid)
    }

    func stopWatching() {
        if listening { observer?.cancel() }
        if listening { tryIt = .idle }
    }

    /// Forgets Try it's transient state: the watch, a recognized answer and a play still
    /// waiting for its audio. `stopAudio` also stops an answer Try it played by itself.
    func clearTryIt(stopAudio: Bool) {
        stopWatching()
        if stopAudio, let ticket = automaticTicket { cancelPlay(ticket) }
        automaticTicket = nil
        pendingPlay = nil
        unconfirmedPlay = nil
        playedOn = nil
        tryIt = .idle
    }
    /// Lock, sleep or a session switch.
    func suspend() { clearTryIt(stopAudio: true) }
    /// Remove Skydive Voice data: nothing recognized before stays in the guide.
    func forgetForRemoval() { clearTryIt(stopAudio: true) }
}

struct SetupGuideView: View {
    @ObservedObject var model: SetupGuideModel
    @ObservedObject var installer: VoiceInstaller
    @ObservedObject var display: Display
    let icon: NSImage
    /// True while the very first load compiles the model for this Mac.
    var coldStart: () -> Bool = { false }
    var window: () -> NSWindow? = { nil }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var ink: Ink { Ink(scheme, contrast) }
    private let side: CGFloat = 32
    private var framed: Bool { ![.move, .welcome, .done].contains(model.step) }

    var body: some View {
        VStack(spacing: 0) {
            if framed { progress.padding(.top, 18) }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) { page }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, side).padding(.top, framed ? 22 : 34).padding(.bottom, 20)
            }.scrollBounceBehavior(.basedOnSize)
            footer
        }
        .font(.system(size: 15, weight: .medium)).foregroundStyle(ink.ink)
        .frame(width: 580, height: 640)
        .background(ink.canvas).tint(ink.accent)
    }

    /// The Permission step's privacy line. History (on by default) saves answer text,
    /// so this promises only what holds: no images, recognition on this Mac.
    static let permissionPrivacy = "No images are saved or uploaded. Recognition happens on this Mac."

    // MARK: Pieces

    private var progress: some View {
        let steps: [SetupGuideModel.Step] = [.voice, .permission, .instructions, .test, .tryIt]
        return HStack(spacing: 4) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                let current = step == model.step
                let done = step.rawValue < model.step.rawValue
                HStack(spacing: 5) {
                    ZStack {
                        Circle().fill(current ? ink.accent : done ? ink.accent.opacity(0.16) : ink.well)
                        if done {
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(ink.accent)
                        } else {
                            Text("\(index + 1)").font(.system(size: 10, weight: .bold))
                                .foregroundStyle(current ? ink.onAccent : ink.detail)
                        }
                    }.frame(width: 19, height: 19)
                    Text(step.title).font(.system(size: 12.5, weight: current ? .semibold : .medium))
                        .foregroundStyle(current ? ink.ink : ink.detail).lineLimit(1).fixedSize()
                }
                .padding(.leading, 5).padding(.trailing, 10).frame(height: 29)
                .background {
                    if current { Capsule().fill(ink.surface).shadow(color: .black.opacity(scheme == .dark ? 0.4 : 0.1), radius: 1.5, y: 0.5) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(current ? .isSelected : [])
            }
        }.padding(4).background(ink.well.opacity(0.55), in: Capsule())
    }

    private func heading(_ symbol: String, _ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 22, weight: .semibold)).foregroundStyle(ink.accent)
                .frame(width: 48, height: 48).background(ink.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            Text(title).font(.system(size: 24, weight: .bold)).padding(.top, 6)
                .fixedSize(horizontal: false, vertical: true)
            Text(text).foregroundStyle(ink.detail).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(ink.surface, in: RoundedRectangle(cornerRadius: 17))
            .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(ink.line))
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(ink.accent).frame(width: 18).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func status(_ symbol: String, _ text: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(warning ? ink.warning : ink.accent)
            Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(warning ? ink.warning : ink.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(ink.detail)
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(.system(size: 13))
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var page: some View {
        switch model.step {
        case .move: move
        case .welcome: welcome
        case .voice: voice
        case .permission: permission
        case .instructions: instructions
        case .test: test
        case .tryIt: tryIt
        case .done: done
        }
    }

    private var move: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(nsImage: icon).resizable().frame(width: 84, height: 84).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text("Move Skydive Voice to Applications").font(.system(size: 26, weight: .bold))
                    .fixedSize(horizontal: false, vertical: true)
                Text("It’s running from the disk image or a temporary copy. Move it to Applications first, so the permission and updates stay with the app.")
                    .foregroundStyle(ink.detail).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            card {
                point("folder", "Skydive Voice is copied to your Applications folder.")
                point("arrow.clockwise", "It opens again from there and setup continues.")
                if let error = model.moveError { status("exclamationmark.triangle.fill", error, warning: true) }
            }
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(nsImage: icon).resizable().frame(width: 84, height: 84).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(model.upgrading ? "Welcome to Skydive Voice 1.0" : "Welcome to Skydive Voice").font(.system(size: 28, weight: .bold))
                Text(model.upgrading
                     ? "This version brings its own voice and its own signature. A few quick steps and you’re back where you were."
                     : "Hear ChatGPT Skydive’s answers in a natural voice. The voice runs on this Mac, so nothing you hear is sent anywhere.")
                    .foregroundStyle(ink.detail).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            card {
                Text(model.upgrading ? "What’s needed again" : "Setup takes about two minutes").font(.system(size: 15, weight: .semibold))
                point("arrow.down.circle", "Install the voice (\(installer.sizeLabel), once)")
                point("rectangle.dashed", model.upgrading ? "Allow Screen Recording again" : "Allow Screen Recording for Skydive’s overlay")
                point("text.bubble", model.upgrading ? "Your Skydive instruction stays as it is" : "Add one instruction to Skydive")
                point("headphones", "Test the voice and try a real answer")
            }
        }
    }

    private var voice: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading("waveform", "Install the voice",
                    "Skydive Voice speaks with Kokoro, a voice that runs entirely on this Mac. It needs a one-time download.")
            card {
                switch installer.phase {
                case .installed:
                    status("checkmark.circle.fill", "Voice ready")
                    hint("\(installer.sizeLabel) on this Mac. You can remove it any time in Settings.")
                case .installing:
                    Text(installer.importing ? "Checking and copying voice files…" : "Downloading voice…").font(.system(size: 15, weight: .semibold))
                    ProgressView(value: installer.fraction).progressViewStyle(.linear).tint(ink.accent)
                        .accessibilityLabel("Voice download").accessibilityValue(installer.progressLabel)
                    HStack {
                        Text(installer.progressLabel).font(.system(size: 13)).monospacedDigit().foregroundStyle(ink.detail)
                        Spacer()
                        Button("Cancel") { installer.cancel() }.buttonStyle(CapsuleAction(ink: ink))
                    }
                case .missing where installer.checking, .failed where installer.checking:
                    // Complete files whose fingerprints are being checked (a restored backup,
                    // files placed by hand), off the main thread.
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Checking voice files…").font(.system(size: 15, weight: .semibold))
                    }
                case .missing, .failed:
                    if let failure = installer.failure { status("exclamationmark.triangle.fill", failure, warning: true) }
                    HStack(spacing: 10) {
                        Button { installer.install() } label: {
                            Label(installer.failure == nil ? "Download \(installer.sizeLabel)" : "Try again", systemImage: "arrow.down.circle")
                        }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                        Button("Use files you already have…") { installer.chooseFolder(for: window()) }
                            .buttonStyle(CapsuleAction(ink: ink))
                    }
                }
            }
            card {
                fact("Source", "Hugging Face · \(VoiceFiles.repository)")
                fact("License", VoiceFiles.license)
                fact("Revision", VoiceFiles.shortRevision)
                fact("Size", "\(installer.sizeLabel), \(VoiceFiles.files.count) files")
                hint("Every file is checked against a fixed SHA-256 fingerprint before it’s used.")
            }
        }
    }

    private var permission: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading("rectangle.dashed.badge.record", "Allow Screen Recording",
                    "Skydive shows its answers in small overlay windows. To read them, macOS asks you to allow Screen Recording.")
            switch model.access {
            case .notAsked, .granted:
                card {
                    point("eye", "Only Skydive’s overlay windows are read, never the rest of your screen.")
                    point("lock", Self.permissionPrivacy)
                    point("speaker.slash", "Only answers Skydive marks for reading are spoken.")
                }
                if model.access == .granted {
                    status("checkmark.circle.fill", "Screen Recording is on")
                } else {
                    hint(model.upgrading
                         ? "macOS treats this version as a new app, so it asks again. If the old switch looks on, it still needs this step. macOS may ask you to quit and reopen the app; the guide picks up where you left off."
                         : "macOS may ask you to quit and reopen Skydive Voice. The guide picks up where you left off.")
                    Button { model.requestPermission() } label: {
                        Label("Allow Screen Recording", systemImage: "checkmark.shield")
                    }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                }
            case .waiting:
                card {
                    Text("Turn on Skydive Voice in System Settings").font(.system(size: 15, weight: .semibold))
                    hint(Self.waitingHint)
                    HStack(spacing: 10) {
                        Button("Open Settings") { model.openPrivacySettings() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                        Button("Relaunch and continue") { model.relaunch() }.buttonStyle(CapsuleAction(ink: ink))
                        checkButton
                    }
                    checkLine
                }
            case .relaunchNeeded:
                card {
                    status("checkmark.circle.fill", "Screen Recording is on in macOS")
                    hint("Skydive Voice can use it after a relaunch. The guide continues here.")
                    HStack(spacing: 10) {
                        Button("Relaunch to finish") { model.relaunch() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                            .keyboardShortcut(.defaultAction)
                        checkButton
                    }
                    checkLine
                }
            case .stale:
                // Seen on in an earlier run and still off: an older copy's switch, so the reset
                // leads. Never seen on: most likely it was not switched on yet, so System
                // Settings leads and the reset stays one click away (Opus F6).
                let resetFirst = model.seenEarlier
                card {
                    Text("Screen Recording is still off").font(.system(size: 15, weight: .semibold))
                    hint(resetFirst ? Self.staleHint : Self.staleOffHint)
                    HStack(spacing: 10) {
                        if resetFirst {
                            resetButton(primary: true)
                            Button("Open Settings") { model.openPrivacySettings() }.buttonStyle(CapsuleAction(ink: ink))
                        } else {
                            Button("Open Settings") { model.openPrivacySettings() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                            resetButton(primary: false)
                        }
                    }
                    // A switch turned on since the relaunch needs one more (Neon 3 #5).
                    HStack(spacing: 10) {
                        checkButton
                        Button("Relaunch and continue") { model.relaunch() }.buttonStyle(CapsuleAction(ink: ink))
                    }
                    checkLine
                }
            }
        }
    }

    /// The Permission step's copy for its states, plain and checked by the tests.
    static let waitingHint = "Privacy & Security > Screen & System Audio Recording. This page checks by itself and moves on once it’s on. If macOS asks to quit and reopen, choose Quit & Reopen. The guide continues here."
    static let staleHint = "If the Skydive Voice switch is already on, macOS still has the switch from an older copy of Skydive Voice. Reset it, then turn it on again in System Settings."
    static let staleOffHint = "Turn on Skydive Voice in Privacy & Security > Screen & System Audio Recording. If its switch is already on, it belongs to an older copy of Skydive Voice. Reset it, then turn it on again."
    static let resetDoneLine = "Reset done. When macOS asks, open System Settings and turn on Skydive Voice."
    static let resetFailedLine = "That didn’t work. In System Settings, select Skydive Voice, remove it with the minus button, then add it again with the plus button."

    private func resetButton(primary: Bool) -> some View {
        Button(model.resetting ? "Resetting…" : "Reset and try again") { model.resetPermission() }
            .buttonStyle(CapsuleAction(ink: ink, primary: primary)).disabled(model.resetting)
            .accessibilityHint("Clears the Screen Recording switch for Skydive Voice only, then asks again")
    }

    private var checkButton: some View {
        Button(model.checking ? "Checking…" : "Check again") { model.checkAgain() }
            .buttonStyle(CapsuleAction(ink: ink)).disabled(model.checking)
    }

    /// What the last check or reset found. Empty while checking, so each click shows anew.
    @ViewBuilder private var checkLine: some View {
        if model.checking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking…").font(.system(size: 13)).foregroundStyle(ink.detail)
            }.accessibilityElement(children: .combine)
        } else if let result = model.checkResult {
            let (symbol, text, warning): (String, String, Bool) = switch result {
            case .on: ("checkmark.circle.fill", "Screen Recording is on.", false)
            case .onAfterRelaunch: ("arrow.clockwise.circle.fill", "It’s on in macOS. Relaunch to finish.", false)
            case .stillOff: ("xmark.circle", "Still off. Checked just now.", false)
            case .resetDone: ("checkmark.circle", Self.resetDoneLine, false)
            case .resetFailed: ("exclamationmark.triangle.fill", Self.resetFailedLine, true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol).foregroundStyle(warning ? ink.warning : ink.accent).accessibilityHidden(true)
                Text(text).font(.system(size: 13)).foregroundStyle(warning ? ink.warning : ink.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }.accessibilityElement(children: .combine)
        }
    }

    private func numbered(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)").font(.system(size: 13, weight: .bold)).foregroundStyle(ink.ink)
                .frame(width: 22, height: 22).background(ink.well, in: Circle())
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 20) {
            if model.upgrading {
                heading("checkmark.bubble", "Already set up",
                        "Your Skydive instruction from the earlier version still works. Nothing to change here.")
                card {
                    point("checkmark", "Skydive keeps marking answers with “Voice reply”.")
                    point("arrow.triangle.2.circlepath", "The instruction lives in ChatGPT, so it syncs to Skydive on your other Macs too.")
                    Button("Copy the instruction again") { model.copy(); model.copied = true }
                        .buttonStyle(CapsuleAction(ink: ink))
                }
            } else {
                heading("text.bubble", "Teach Skydive to mark its answers",
                        "Skydive Voice only reads answers Skydive marks with “Voice reply”. Add this instruction once.")
                card {
                    numbered(1, "Copy the instruction.")
                    Button { model.copy(); model.copied = true } label: {
                        Label(model.copied ? "Copied" : "Copy instruction", systemImage: model.copied ? "checkmark" : "doc.on.doc")
                    }.buttonStyle(CapsuleAction(ink: ink, primary: !model.copied)).padding(.leading, 32)
                    numbered(2, "In ChatGPT, open Settings > Skydive > Custom instructions. Not the general custom instructions.")
                    numbered(3, "Paste it at the end and save.")
                }
                hint("The instruction syncs to Skydive on your other Macs too. Already added it? Continue.")
            }
        }
    }

    private var voiceStatus: String {
        if display.status == "Warming up Kokoro" && coldStart() { return "Preparing voice, first time only…" }
        return display.status
    }

    private var test: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading("headphones", "Test the voice",
                    "Put on headphones so Skydive doesn’t hear its own answers, then play a short sample.")
            card {
                if installer.installed {
                    HStack(spacing: 12) {
                        Button {
                            if display.text.isEmpty { model.playSample() } else { display.action(.stop) }
                        } label: {
                            Label(display.text.isEmpty ? "Play sample" : "Stop", systemImage: display.text.isEmpty ? "play.fill" : "stop.fill")
                        }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                        Text(voiceStatus).font(.system(size: 14)).foregroundStyle(ink.detail)
                    }
                    hint(model.tested ? "Didn’t hear it? Check your sound output, then play it again."
                                      : "The sample is spoken on this Mac. Nothing is sent anywhere.")
                    if let output = model.shownOutput, output.kind == .speaker {
                        hint("You’re on \(output.name). Automatic replies ask before they play on speakers, because people nearby would hear them.")
                    } else if let output = model.shownOutput, output.kind == .unknown {
                        hint("You’re on \(output.name). Skydive Voice can’t tell whether it’s headphones, so automatic replies ask once before they play on it.")
                    }
                } else {
                    status("exclamationmark.triangle.fill", "Install the voice first.", warning: true)
                    Button("Go to Voice") { model.show(.voice) }.buttonStyle(CapsuleAction(ink: ink))
                }
            }
        }
    }

    private var tryIt: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading("sparkles", "Try it with Skydive",
                    "Open Skydive and ask: “What is two plus two?” Skydive Voice listens for the marked answer and reads it once.")
            card {
                switch model.tryIt {
                case .idle:
                    Button { model.startWatching() } label: { Label("Start listening", systemImage: "ear") }
                        .buttonStyle(CapsuleAction(ink: ink, primary: true))
                    hint("Nothing is read aloud until a marked answer shows up. This stops after a minute.")
                case .watching:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for Skydive’s answer…").font(.system(size: 15, weight: .semibold))
                    }
                    hint("Ask Skydive now. Use its shortcut, Control + Space by default.")
                    Button("Stop") { model.stopWatching() }.buttonStyle(CapsuleAction(ink: ink))
                case .unmarked:
                    // Said within a few seconds; the watch goes on in case a marked answer comes.
                    trouble(.noMarker)
                    copyInstruction(primary: true)
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Still listening for a marked answer…").font(.system(size: 13)).foregroundStyle(ink.detail)
                        Spacer(minLength: 8)
                        Button("Stop") { model.stopWatching() }.buttonStyle(CapsuleAction(ink: ink))
                    }.accessibilityElement(children: .contain)
                case .heard(let text, let spoken):
                    heard(text, spoken: spoken)
                case .problem(let problem):
                    trouble(problem)
                    HStack(spacing: 10) {
                        if problem == .noMarker {
                            // Copy, paste in ChatGPT, then try again.
                            copyInstruction(primary: !model.copied)
                            Button("Try again") { model.startWatching() }.buttonStyle(CapsuleAction(ink: ink, primary: model.copied))
                        } else {
                            Button("Try again") { model.startWatching() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                            troubleAction(problem)
                        }
                    }
                }
            }
            if model.tryIt == .idle { hint("You can skip this and try it later.") }
        }
    }

    /// One stage of Try it: done (a check), in progress (a spinner) or still to come (a circle).
    private func stage(_ done: Bool, _ title: String, _ detail: String? = nil, busy: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if busy { ProgressView().controlSize(.small) }
                else { Image(systemName: done ? "checkmark.circle.fill" : "circle").foregroundStyle(done ? ink.accent : ink.detail) }
            }.frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(done || busy ? ink.ink : ink.detail)
                if let detail { Text(detail).font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(busy ? "In progress" : done ? "Done" : "Not yet")
    }

    /// A recognized answer: "Answer seen" at once, "Voice confirmed" only once its audio really
    /// played on the output (or the person said they heard it), never before (Astra 7, Opus F5).
    @ViewBuilder private func heard(_ text: String, spoken: Bool) -> some View {
        let playing = model.pendingPlay != nil
        let output = model.playedOn ?? model.shownOutput
        stage(true, "Answer seen", "“\(text)”")
        if spoken {
            stage(true, "Voice confirmed", output.map { "Read aloud on \($0.name). It works." } ?? "Read aloud. It works.")
            Button("Try again") { model.startWatching() }.buttonStyle(CapsuleAction(ink: ink))
        } else if playing {
            stage(false, output.map { "Playing on \($0.name)…" } ?? "Playing…", busy: true)
        } else {
            stage(false, "Voice not confirmed yet", model.unconfirmedPlay == nil ? nil
                  : "Didn’t hear it? Check the volume and your sound output, then play it again.")
            // The button names the output and says who will hear it (the same question as the
            // menu), and approves exactly that output once its audio is confirmed.
            let shown = model.shownOutput
            let speak = Button { model.playHeard(on: shown?.uid) } label: {
                Label(shown?.promptTitle ?? "Check your sound output", systemImage: shown?.symbol ?? "headphones")
            }.buttonStyle(CapsuleAction(ink: ink, primary: true)).disabled(shown == nil)
            let heardIt = Button("I heard it") { model.heardIt() }.buttonStyle(CapsuleAction(ink: ink))
                .accessibilityHint("Confirms the voice played, when Skydive Voice couldn’t tell by itself")
            let again = Button("Try again") { model.startWatching() }.buttonStyle(CapsuleAction(ink: ink))
            // A long output name moves "I heard it" to its own line.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { speak; if model.unconfirmedPlay != nil { heardIt }; again }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) { speak; again }
                    if model.unconfirmedPlay != nil { heardIt }
                }
            }
            if let shown { hint(shown.promptDetail) }
        }
    }

    /// Copy instruction, with its Copied state, for the missing marker.
    private func copyInstruction(primary: Bool) -> some View {
        Button { model.copy(); model.copied = true } label: {
            Label(model.copied ? "Copied" : "Copy instruction", systemImage: model.copied ? "checkmark" : "doc.on.doc")
        }.buttonStyle(CapsuleAction(ink: ink, primary: primary))
    }

    /// The missing marker, in Try it's words: most often a ChatGPT update reset Skydive's custom
    /// instructions, so the fix is to paste the instruction again (owner field test, Opus F1/F5).
    static let noMarkerTitle = "Skydive answered without the marker"
    static let noMarkerHint = "Skydive Voice reads only answers marked “Voice reply”. A ChatGPT update may have reset Skydive’s custom instructions. Copy the instruction and paste it again in ChatGPT Settings > Skydive > Custom instructions."

    @ViewBuilder private func trouble(_ problem: TryItProblem) -> some View {
        switch problem {
        case .permission:
            status("exclamationmark.triangle.fill", "Screen Recording is off", warning: true)
            hint("Skydive Voice needs it to see Skydive’s answers.")
        case .noVoice:
            status("exclamationmark.triangle.fill", "Install the voice first", warning: true)
            hint("Skydive Voice needs its voice files to read answers aloud.")
        case .notInstalled:
            status("exclamationmark.triangle.fill", "Skydive isn’t on this Mac", warning: true)
            hint("Skydive comes with the ChatGPT app for Mac.")
            Link("How to get Skydive", destination: SkydiveCompatibility.helpURL).font(.system(size: 14))
        case .notRunning:
            status("exclamationmark.triangle.fill", "Skydive isn’t running", warning: true)
            hint("Start Skydive with its shortcut, Control + Space by default, then try again.")
            Link("Using Skydive on your Mac", destination: SkydiveCompatibility.helpURL).font(.system(size: 14))
        case .noOverlay:
            status("exclamationmark.triangle.fill", "No Skydive answer showed up", warning: true)
            hint("Ask Skydive the question and wait until its answer appears on screen.")
        case .noMarker:
            status("exclamationmark.triangle.fill", Self.noMarkerTitle, warning: true)
            hint(Self.noMarkerHint)
        }
    }

    @ViewBuilder private func troubleAction(_ problem: TryItProblem) -> some View {
        switch problem {
        case .permission: Button("Go to Permission") { model.show(.permission) }.buttonStyle(CapsuleAction(ink: ink))
        case .noVoice: Button("Go to Voice") { model.show(.voice) }.buttonStyle(CapsuleAction(ink: ink))
        default: EmptyView()
        }
    }

    private func toggle(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(detail).font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: value).labelsHidden()
        }
    }

    private var done: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: model.requirementsMet ? "checkmark.circle.fill" : "hourglass")
                .font(.system(size: 50)).foregroundStyle(ink.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(model.requirementsMet ? "You’re all set" : "Almost there").font(.system(size: 28, weight: .bold))
                Text(model.requirementsMet
                     ? "Choose what Skydive Voice does from now on. You can change these in Settings."
                     : "Skydive Voice still needs \(missing). Finish it now, or later from Finish Setup in the menu.")
                    .foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
            }
            if model.requirementsMet {
                card {
                    toggle("Save history", "Answer text stays on this Mac, outside Time Machine backups. Nothing is uploaded.", $model.history)
                    Rectangle().fill(ink.line).frame(height: 1).accessibilityHidden(true)
                    toggle("Open at login", "Skydive Voice waits quietly in the menu bar.", $model.openAtLogin)
                    Rectangle().fill(ink.line).frame(height: 1).accessibilityHidden(true)
                    toggle("Speak automatically when Skydive opens", approvedOutputs, $model.autoSpeak)
                    Rectangle().fill(ink.line).frame(height: 1).accessibilityHidden(true)
                    toggle("Install updates automatically", "Updates install when you’re not using Skydive and nothing is playing. Your settings stay.",
                           $model.installUpdates)
                }.toggleStyle(VoiceSwitch(ink: ink))
            } else {
                HStack(spacing: 10) {
                    if !model.voiceReady() { Button("Go to Voice") { model.show(.voice) }.buttonStyle(CapsuleAction(ink: ink)) }
                    if !model.permission { Button("Go to Permission") { model.show(.permission) }.buttonStyle(CapsuleAction(ink: ink)) }
                }
            }
            hint("Open this guide again any time from the Skydive Voice menu.")
        }
    }

    /// Which outputs automatic replies will use, so nothing about Done is a surprise.
    private var approvedOutputs: String {
        let names = model.general.approved.map(\.name)
        guard !names.isEmpty else { return "No output approved yet. The first answer asks before it plays." }
        return "Speaks on \(ListFormatter.localizedString(byJoining: names)). Any other output asks first."
    }

    // The same readiness requirementsMet uses, so this never names the wrong thing.
    private var missing: String {
        switch (model.voiceReady(), model.permission) {
        case (false, false): return "the voice and Screen Recording"
        case (false, true): return "the voice"
        default: return "Screen Recording"
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            switch model.step {
            case .move:
                Button("Quit") { model.quit() }.buttonStyle(.plain).foregroundStyle(ink.accent)
                Spacer()
                Button("Move to Applications") { model.move() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                    .keyboardShortcut(.defaultAction)
            case .welcome:
                Button(Self.finishLater) { model.dismiss() }.buttonStyle(.plain).foregroundStyle(ink.accent)
                    .accessibilityHint(Self.finishLaterHint)
                Spacer()
                Button("Get started") { model.next() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                    .keyboardShortcut(.defaultAction)
            case .done:
                Button("Back") { model.back() }.buttonStyle(CapsuleAction(ink: ink))
                Spacer()
                // The action is bound to this rendering: "Finish later" never completes setup.
                let ready = model.requirementsMet
                Button(ready ? "Done" : "Finish later", action: model.doneAction(choicesShown: ready))
                    .buttonStyle(CapsuleAction(ink: ink, primary: true)).keyboardShortcut(.defaultAction)
            default:
                Button(Self.finishLater) { model.dismiss() }.buttonStyle(.plain).foregroundStyle(ink.accent)
                    .accessibilityHint(Self.finishLaterHint)
                Spacer()
                Button("Back") { model.back() }.buttonStyle(CapsuleAction(ink: ink))
                // Return never skips an unfinished step: "Skip this step" is secondary and has
                // no default shortcut; the step's own action is the primary one. An answer seen
                // whose voice is not confirmed yet continues without Return too: the step's
                // primary action is the button that plays it.
                if continueTitle == Self.skipStep || model.step == .tryIt && model.tryIt != .heard(currentAnswer, spoken: true) {
                    Button(continueTitle) { model.next() }.buttonStyle(CapsuleAction(ink: ink))
                } else {
                    Button(continueTitle) { model.next() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .font(.system(size: 14, weight: .medium))
        .padding(.horizontal, side).padding(.vertical, 16).background(ink.surface)
        .overlay(alignment: .top) { Rectangle().fill(ink.line).frame(height: 1) }
    }

    /// The footer's words (Opus F7): "Finish later" closes the guide and keeps setup unfinished
    /// (Finish Setup in the menu continues it); "Skip this step" moves on to the next step.
    static let finishLater = "Finish later"
    static let finishLaterHint = "Closes the guide. Finish Setup in the Skydive Voice menu continues where you stopped."
    static let skipStep = "Skip this step"

    private var continueTitle: String {
        switch model.step {
        case .voice: return installer.installed ? "Continue" : Self.skipStep
        case .permission: return model.permission ? "Continue" : Self.skipStep
        case .tryIt:
            if case .heard = model.tryIt { return "Continue" }
            return Self.skipStep
        default: return "Continue"
        }
    }
    /// The answer Try it shows, for comparing its state.
    private var currentAnswer: String {
        if case .heard(let text, _) = model.tryIt { return text }
        return ""
    }
}

final class SetupGuideWindow: NSWindow, NSWindowDelegate {
    let model: SetupGuideModel
    /// The guide's once-a-second refresh. Runs only while the window is on screen.
    private var ticker: Timer?
    var ticking: Bool { ticker != nil }
    private var hiding: NSObjectProtocol?
    private var unhiding: NSObjectProtocol?
    private var activating: NSObjectProtocol?
    /// On screen right now (visible and not minimized). A seam for tests.
    var onScreen: () -> Bool = { false }
    init(model: SetupGuideModel, installer: VoiceInstaller, display: Display, coldStart: @escaping () -> Bool) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 580, height: 640), styleMask: [.titled, .closable],
                   backing: .buffered, defer: false)
        title = "Set Up Skydive Voice"
        isReleasedWhenClosed = false
        delegate = self
        contentView = NSHostingView(rootView: SetupGuideView(model: model, installer: installer, display: display,
                                                             icon: NSApp.applicationIconImage, coldStart: coldStart,
                                                             window: { [weak self] in self }))
        center()
        // Hiding the app (Command-H) ends Try it's watch like closing the guide does.
        hiding = NotificationCenter.default.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.visibilityChanged(false) }
        }
        // Back from Command-H: macOS shows the window again without show() or a delegate
        // call, so the refresh restarts here when the guide is on screen (Opus R1).
        unhiding = NotificationCenter.default.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { if let self, self.onScreen() { self.visibilityChanged(true) } }
        }
        // Back from System Settings: check Screen Recording at once, not only at the next tick.
        activating = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { if let self, self.onScreen() { self.model.checkAccess() } }
        }
        onScreen = { [weak self] in self.map { $0.isVisible && !$0.isMiniaturized } ?? false }
    }
    func show() {
        if isMiniaturized { deminiaturize(nil) }
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        // A menu bar app that macOS or the guide relaunched opens in the background, and macOS
        // may refuse activate() while System Settings is in front (cooperative activation). The
        // guide still comes to the front, above System Settings, so it visibly continues.
        orderFrontRegardless()
        visibilityChanged(true)
    }
    /// On screen: refresh every second. Hidden, minimized or closed: no timer at all,
    /// and Try it stops watching (its observation session is foreground-only).
    func visibilityChanged(_ visible: Bool) {
        if visible {
            guard ticker == nil else { return }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.tick() }
            }
            timer.tolerance = 0.2
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        } else {
            ticker?.invalidate()
            ticker = nil
            model.stopWatching()
        }
    }
    deinit {
        if let hiding { NotificationCenter.default.removeObserver(hiding) }
        if let unhiding { NotificationCenter.default.removeObserver(unhiding) }
        if let activating { NotificationCenter.default.removeObserver(activating) }
    }
    func windowDidBecomeKey(_ notification: Notification) { if onScreen() { model.checkAccess() } }
    func windowWillMiniaturize(_ notification: Notification) { visibilityChanged(false) }
    func windowDidDeminiaturize(_ notification: Notification) { visibilityChanged(true) }
    func windowWillClose(_ notification: Notification) { visibilityChanged(false) }
    /// The close button counts as Skip, unless Done or Skip already closed it.
    private var closing = false
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closing else { return true }
        model.dismiss()
        return false
    }
    func hide() {
        visibilityChanged(false)
        closing = true
        close()
        closing = false
    }
}
