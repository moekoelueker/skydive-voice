import Foundation

// Easy updates (1.0.1). Everything here is plain state and decisions, without Sparkle, so the
// test harness drives it with fakes. Sources/Updates.swift connects it to Sparkle 2.9.6 and
// AppRelease.swift fills the safe-moment snapshot from the running app.
//
// What it does: Sparkle checks once a day and, with "Install updates automatically" on,
// downloads, verifies and stages an update without showing anything. Staged, Sparkle hands
// over a block that installs it now (SPUUpdaterDelegate willInstallUpdateOnQuit). The block is
// called only at a safe moment: nothing playing, no Skydive session, no call, no window or
// dialog open, then a 1 second settle and a final full check. Quitting installs a staged
// update too (Sparkle). Measured behaviour this relies on: internal/M0-FINDINGS.md.

// MARK: - Offer and phase

/// An update Sparkle offered: the build (CFBundleVersion, Sparkle's versionString), the
/// version people see, whether the feed marked it critical, and when it was found.
struct UpdateOffer: Codable, Equatable {
    let build: Int
    let version: String
    let critical: Bool
    let found: Date
}

enum UpdatePhase: Equatable {
    case idle
    /// Found, not downloaded (or downloaded by an earlier run): a click opens Sparkle's window.
    case available(UpdateOffer)
    /// A clicked download in progress.
    case downloading(UpdateOffer)
    /// Downloaded and verified. `held`: this launch can install it now (Sparkle's block, or a
    /// postponed Install and Relaunch). Not held: Sparkle's own window owns the install.
    case ready(UpdateOffer, held: Bool)
    /// The install was started; the app is about to quit and relaunch.
    case restarting(UpdateOffer)

    var offer: UpdateOffer? {
        switch self {
        case .idle: return nil
        case let .available(o), let .downloading(o), let .ready(o, _), let .restarting(o): return o
        }
    }
    var held: Bool { if case .ready(_, true) = self { return true }; return false }
    var showsUpdate: Bool {
        switch self { case .available, .ready: return true; default: return false }
    }
}

/// Why an install waits. The order is the order they are reported in (SafeMoment.blocker).
enum UpdateBlocker: String, CaseIterable, Equatable {
    case quitting, answer, paused, setupGuide, microphone, modal, recording, window, menu, voiceFiles, notWritable,
         skydiveOverlay, skydiveRecent
}

// MARK: - The safe moment

/// A window that is open (visible or minimized) and titled, other than the playback pill.
enum UpdateWindow: Equatable {
    case settings, sparkle, other
}

/// What the app looks like right now, for SafeMoment. AppRelease.swift fills it.
struct SafeSnapshot: Equatable {
    /// An answer plays or is being prepared, and is not paused (read from Speech by `read`).
    var answer = false
    /// An answer is paused (Speech.paused). Blocks only the automatic install.
    var paused = false
    /// The Setup Guide is on screen.
    var setupGuide = false
    /// Another app uses the microphone (MicGuard.inUseNow, read fresh).
    var microphone = false
    /// An app-modal window runs (NSApp.modalWindow).
    var modal = false
    /// A window has a sheet attached.
    var sheet = false
    var windows: [UpdateWindow] = []
    /// Settings records a shortcut.
    var recording = false
    /// The menu bar menu is open.
    var menu = false
    /// A voice-file download, import or check, or Remove data, runs.
    var voiceFiles = false
    /// The app bundle and its folder are writable by this user.
    var writable = true
    /// The install would run Sparkle's own Install and Relaunch handler (a clicked update Sparkle
    /// showed in its window), not the block of an update it staged by itself. Sparkle's interactive
    /// path asks for any authorization it needs, so an unwritable folder does not stop that click.
    /// The staged block never asks: with the folder made unwritable after staging, calling it quits
    /// the app without installing (M0 item 6b), so it needs a writable folder, click or not.
    var sparkleInstall = false
    /// A Skydive process runs.
    var skydive = false
    /// Skydive's overlay is on screen now. Nil when the window list could not be read, which
    /// counts as on screen.
    var overlay: Bool? = false
    /// When Skydive's overlay was last seen, or a new Skydive process appeared (uptime).
    var lastOverlaySeen: Double?
    var quitting = false
}

extension SafeSnapshot {
    /// How the app reads Speech. A paused answer keeps `playing` (and so `inUse`) true, so it
    /// counts as paused only: it holds the automatic install and never a click (U12).
    mutating func read(_ speech: Speech) {
        paused = speech.paused
        answer = speech.inUse && !speech.paused
    }
}

enum SafeMoment {
    /// "No Skydive session": no overlay for 30 minutes (HistoryStore.sessionGap).
    static let quietPeriod: Double = 30 * 60

    /// The first blocker, or nil when an install may start. `click`: the person asked (menu,
    /// Settings, Help or Sparkle's own Install and Relaunch). A click skips the 30 quiet
    /// minutes and a paused answer, and Settings (without a sheet or a shortcut recording) and
    /// Sparkle's own windows do not block it. Only Sparkle's own Install and Relaunch skips the
    /// writable check (`sparkleInstall`): a staged update needs a writable folder, click or not.
    static func blocker(_ s: SafeSnapshot, click: Bool, now: Double) -> UpdateBlocker? {
        if s.quitting { return .quitting }
        if s.answer { return .answer }
        if !click && s.paused { return .paused }
        if s.setupGuide { return .setupGuide }
        if s.microphone { return .microphone }
        if s.modal || s.sheet { return .modal }
        // Settings records a shortcut: its own reason, so the wait says what ends it.
        if s.recording { return .recording }
        let blocking = s.windows.contains { window in
            guard click else { return true }
            switch window {
            case .sparkle, .settings: return false
            case .other: return true
            }
        }
        if blocking { return .window }
        if s.menu { return .menu }
        if s.voiceFiles { return .voiceFiles }
        if !s.writable && (!click || !s.sparkleInstall) { return .notWritable }
        if s.skydive {
            if s.overlay != false { return .skydiveOverlay }
            if !click {
                guard let seen = s.lastOverlaySeen, now - seen >= quietPeriod else { return .skydiveRecent }
            }
        }
        return nil
    }

    /// Where a blocker sits in the order above.
    static func rank(_ blocker: UpdateBlocker) -> Int { UpdateBlocker.allCases.firstIndex(of: blocker) ?? 0 }
}

// MARK: - Results and errors

/// The outcome of the last check or install, for the status line and diagnostics.
enum UpdateResult: String, Codable, Equatable {
    case noUpdate, offline, server, feedRejected, updateRejected, diskFull, notWritable, canceled,
         installFailed, failed, installed,
         /// The feed has an update, but not for this Mac (system too old or too new, or Intel).
         unsupported
}

/// Classifies a Sparkle error by its whole chain, as Updates.describe writes it: every level as
/// "<domain> <code>", outermost first, joined by " < ", then " signature" when Sparkle put it
/// down to the EdDSA signature (FINAL-06). Chains measured in M0 (Sparkle 2.9.6):
///   offline          SUSparkleErrorDomain 2001 < 2001 < 2001 < NSURLErrorDomain -1004 < ...
///   feed 404         SUSparkleErrorDomain 2001 < 2001 < 2001
///   feed signature   SUSparkleErrorDomain 1000 < SUSparkleErrorDomain 3002 signature
///   DMG signature    SUSparkleErrorDomain 4005 < 10 < 3002 < 3002 signature
///   installer gone   SUSparkleErrorDomain 4005
enum UpdateErrors {
    static func classify(_ described: String) -> UpdateResult {
        let signature = described.hasSuffix(" signature")
        let chain = signature ? String(described.dropLast(" signature".count)) : described
        let levels: [(domain: String, code: Int)] = chain.components(separatedBy: " < ").compactMap { level in
            let parts = level.split(separator: " ")
            guard parts.count == 2, let code = Int(parts[1]) else { return nil }
            return (String(parts[0]), code)
        }
        guard let top = levels.first else { return .failed }
        // Our own refusal of a recently rejected build on a scheduled check (Updates.swift
        // shouldProceedWithUpdate): the rejection still stands.
        if refused(described) { return .updateRejected }
        let sparkle = { (code: Int) in levels.contains { $0.domain == "SUSparkleErrorDomain" && $0.code == code } }
        if top.domain == "SUSparkleErrorDomain" && top.code == 1001 { return .noUpdate }
        if levels.contains(where: { ($0.domain == "NSPOSIXErrorDomain" && $0.code == 28) || ($0.domain == "NSCocoaErrorDomain" && $0.code == 640) }) {
            return .diskFull
        }
        if levels.contains(where: { $0.domain == "NSURLErrorDomain" }) { return .offline }
        let feed = top.domain == "SUSparkleErrorDomain" && (top.code == 1000 || top.code == 1002 || top.code == 1004)
        if signature { return feed ? .feedRejected : .updateRejected }
        if sparkle(4012) { return .notWritable }
        if sparkle(4007) || sparkle(4008) { return .canceled }
        if feed { return .server }
        if top.domain == "SUSparkleErrorDomain" && top.code == 2001 { return .server }
        if top.domain == "SUSparkleErrorDomain" && (4000...4999).contains(top.code) { return .installFailed }
        return .failed
    }

    /// shouldProceedWithUpdate refused a build rejected in the last seven days (U18).
    static let refusalDomain = "SkydiveVoiceUpdates"
    static func refused(_ described: String) -> Bool {
        described.components(separatedBy: " < ").contains { $0 == "\(refusalDomain) 1" || $0.hasPrefix("\(refusalDomain) 1 ") }
    }
}

// MARK: - Stored state

struct RejectedBuild: Codable, Equatable {
    let build: Int
    let date: Date
}
struct UpdateInstalling: Codable, Equatable {
    let from: Int
    let to: Int
    let version: String
    /// Which install started it (UpdateModel.InstallKind): a click shows Update complete in front.
    var kind: String? = nil
}
struct UpdateCheckRecord: Codable, Equatable {
    let date: Date
    let result: UpdateResult
    /// The version an install record is about.
    var version: String?
}

/// Every update preference this feature adds lives under "updates." (U24).
struct UpdateStore {
    static let offerKey = "updates.offer"
    static let rejectedKey = "updates.rejectedBuild"
    static let installingKey = "updates.installing"
    static let migratedKey = "updates.migratedTo"
    static let noticeKey = "updates.notice"
    static let lastCheckKey = "updates.lastCheck"
    /// The menu's What's new row after an update (WhatsNew.swift).
    static let whatsNewKey = "updates.whatsNew"
    /// The version that ran last, to tell an update at launch (1.0.0 stored none).
    static let lastVersionKey = "updates.lastVersion"
    /// "Show this after updates" in Update complete; absent means on.
    static let showAfterKey = "updates.showAfterUpdate"
    static let keys = [offerKey, rejectedKey, installingKey, migratedKey, noticeKey, lastCheckKey, whatsNewKey, lastVersionKey, showAfterKey]
    /// Sparkle's own keys (SPUUpdaterSettings): written through Sparkle, read here.
    static let checksKey = "SUEnableAutomaticChecks"
    static let installKey = "SUAutomaticallyUpdate"
    /// A rejected build is not offered by scheduled checks for this long.
    static let rejectedFor: TimeInterval = 7 * 24 * 60 * 60

    let defaults: UserDefaults

    private func load<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func save<T: Encodable>(_ value: T?, _ key: String) {
        if let value, let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
    var offer: UpdateOffer? {
        get { load(Self.offerKey) }
        nonmutating set { save(newValue, Self.offerKey) }
    }
    var rejected: RejectedBuild? {
        get { load(Self.rejectedKey) }
        nonmutating set { save(newValue, Self.rejectedKey) }
    }
    var installing: UpdateInstalling? {
        get { load(Self.installingKey) }
        nonmutating set { save(newValue, Self.installingKey) }
    }
    var lastCheck: UpdateCheckRecord? {
        get { load(Self.lastCheckKey) }
        nonmutating set { save(newValue, Self.lastCheckKey) }
    }
    var whatsNew: WhatsNewRecord? {
        get { load(Self.whatsNewKey) }
        nonmutating set { save(newValue, Self.whatsNewKey) }
    }
    /// Update complete shows after updates. Written only when someone changes it.
    var showAfterUpdate: Bool {
        get { defaults.object(forKey: Self.showAfterKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.showAfterKey) }
    }

    /// An install from before this launch: setup completed or skipped, or Sparkle ran before
    /// (except a 0.4 upgrade that has not finished the 1.0 setup, which chooses in the guide).
    var existingInstall: Bool {
        defaults.bool(forKey: SetupState.completedKey) || defaults.bool(forKey: "setup.dismissed")
            || (defaults.object(forKey: "SUHasLaunchedBefore") != nil && !defaults.bool(forKey: "setup.upgradingFrom04"))
    }

    /// Call once at launch, before anything writes setup or Sparkle keys: records the running
    /// version and says whether this launch is the first on a newer version. Covers every way an
    /// update arrives (our automatic or clicked install, install on quit, Sparkle's own dialog).
    /// 1.0.0 stored no version, so an existing install without one came from 1.0.0. A fresh
    /// install is never an update.
    func launched(version running: String) -> Bool {
        let last = defaults.string(forKey: Self.lastVersionKey)
        if last != running { defaults.set(running, forKey: Self.lastVersionKey) }
        guard let last else { return existingInstall }
        return ReleaseNotes.compare(last, running) == .orderedAscending
    }

    var notice: Bool {
        get { defaults.bool(forKey: Self.noticeKey) }
        nonmutating set { if newValue { defaults.set(true, forKey: Self.noticeKey) } else { defaults.removeObject(forKey: Self.noticeKey) } }
    }

    /// The one-time move from 1.0.0 (U21, U22), before the updater starts. 1.0.0's permission
    /// prompt wrote SUEnableAutomaticChecks and, with "Check Automatically", SUAutomaticallyUpdate
    /// from its checkbox, which was unticked by default (M0 item 9). "Don't Check" was the only
    /// deliberate update choice 1.0.0 offered: it stays. An unticked box was a default, not a
    /// choice: it becomes on, once. Returns true when Settings should show the one-time note:
    /// an existing install whose automatic install goes from off to on.
    @discardableResult
    func migrate() -> Bool {
        guard defaults.integer(forKey: Self.migratedKey) < 1 else { return false }
        defaults.set(1, forKey: Self.migratedKey)
        let checks = defaults.object(forKey: Self.checksKey) as? Bool
        let install = defaults.object(forKey: Self.installKey) as? Bool
        let existing = existingInstall
        guard checks != false else { return false }
        if install == false { defaults.set(true, forKey: Self.installKey) }
        // 1.0.0's effective automatic install was off unless the box was ticked (its Info.plist
        // had no SUAutomaticallyUpdate).
        guard existing, install != true else { return false }
        notice = true
        return true
    }
}

// MARK: - Preferences

/// The two switches, as Sparkle stores them: user defaults first, then Info.plist
/// (SPUUpdaterSettings.h:25-27). Writes go through Sparkle once it is set up (`write`), so the
/// running updater reschedules; before that, and in tests, they go to user defaults.
final class UpdatePreferences {
    let defaults: UserDefaults
    let info: [String: Any]
    var write: ((_ key: String, _ value: Bool) -> Void)?
    init(defaults: UserDefaults, info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        self.defaults = defaults
        self.info = info
    }
    private func value(_ key: String) -> Bool {
        defaults.object(forKey: key) as? Bool ?? info[key] as? Bool ?? false
    }
    private func set(_ key: String, _ value: Bool) {
        if let write { write(key, value) } else { defaults.set(value, forKey: key) }
    }
    var checksDaily: Bool {
        get { value(UpdateStore.checksKey) }
        set { set(UpdateStore.checksKey, newValue) }
    }
    /// The stored choice. It counts only while daily checks are on (`automatic`).
    var installsAutomatically: Bool {
        get { value(UpdateStore.installKey) }
        set { set(UpdateStore.installKey, newValue) }
    }
    var automatic: Bool { checksDaily && installsAutomatically }
}

// MARK: - The model

/// A scheduled piece of work that can be cancelled (a settle, the watchdog, the probe).
final class UpdateTimer {
    private var cancelling: (() -> Void)?
    init(_ cancel: @escaping () -> Void) { cancelling = cancel }
    func cancel() { cancelling?(); cancelling = nil }
}

@MainActor
final class UpdateModel: ObservableObject {
    enum InstallKind: String { case automatic, click }
    enum Choice { case skip, install, dismiss }
    /// Sparkle's update stages (SPUUserUpdateStage).
    enum Stage: Int { case notDownloaded = 0, downloaded = 1, installing = 2 }

    struct Host {
        /// The cheap parts of the snapshot: everything but the microphone and the overlay.
        var snapshot: (_ click: Bool) -> SafeSnapshot = { _ in SafeSnapshot() }
        /// Another app uses the microphone, read fresh (MicGuard.inUseNow).
        var microphone: () -> Bool = { false }
        /// Skydive's overlay now (nil: unknown) and when it was last seen. Reading it stamps
        /// the time when it is on screen or unknown.
        var overlay: () -> (visible: Bool?, lastSeen: Double?) = { (false, nil) }
        var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var date: () -> Date = Date.init
        var after: (_ seconds: Double, _ work: @escaping () -> Void) -> UpdateTimer = { seconds, work in
            let item = DispatchWorkItem(block: work)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
            return UpdateTimer { item.cancel() }
        }
        var every: (_ seconds: Double, _ work: @escaping () -> Void) -> UpdateTimer = { seconds, work in
            let timer = Timer(timeInterval: seconds, repeats: true) { _ in work() }
            timer.tolerance = 2
            RunLoop.main.add(timer, forMode: .common)
            return UpdateTimer { timer.invalidate() }
        }
        var sessionInProgress: () -> Bool = { false }
        var checkInBackground: () -> Void = {}
        var checkForUpdates: () -> Void = {}
        /// Closes Sparkle's status window while its Install and Relaunch waits (R4).
        var dismissSparkle: () -> Void = {}
        /// Daily checks and automatic install are both on.
        var automatic: () -> Bool = { true }
        /// Starts (true) or stops the microphone's event listeners. Returns whether they
        /// report reliably; when not, the probe covers the microphone too.
        var listenToMicrophone: (Bool) -> Bool = { _ in false }
        /// App-wide window-close and sheet-end observers.
        var watchWindows: (Bool) -> Void = { _ in }
        /// Rehearsal builds' event log.
        var event: (String) -> Void = { _ in }
        /// The menu bar icon and menu read the model again.
        var changed: () -> Void = {}
    }

    static let settle = 1.0
    static let watchdog = 15.0
    /// How long the termination our call asked for may still arrive (an authorization prompt can
    /// take a while): until then the automatic install does not call again, and after it a quit
    /// from anywhere else is no longer taken for the updater's (Neon 5 #1, #2).
    static let terminationWindow = 60.0
    static let probeInterval = 10.0
    /// Failed automatic installs allowed per launch.
    nonisolated static let automaticAttempts = 2

    var host = Host()
    let store: UpdateStore
    let runningBuild: Int
    let runningVersion: String

    @Published private(set) var phase: UpdatePhase = .idle
    @Published private(set) var clickPending = false
    @Published private(set) var blocker: UpdateBlocker?
    @Published private(set) var settling = false
    @Published private(set) var lastCheck: UpdateCheckRecord?
    @Published private(set) var rejected: RejectedBuild?
    /// Failed install attempts this launch (automatic and clicked).
    @Published private(set) var attempts = 0
    @Published private(set) var lastInstallFailed = false
    /// The updater runs (from Applications, setup done or skipped).
    @Published var started = false
    /// Sparkle's canCheckForUpdates, for the idle Check for Updates control.
    @Published var canCheck = false
    /// Settings shows the one-time 1.0.1 note while this is set (U22).
    @Published private(set) var notice = false

    private var block: (() -> Void)?
    private var postponed: (() -> Void)?
    private var settleTimer: UpdateTimer?
    private var watchdogTimer: UpdateTimer?
    private var probe: UpdateTimer?
    private var listening = false
    private var micReliable = false
    private var watching = false
    /// The install this launch started and is waiting on, for the controls and the retry count.
    /// The watchdog ends it after 15 s.
    private(set) var ownInstall: InstallKind?
    /// The Sparkle termination our call asked for, which can still arrive after the watchdog
    /// gave up on it: it keeps the gate of the install that asked (F3). Cleared when the app
    /// terminates, the session ends or the termination is cancelled.
    private var outstanding: InstallKind? {
        didSet { if outstanding == nil { outstandingSince = nil } }
    }
    /// When our last call asked for termination.
    private var outstandingSince: Double?
    /// The call's termination can still come: the automatic install waits for it.
    private var awaitingTermination: Bool {
        guard outstanding != nil, let since = outstandingSince else { return false }
        return host.clock() - since < Self.terminationWindow
    }
    private var awaitTimer: UpdateTimer?
    /// The current attempt's failure or deferral was counted (once per attempt).
    private var attemptCounted = false
    private(set) var quitting = false
    /// applicationShouldTerminate said yes. Not final: if the app is still running a minute later
    /// (a logout someone cancelled), updates wait for the safe moment again (Neon 5 #1).
    private var terminating = false
    /// applicationWillTerminate ran: final.
    private var terminated = false
    private var powerOffTimer: UpdateTimer?
    private var terminationTimer: UpdateTimer?
    /// This launch is the first on a build our own install started (automatic or clicked), and
    /// which kind it was (nil for a record written before the kind was stored).
    private(set) var installedOnLaunch = false
    private(set) var installedKind: InstallKind?
    /// Update complete shows after updates (its checkbox and Settings > General > Updates).
    @Published var showAfterUpdates: Bool {
        didSet { if showAfterUpdates != oldValue { store.showAfterUpdate = showAfterUpdates } }
    }
    /// The person chose Install in Sparkle's window, so its download is shown.
    private var userInstall = false
    /// This cycle is a check the person asked for (Sparkle shows what it finds).
    private var userCheck = false
    /// The update this cycle is about (for a rejection, which names no build).
    private var inFlight: UpdateOffer?
    /// After an abort that followed our block call: re-stage once the cycle ends.
    private var rearm = false
    private var lastHeld: UpdateBlocker?

    init(store: UpdateStore, runningBuild: Int, runningVersion: String, now: Date = Date()) {
        self.store = store
        self.runningBuild = runningBuild
        self.runningVersion = runningVersion
        showAfterUpdates = store.showAfterUpdate
        // Clean what an earlier run left, before anything is drawn (U16, U17, U18).
        if let offer = store.offer, offer.build <= runningBuild { store.offer = nil }
        if let installing = store.installing {
            store.installing = nil
            installedOnLaunch = installing.to == runningBuild
            if installedOnLaunch { installedKind = installing.kind.flatMap(InstallKind.init(rawValue:)) }
            store.lastCheck = UpdateCheckRecord(date: now, result: installedOnLaunch ? .installed : .installFailed,
                                                version: installing.version)
        }
        if let rejected = store.rejected,
           rejected.build <= runningBuild || now.timeIntervalSince(rejected.date) >= UpdateStore.rejectedFor {
            store.rejected = nil
        }
        phase = store.offer.map { .available($0) } ?? .idle
        lastCheck = store.lastCheck
        rejected = store.rejected
        notice = store.notice
    }

    // MARK: State the controls read

    /// A click does something now.
    var actionable: Bool {
        guard started, ownInstall == nil, !clickPending else { return false }
        switch phase {
        case .idle: return canCheck
        case .available, .ready: return true
        case .downloading, .restarting: return false
        }
    }
    /// The automatic install may run (switches on, attempts left).
    private var automaticEligible: Bool {
        phase.held && host.automatic() && attempts < Self.automaticAttempts && !quitting
    }
    /// Something waits for the safe moment.
    var pending: Bool { (automaticEligible || (clickPending && phase.held)) && heldBlock && ownInstall == nil && !terminating }
    var heldBlock: Bool { block != nil || postponed != nil }

    // MARK: Sparkle's events (Updates.swift, on the main thread)

    /// SPUUpdaterDelegate didFindValidUpdate. With automatic install on nothing is shown or
    /// stored before Sparkle staged it (U15); a click's check always shows it.
    func found(_ offer: UpdateOffer) {
        inFlight = offer
        lastInstallFailed = false
        if let rejected, offer.build > rejected.build { clearRejected() }
        if phase.held { return }
        if case .downloading = phase { return }
        if host.automatic() && !userCheck { return }
        offerAvailable(offer)
    }

    /// The feed's latest eligible signed result replaces an unstaged offer, even a lower build.
    private func offerAvailable(_ offer: UpdateOffer) {
        store.offer = offer
        if phase != .available(offer) { phase = .available(offer) }
        host.changed()
    }

    /// SPUUpdaterDelegate updaterDidNotFindUpdate(_:error:) with SPUNoUpdateFoundReason
    /// (SUErrors.h:84-104). Every known reason means the feed has nothing for this Mac: an
    /// unstaged offer is cleared. Unknown keeps it.
    func notFound(reason: Int) {
        inFlight = nil
        lastInstallFailed = false
        // System too old or too new, or a Mac the build does not run on: never "the latest".
        record((3...5).contains(reason) ? .unsupported : .noUpdate)
        guard (1...5).contains(reason) else { return }
        clearOffer()
    }

    /// shouldProceedWithUpdate: a rejected build is refused for scheduled checks only, for
    /// seven days; a click retries it (U18).
    func shouldProceed(build: Int, background: Bool) -> Bool {
        guard background, let rejected, rejected.build == build,
              host.date().timeIntervalSince(rejected.date) < UpdateStore.rejectedFor else { return true }
        host.event("refused \(build)")
        return false
    }

    func choice(_ choice: Choice, offer: UpdateOffer) {
        switch choice {
        case .skip:
            userInstall = false
            if !phase.held { clearOffer() }
        case .install: userInstall = true
        case .dismiss: break
        }
    }

    func willDownload(_ offer: UpdateOffer) {
        inFlight = offer
        guard userInstall, !phase.held else { return }
        phase = .downloading(offer)
        host.changed()
    }
    func downloadFailed(_ described: String) {
        record(UpdateErrors.classify(described))
        backToAvailable()
    }
    func downloadCancelled() {
        userInstall = false
        backToAvailable()
    }
    private func backToAvailable() {
        if case let .downloading(offer) = phase { offerAvailable(offer) }
    }
    /// A clicked download Sparkle extracted (2.9.6 reports it before validating, R18).
    func extracted(_ offer: UpdateOffer) {
        inFlight = offer
        if case .downloading = phase {
            phase = .ready(offer, held: false)
            host.changed()
        }
    }

    /// willInstallUpdateOnQuit: verified and staged; Sparkle keeps the update cycle stalled until
    /// the block runs or the app quits (SPUUpdaterDelegate.h:430-437).
    func staged(_ offer: UpdateOffer, block: @escaping () -> Void) {
        inFlight = offer
        self.block = block
        rearm = false
        attemptCounted = false
        lastInstallFailed = false
        if let rejected, offer.build >= rejected.build { clearRejected() }
        store.offer = offer
        phase = .ready(offer, held: true)
        host.event("ready \(offer.build)")
        host.changed()
        reevaluate()
    }

    /// willHandleShowingUpdate. An update Sparkle shows itself (a click, or one it could not
    /// stage, such as an unwritable folder, M0 item 6) is available. Downloaded is not ready:
    /// only a staged update (or a clicked one Sparkle extracted) is (U15).
    func showing(_ offer: UpdateOffer, stage: Stage, handled: Bool, userInitiated: Bool) {
        inFlight = offer
        if handled { host.event("shown-window \(userInitiated ? "clicked" : "scheduled")") }
        if case let .ready(current, true) = phase, current.build == offer.build { return }
        if case .downloading = phase { return }
        if case .ready(_, false) = phase, stage == .installing { return }
        offerAvailable(offer)
    }

    /// shouldPostponeRelaunchForUpdate. Our own call (the held block, or this handler when we
    /// call it) goes ahead. Sparkle's Install and Relaunch button is a click: its handler is
    /// always kept and goes through the click gate and its 1 s settle like our own controls, so
    /// a termination cancelled in the gap still has it (F1). Sparkle's window closes (it would
    /// otherwise keep showing an enabled button that does nothing, M0 item 8); the handler still
    /// installs after that, and calling it again after a cancelled termination goes straight to
    /// termination, as the staged block does (M0 items 5 and 8).
    func postpone(_ offer: UpdateOffer, handler: @escaping () -> Void) -> Bool {
        if outstanding != nil { return false }
        postponed = handler
        attemptCounted = false
        phase = .ready(offer, held: true)
        clickPending = true
        host.event("postponed")
        host.dismissSparkle()
        host.changed()
        reevaluate()
        return true
    }

    func willRelaunch() {
        if let offer = phase.offer, phase != .restarting(offer) {
            phase = .restarting(offer)
            host.changed()
        }
    }

    /// didAbortWithError.
    func aborted(_ described: String) {
        // A scheduled check refused a build rejected in the last seven days: it stays rejected,
        // with its first date (S5).
        if UpdateErrors.refused(described) {
            host.event("refused-check")
            record(.updateRejected)
            return
        }
        let result = UpdateErrors.classify(described)
        if result == .noUpdate { return }
        if holdsSession {
            endHeldSession(result)
            return
        }
        record(result)
        if result == .updateRejected {
            if let offer = inFlight ?? phase.offer { rejected = RejectedBuild(build: offer.build, date: host.date()); store.rejected = rejected }
            userInstall = false
            if !phase.held { clearOffer() }
            return
        }
        backToAvailable()
    }

    /// didFinishUpdateCycleForUpdateCheck. A cycle that ends with a clicked download or a
    /// clicked, extracted update still unfinished (a dismissed window) shows it as available
    /// again; a staged one stays (lead round 3).
    func cycleFinished() {
        userInstall = false
        userCheck = false
        if !isRestarting {
            switch phase {
            case let .downloading(offer), let .ready(offer, false): offerAvailable(offer)
            default: break
            }
        }
        if rearm {
            rearm = false
            if host.automatic() && attempts < Self.automaticAttempts && !quitting {
                _ = host.after(0) { [weak self] in
                    guard let self, !self.host.sessionInProgress() else { return }
                    self.host.event("restage")
                    self.host.checkInBackground()
                }
            }
        }
    }

    private var isRestarting: Bool { if case .restarting = phase { return true }; return false }

    /// This launch holds Sparkle's session: a staged block, a postponed Install and Relaunch, or
    /// an install we started. While one is held no other session runs (M0 items 3 and 11), so an
    /// abort is always about it.
    private var holdsSession: Bool { heldBlock || phase.held || outstanding != nil || ownInstall != nil || isRestarting }

    /// Sparkle aborted the held session, before or after our call (an installer that died, a
    /// relaunch that failed, a cancelled authorization). The session is over and its handlers no
    /// longer do anything (M0 item 12), whatever the watchdog decided before. Both go with
    /// everything waiting on them; the update shows as available and, with automatic install
    /// on and attempts left, the cycle's end stages it again with a fresh block (F2).
    private func endHeldSession(_ result: UpdateResult) {
        cancelSettle()
        stopWork()
        block = nil
        postponed = nil
        outstanding = nil
        clickPending = false
        blocker = nil
        lastHeld = nil
        userInstall = false
        let kept: Set<UpdateResult> = [.notWritable, .canceled, .diskFull, .updateRejected, .installFailed]
        let recorded = kept.contains(result) ? result : .installFailed
        failedAttempt("abort", result: recorded)
        if result == .updateRejected {
            if let offer = inFlight ?? phase.offer { rejected = RejectedBuild(build: offer.build, date: host.date()); store.rejected = rejected }
            store.offer = nil
            phase = .idle
            host.changed()
            return
        }
        if let offer = phase.offer { offerAvailable(offer) } else { host.changed() }
        // Staged again only after a failed install. A cancelled password prompt, a full disk or a
        // read-only folder would fail the same way at once: the next daily check or a click
        // tries again (Neon 5 #3).
        rearm = recorded == .installFailed
    }

    // MARK: The person

    /// The menu's update row, the Settings footer button and Help's Check for Updates.
    func click() {
        guard started, ownInstall == nil else { return }
        switch phase {
        case .ready(_, true) where heldBlock:
            // Already waiting: look again now (the folder may be writable again, a window closed).
            if clickPending { reevaluate(); return }
            clickPending = true
            host.event("click")
            host.changed()
            reevaluate()
        case .ready(_, false), .idle, .available, .ready:
            userCheck = true
            host.checkForUpdates()
        case .downloading, .restarting:
            break
        }
    }

    /// One of the two switches changed (Settings, the Setup Guide, or Sparkle's own checkbox).
    /// Off: the held block stays and only the automatic call stops (U7). On while an update is
    /// offered: download it now when no session holds it (U51, M0 item 7).
    func automaticChanged() {
        if host.automatic(), case .available = phase, !host.sessionInProgress() {
            host.event("download-now")
            host.checkInBackground()
        }
        reevaluate()
    }

    /// This launch runs a newer version than the last one, and no install of ours started it
    /// (Sparkle installed on quit, or the person installed it by hand): an earlier "didn't install"
    /// is over, so the status says what is true now (Neon 5 #4).
    func updatedWithoutMarker() {
        guard !installedOnLaunch else { return }
        lastInstallFailed = false
        record(.installed)
    }

    /// UpdateStore.migrate decided the one-time note applies (U22).
    func migrated() { notice = true }
    /// Settings opened: the one-time note has been seen (it stays until that window closes).
    func noticeSeen() { store.notice = false }
    func settingsClosed() {
        if notice && !store.notice { notice = false }
    }

    // MARK: Quitting

    /// Quit, SIGTERM and logout: Sparkle installs a staged update on quit; nothing here may
    /// start or stop an install from now on (U11).
    func quit() {
        quitting = true
        powerOffTimer?.cancel()
        powerOffTimer = nil
        cancelSettle()
        stopWork()
    }
    /// How long a logout or shutdown may take before a cancelled one is assumed.
    static let powerOffGrace = 60.0
    /// NSWorkspace.willPowerOffNotification: like Quit, unless the person or another app cancels
    /// the logout. Then this app was never asked to quit and is still running a minute later, and
    /// updates wait for the safe moment again (S7).
    func powerOff() {
        guard !terminated, powerOffTimer == nil else { return }
        quit()
        powerOffTimer = host.after(Self.powerOffGrace) { [weak self] in
            guard let self, self.quitting, !self.terminated else { return }
            self.powerOffTimer = nil
            self.quitting = false
            self.terminating = false
            self.terminationTimer?.cancel()
            self.terminationTimer = nil
            self.host.event("quit-cancelled")
            self.reevaluate()
        }
    }

    /// applicationShouldTerminate. Returns false to cancel. Termination reaches the app a few
    /// milliseconds after our block call, on a later run-loop turn, and a window or a modal
    /// alert opened in between did not stop it (M0 item 14), so an install the updater started
    /// runs its gate once more here. Explicit Quit, SIGTERM, logout and every other quit are
    /// never cancelled.
    /// The gate is the one of the install that asked for this termination, also when it arrives
    /// after the watchdog gave up on it (F3). A cancel is a deferral, not a failed install (S6):
    /// it counts toward the attempts once, so the gap can never loop, and the click, if it was
    /// one, waits again with the same handler.
    func shouldTerminate() -> Bool {
        // The call's termination comes within the window or not at all: later, a quit is someone
        // else's and is never cancelled (Neon 5 #1).
        if outstanding != nil && !awaitingTermination { outstanding = nil }
        guard !quitting, !terminating, let kind = outstanding else { return agreeToTerminate() }
        if let blocker = gate(click: kind == .click, fresh: true) {
            outstanding = nil
            failedAttempt("cancelled \(blocker.rawValue)", result: nil)
            if let offer = phase.offer, heldBlock { phase = .ready(offer, held: true) }
            if kind == .click && heldBlock { clickPending = true }
            self.blocker = blocker
            host.changed()
            _ = host.after(0) { [weak self] in self?.reevaluate() }
            return false
        }
        return agreeToTerminate()
    }
    /// Yes to termination. Nothing starts from now on, unless the app is still running a minute
    /// later (another app cancelled a logout after this one agreed): then it is as before.
    private func agreeToTerminate() -> Bool {
        terminating = true
        terminationTimer?.cancel()
        terminationTimer = host.after(Self.powerOffGrace) { [weak self] in
            guard let self, self.terminating, !self.terminated else { return }
            self.terminationTimer = nil
            self.terminating = false
            self.outstanding = nil
            self.host.event("terminate-cancelled")
            self.reevaluate()
        }
        return true
    }
    func willTerminate() {
        terminated = true
        terminating = true
        terminationTimer?.cancel()
        terminationTimer = nil
        awaitTimer?.cancel()
        awaitTimer = nil
        powerOffTimer?.cancel()
        powerOffTimer = nil
        cancelSettle()
        watchdogTimer?.cancel()
        watchdogTimer = nil
        stopWork()
    }

    // MARK: The safe moment

    /// Runs the gate when something waits; otherwise one comparison. Called from the app's
    /// icon refresh, window and sheet notifications, the menu closing, the microphone listeners
    /// and the probe. Idempotent: at most one settle is pending.
    func reevaluate() {
        // host.changed redraws the menu bar icon, which asks again: never re-enter.
        guard !evaluating else { return }
        evaluating = true
        defer { evaluating = false }
        let before = (blocker, settling)
        defer { if before != (blocker, settling) { host.changed() } }
        guard pending else {
            stopWork()
            cancelSettle()
            // A click never waits without a handler to call: the control is clickable again (F1).
            if clickPending && ownInstall == nil && !(phase.held && heldBlock) { clickPending = false }
            if blocker != nil { blocker = nil }
            return
        }
        let click = clickPending
        let found = gate(click: click, fresh: false)
        if found != blocker { blocker = found }
        if let found {
            cancelSettle()
            if found != lastHeld { host.event("held \(found.rawValue)") }
            lastHeld = found
        } else if !click && awaitingTermination {
            // Our last call may still terminate the app (a password prompt can take a while):
            // never call again on top of it; look once the window has passed (Neon 5 #2).
            cancelSettle()
            if awaitTimer == nil, let since = outstandingSince {
                awaitTimer = host.after(max(0.1, since + Self.terminationWindow - host.clock())) { [weak self] in
                    self?.awaitTimer = nil
                    self?.reevaluate()
                }
            }
        } else if settleTimer == nil {
            lastHeld = nil
            settling = true
            settleTimer = host.after(Self.settle) { [weak self] in self?.settled() }
        }
        syncWork()
    }
    private var evaluating = false
    private var queued = false
    /// For frequent callers (the menu bar icon's refresh): one evaluation per quarter second at
    /// most, and only while something waits.
    func reevaluateSoon() {
        guard pending, !queued else { return }
        queued = true
        _ = host.after(0.25) { [weak self] in
            self?.queued = false
            self?.reevaluate()
        }
    }

    /// The first blocker. `fresh` (the settle's final check and termination) reads everything.
    /// Otherwise the microphone (Core Audio's process list) and the overlay (the window list) are
    /// read only when they can decide (S2): never when something before them in the order
    /// blocks, and for the automatic install never while a cheap blocker (a window, the menu, the
    /// voice files, an unwritable folder, or Skydive well inside its quiet minutes) holds it. Near
    /// the end of the quiet minutes the overlay is read first; on screen, the microphone is not.
    private func gate(click: Bool, fresh: Bool) -> UpdateBlocker? {
        var s = host.snapshot(click)
        s.quitting = quitting
        // settled() calls Sparkle's postponed handler when there is one, else the staged block.
        s.sparkleInstall = postponed != nil
        let now = host.clock()
        lastSkydive = s.skydive
        if !fresh, let early = SafeMoment.blocker(s, click: click, now: now) {
            if SafeMoment.rank(early) < SafeMoment.rank(.microphone) { return early }
            if !click {
                if early != .skydiveRecent { return early }
                // The probe keeps looking at the overlay meanwhile.
                if let seen = s.lastOverlaySeen, now - seen < SafeMoment.quietPeriod - Self.probeInterval { return early }
            }
        }
        if s.skydive {
            let seen = host.overlay()
            s.overlay = seen.visible
            s.lastOverlaySeen = seen.lastSeen
            if !fresh && !click, let skydive = SafeMoment.blocker(s, click: false, now: now) { return skydive }
        }
        s.microphone = host.microphone()
        return SafeMoment.blocker(s, click: click, now: now)
    }
    private var lastSkydive = false

    private func settled() {
        settleTimer = nil
        settling = false
        guard pending, !quitting else { reevaluate(); return }
        let kind: InstallKind = clickPending ? .click : .automatic
        if kind == .automatic && awaitingTermination { reevaluate(); return }
        if let found = gate(click: kind == .click, fresh: true) {
            blocker = found
            host.event("held \(found.rawValue)")
            lastHeld = found
            syncWork()
            host.changed()
            return
        }
        guard let offer = phase.offer else { return }
        begin(kind, offer: offer)
        let handler = postponed ?? block
        handler?()
    }

    /// The install starts: recorded, the watchdog armed, then (by the caller) Sparkle's block.
    private func begin(_ kind: InstallKind, offer: UpdateOffer) {
        ownInstall = kind
        outstanding = kind
        outstandingSince = host.clock()
        attemptCounted = false
        clickPending = false
        blocker = nil
        store.installing = UpdateInstalling(from: runningBuild, to: offer.build, version: offer.version, kind: kind.rawValue)
        phase = .restarting(offer)
        stopWork()
        host.event("install \(offer.build)")
        watchdogTimer = host.after(Self.watchdog) { [weak self] in self?.watchdogFired() }
        host.changed()
    }

    /// Nothing terminated within 15 seconds of the call: a failed attempt. The handler is kept
    /// (one whose install did not start still works, M0 item 5) unless Sparkle aborts the session
    /// later (F2); a termination that still arrives keeps its gate (F3).
    private func watchdogFired() {
        watchdogTimer = nil
        guard ownInstall != nil, !terminating else { return }
        host.event("watchdog")
        if let offer = phase.offer { phase = .ready(offer, held: heldBlock) }
        // The install may still finish (a slow authorization): the marker stays, so the next
        // launch knows which version it was (Neon 5 #2). A new call or an abort replaces it.
        failedAttempt("watchdog", result: .installFailed, keepMarker: true)
        host.changed()
        reevaluate()
    }

    /// An attempt ended without installing. `result` is set for a real failure (recorded, and
    /// the status says it did not install); nil for a deferral (S6). Either way the install
    /// marker goes at once (S4) and the attempt counts once.
    private func failedAttempt(_ why: String, result: UpdateResult?, keepMarker: Bool = false) {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        ownInstall = nil
        if !keepMarker { store.installing = nil }
        if !attemptCounted {
            attempts += 1
            attemptCounted = true
        }
        if let result {
            lastInstallFailed = true
            record(result)
        }
        host.event("attempt-failed \(attempts) \(why)")
    }

    private func cancelSettle() {
        settleTimer?.cancel()
        settleTimer = nil
        if settling { settling = false }
    }

    /// Work that exists only while something waits (U13): window observers, the microphone's
    /// listeners while it is the remaining blocker, and the ~10 s probe while a Skydive process
    /// exists (lead round 3: so a Skydive session never goes unobserved and the 30 quiet
    /// minutes are real) or while the microphone's listeners cannot report.
    private func syncWork() {
        if !watching { watching = true; host.watchWindows(true) }
        let mic = blocker == .microphone
        if mic && !listening { listening = true; micReliable = host.listenToMicrophone(true) }
        else if mic { micReliable = host.listenToMicrophone(true) }
        else if listening { listening = false; micReliable = false; _ = host.listenToMicrophone(false) }
        let probing = lastSkydive || (mic && !micReliable)
        if probing && probe == nil {
            probe = host.every(Self.probeInterval) { [weak self] in self?.probeTick() }
        } else if !probing, let running = probe {
            running.cancel()
            probe = nil
        }
    }
    private func stopWork() {
        awaitTimer?.cancel()
        awaitTimer = nil
        if watching { watching = false; host.watchWindows(false) }
        if listening { listening = false; micReliable = false; _ = host.listenToMicrophone(false) }
        probe?.cancel()
        probe = nil
    }
    var probeRunning: Bool { probe != nil }
    var listeningToMicrophone: Bool { listening }
    var watchingWindows: Bool { watching }

    /// The probe: reads the overlay (which stamps it when seen) whatever else blocks, then
    /// evaluates again.
    func probeTick() {
        if lastSkydive { _ = host.overlay() }
        reevaluate()
    }

    // MARK: Records

    private func record(_ result: UpdateResult) {
        let entry = UpdateCheckRecord(date: host.date(), result: result)
        lastCheck = entry
        store.lastCheck = entry
    }
    private func clearOffer() {
        store.offer = nil
        if !phase.held, !isRestarting, phase != .idle {
            phase = .idle
            host.changed()
        }
    }
    private func clearRejected() {
        rejected = nil
        store.rejected = nil
    }

    var diagnostics: UpdateDiagnostics {
        UpdateDiagnostics(lastCheck: lastCheck, pending: phase.offer?.version, rejected: rejected, attempts: attempts)
    }

    #if TESTING
    /// Snapshot scenes: show a state without going through Sparkle's events.
    func preview(phase: UpdatePhase, clickPending: Bool = false, blocker: UpdateBlocker? = nil, lastCheck: UpdateCheckRecord? = nil,
                 attempts: Int = 0, failed: Bool = false, notice: Bool = false, started: Bool = true, canCheck: Bool = true) {
        self.phase = phase
        self.clickPending = clickPending
        self.blocker = blocker
        self.lastCheck = lastCheck
        self.attempts = attempts
        self.lastInstallFailed = failed
        self.notice = notice
        self.started = started
        self.canCheck = canCheck
    }
    #endif
}

/// The update lines Copy diagnostics adds (U30). States only, no paths.
struct UpdateDiagnostics: Equatable {
    var lastCheck: UpdateCheckRecord?
    var pending: String?
    var rejected: RejectedBuild?
    var attempts = 0
}

// MARK: - Copy

/// Every string the update controls show (plan 3.4). Plain words, no em dashes.
enum UpdateCopy {
    static let check = "Check for Updates"
    static let checkHelp = "Signed updates from GitHub Releases"
    static let unavailableHelp = "Available once Skydive Voice runs from Applications and setup is done"
    static let updateHelp = "Skydive Voice restarts in a few seconds. Your settings, history and voice stay."
    /// Available, not downloaded: a click shows Sparkle's window with the notes and Install Update.
    static let availableHelp = "Shows the update so you can install it. Your settings, history and voice stay."
    static let availableHint = "Shows the update so you can install it."
    /// The menu bar icon's tooltip ends with this.
    static func tooltip(_ phase: UpdatePhase) -> String {
        switch phase {
        case .available: return " · Update available"
        case .ready: return " · Update ready"
        default: return ""
        }
    }
    static let notice = "New in 1.0.1: updates now install by themselves when you’re not using Skydive and nothing is playing. You can turn this off below."
    static let checksTitle = "Check for updates daily"
    static let installTitle = "Install updates automatically"
    static let installHint = "Updates download in the background and install when you’re not using Skydive and nothing is playing. Skydive Voice restarts in a few seconds and keeps your settings, history and voice. Quitting Skydive Voice also installs an update that is ready."
    static let checksOffHint = "Turn on daily checks to install updates automatically."

    /// The words after "Updating" (menu) or "Updates" (Settings) while a click waits.
    static func reason(_ blocker: UpdateBlocker) -> String {
        switch blocker {
        case .answer, .paused: return "after this answer"
        case .skydiveOverlay, .skydiveRecent: return "when Skydive’s panel closes"
        case .microphone: return "when the microphone is free"
        case .setupGuide: return "when setup is closed"
        // A download, a repair or Remove data (Neon 5 #8).
        case .voiceFiles: return "when the voice files are ready"
        case .recording: return "when shortcut recording ends"
        case .notWritable: return "when the app folder is writable"
        case .menu: return "when the menu closes"
        case .modal, .window, .quitting: return "when the other window closes"
        }
    }
    /// Settings, About and Help while the app's folder is not writable: why the update waits.
    static func notWritableStatus(_ version: String) -> String {
        "Update ready: \(version). It waits because your account can’t change the folder Skydive Voice is in."
    }

    /// The menu's update row.
    static func menuTitle(_ model: UpdateModelState) -> String {
        if model.clickPending && model.blocker == .quitting { return "Quitting…" }
        if model.clickPending, let blocker = model.blocker { return "Updating \(reason(blocker))…" }
        if model.clickPending && model.settling { return "Restarting…" }
        switch model.phase {
        case .idle: return "Check for Updates…"
        case let .available(o), let .ready(o, _): return "Update to \(o.version)…"
        case let .downloading(o): return "Downloading \(o.version)…"
        case .restarting: return "Restarting…"
        }
    }
    /// The Settings footer's control.
    static func footerTitle(_ model: UpdateModelState) -> String {
        if model.clickPending && model.blocker == .quitting { return "Quitting…" }
        if model.clickPending, let blocker = model.blocker { return "Updates \(reason(blocker))" }
        if model.clickPending && model.settling { return "Restarting…" }
        switch model.phase {
        case .idle: return check
        case let .available(o), let .ready(o, _): return "Update to \(o.version)"
        case let .downloading(o): return "Downloading \(o.version)…"
        case .restarting: return "Restarting…"
        }
    }
    static func accessibilityLabel(_ model: UpdateModelState) -> String {
        guard let offer = model.phase.offer, model.phase.showsUpdate, !model.clickPending else { return footerTitle(model) }
        return "Update Skydive Voice to \(offer.version)"
    }
    static func accessibilityHint(_ model: UpdateModelState) -> String {
        guard let offer = model.phase.offer, model.phase.showsUpdate, !model.clickPending else { return "" }
        let base: String
        if case .available = model.phase { base = availableHint } else { base = "Restarts Skydive Voice in a few seconds. Your settings stay." }
        return base + (offer.critical ? " Important fix." : "")
    }
    static func help(_ model: UpdateModelState) -> String {
        guard let offer = model.phase.offer, model.phase.showsUpdate else { return model.started ? checkHelp : unavailableHelp }
        if case .available = model.phase { return availableHelp + (offer.critical ? " Important fix." : "") }
        return updateHelp + (offer.critical ? " Important fix." : "")
    }

    /// Settings > General and About. Never "up to date" without a check that found nothing.
    static func status(_ model: UpdateModelState, now: Date = Date(), calendar: Calendar = .current) -> String {
        switch model.phase {
        case let .ready(o, _):
            if model.blocker == .notWritable { return notWritableStatus(o.version) }
            if model.attempts >= UpdateModel.automaticAttempts {
                return "Update ready: \(o.version). It installs the next time Skydive Voice quits or restarts."
            }
            if model.lastInstallFailed { return "The last update didn’t install. Choose Update to try again." }
            return "Update ready: \(o.version)."
        case let .available(o):
            if model.lastInstallFailed { return "The last update didn’t install. Choose Update to try again." }
            return "Update available: \(o.version)."
        case let .downloading(o): return "Downloading \(o.version)."
        case let .restarting(o): return "Installing \(o.version)."
        case .idle: break
        }
        guard let last = model.lastCheck else { return "Not checked yet." }
        switch last.result {
        case .noUpdate: return "Checked \(when(last.date, now: now, calendar: calendar)). You have the latest version."
        case .installed: return "Updated to \(last.version ?? model.runningVersion) \(when(last.date, now: now, calendar: calendar))."
        case .offline: return "Last check didn’t work: no internet connection."
        case .server: return "Last check didn’t work: the update server didn’t answer."
        case .feedRejected: return "Last check didn’t work: the list of updates wasn’t signed correctly."
        case .updateRejected: return "An update was rejected because its signature didn’t match. You still have the version that works."
        case .diskFull: return "Last update didn’t download: the disk is full."
        case .installFailed, .notWritable, .canceled: return "The last update didn’t install. You still have the version that works."
        case .failed: return "Last check didn’t work. Skydive Voice tries again tomorrow."
        case .unsupported: return "Checked \(when(last.date, now: now, calendar: calendar)). The newest update doesn’t run on this Mac."
        }
    }
    /// "today at 9:41", "yesterday at 9:41", "on Dec 14 at 9:41".
    static func when(_ date: Date, now: Date, calendar: Calendar) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday at \(time)"
        }
        return "on \(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }
    static func result(_ result: UpdateResult) -> String {
        switch result {
        case .noUpdate: return "no update"
        case .offline: return "offline"
        case .server: return "server did not answer"
        case .feedRejected: return "feed rejected"
        case .updateRejected: return "update rejected"
        case .diskFull: return "disk full"
        case .notWritable: return "install failed (no permission)"
        case .canceled: return "install canceled"
        case .installFailed: return "install failed"
        case .failed: return "check failed"
        case .installed: return "installed"
        case .unsupported: return "no update for this Mac"
        }
    }
}

/// What the copy reads from the model, so tests and snapshots can pass plain values.
struct UpdateModelState: Equatable {
    var phase: UpdatePhase = .idle
    var clickPending = false
    var blocker: UpdateBlocker?
    var settling = false
    var lastCheck: UpdateCheckRecord?
    var attempts = 0
    var lastInstallFailed = false
    var started = true
    var runningVersion = "1.0.1"
}

extension UpdateModel {
    var state: UpdateModelState {
        UpdateModelState(phase: phase, clickPending: clickPending, blocker: blocker, settling: settling, lastCheck: lastCheck,
                         attempts: attempts, lastInstallFailed: lastInstallFailed, started: started, runningVersion: runningVersion)
    }
}

/// The menu bar icon's VoiceOver label: the app, its mode, what is playing and an update that
/// waits, so the icon says what the picture shows (Opus F10).
enum StatusItemLabel {
    static func text(mode: ReplyMode, playing: Bool, paused: Bool, update: Bool) -> String {
        var parts = ["Skydive Voice"]
        switch mode {
        case .off: parts.append("monitoring off")
        case .manual: parts.append("manual playback")
        case .automatic: parts.append("automatic replies on")
        }
        if paused { parts.append("paused") } else if playing { parts.append("speaking") }
        if update { parts.append("update available") }
        return parts.joined(separator: ", ")
    }
}
