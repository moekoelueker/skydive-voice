import AppKit
import Sparkle

/// Sparkle 2.9.6 with its standard interface, connected to UpdateModel (UpdateState.swift). The
/// feed is the appcast attached to the latest GitHub release and every update must carry an
/// EdDSA signature that matches SUPublicEDKey. Info.plist turns on daily checks and automatic
/// install (SUEnableAutomaticChecks, SUAutomaticallyUpdate), so Sparkle never asks for
/// permission. Scheduled updates never open a window; a staged update installs at a safe moment
/// through the block Sparkle hands over, or when the app quits.
@MainActor
final class Updates: NSObject, SPUStandardUserDriverDelegate {
    static let shared = Updates()
    private var controller: SPUStandardUpdaterController?
    let model: UpdateModel
    /// Settings > About's What's new and the menu's row after an update.
    let whatsNew: WhatsNewModel
    /// Update complete at the first launch on a newer version (UpdateComplete.swift).
    let complete: UpdateCompletePresenter
    /// This launch is the first on a newer version, however it arrived (UpdateStore.launched).
    let updatedOnLaunch: Bool
    /// Rehearsal builds' state: the Update complete window as it is now.
    var completeWindow: () -> NSWindow? = { nil }
    /// The two switches, shared with Settings > General and the Setup Guide.
    let preferences: UpdatePreferences
    private var observations: [NSKeyValueObservation] = []
    /// Rehearsal builds: commands from scripts/rehearse-update.sh.
    var rehearsalCommands: [String: () -> Void] = [:]

    nonisolated static var runningBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }
    nonisolated static var runningVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    override init() {
        #if TESTING
        // The harness never reads or writes a real preferences domain.
        let defaults = UserDefaults(suiteName: "skydivevoice.tests.updates-shared")!
        defaults.removePersistentDomain(forName: "skydivevoice.tests.updates-shared")
        preferences = UpdatePreferences(defaults: defaults, info: [UpdateStore.checksKey: true, UpdateStore.installKey: true])
        #else
        let defaults = UserDefaults.standard
        preferences = GeneralSettings.shared.updates
        #endif
        model = UpdateModel(store: UpdateStore(defaults: defaults), runningBuild: Self.runningBuild, runningVersion: Self.runningVersion)
        // Before Sparkle starts or setup writes anything: an existing install is told by its keys.
        updatedOnLaunch = model.store.launched(version: Self.runningVersion)
        whatsNew = WhatsNewModel(store: model.store, running: Self.runningVersion, notes: ReleaseNotes.load(ReleaseNotes.bundled),
                                 updated: updatedOnLaunch)
        complete = UpdateCompletePresenter(pending: AfterUpdateFocus.after(updated: updatedOnLaunch, showAfter: model.showAfterUpdates,
                                                                           installed: model.installedKind))
        super.init()
        // Before the updater starts, writes go through SPUUpdaterSettings, which stores them in
        // this app's user defaults (SPUUpdaterSettings.h:29, :42, :68).
        preferences.write = { key, value in
            let settings = SPUUpdaterSettings(hostBundle: .main)
            if key == UpdateStore.checksKey { settings.automaticallyChecksForUpdates = value }
            else { settings.automaticallyDownloadsUpdates = value }
        }
        model.host.sessionInProgress = { [weak self] in self?.controller?.updater.sessionInProgress ?? false }
        model.host.checkInBackground = { [weak self] in self?.controller?.updater.checkForUpdatesInBackground() }
        model.host.checkForUpdates = { [weak self] in
            // A menu bar app has no window in front; bring Sparkle's window forward.
            NSApp.activate()
            self?.controller?.checkForUpdates(nil)
        }
        model.host.dismissSparkle = { [weak self] in self?.controller?.userDriver.dismissUpdateInstallation() }
        model.host.automatic = { [weak self] in self?.preferences.automatic ?? false }
        model.host.event = { [weak self] line in self?.note(line) }
        if let installed = model.lastCheck, installed.result == .installed, abs(installed.date.timeIntervalSinceNow) < 120 {
            note("relaunched \(Self.runningBuild)")
        }
        if updatedOnLaunch { model.updatedWithoutMarker() }
    }

    /// Starts the updater once, only in a bundle that names a feed and a key. Sparkle's
    /// scheduler checks at start when the last check is a day old (M0 item 1), so nothing else
    /// asks it to.
    func start() {
        guard controller == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        let updater = controller.updater
        preferences.write = { [weak updater] key, value in
            guard let updater else { return }
            if key == UpdateStore.checksKey { updater.automaticallyChecksForUpdates = value }
            else { updater.automaticallyDownloadsUpdates = value }
        }
        controller.startUpdater()
        model.started = true
        model.canCheck = updater.canCheckForUpdates
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
                let value = updater.canCheckForUpdates
                MainActor.assumeIsolated { self?.model.canCheck = value }
            },
            // Sparkle's own window has an "Automatically download and install updates" box.
            updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { _, _ in
                MainActor.assumeIsolated { GeneralSettings.shared.reloadUpdates() }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { _, _ in
                MainActor.assumeIsolated { GeneralSettings.shared.reloadUpdates() }
            },
        ]
        if Self.rehearsal { listenForRehearsalCommands() }
        note("started")
    }

    var canCheck: Bool { controller?.updater.canCheckForUpdates ?? false }
    var lastUpdateCheckDate: Date? { controller?.updater.lastUpdateCheckDate }

    /// The menu's update row, the Settings footer and Help: one action.
    func check() { model.click() }

    /// Where the loaded Sparkle framework lives, for the release smoke test.
    nonisolated static var frameworkPath: String { Bundle(for: SPUUpdater.self).bundlePath }

    /// A window Sparkle opened (its update alert, status window or permission prompt).
    static func isSparkle(_ window: NSWindow) -> Bool {
        guard let controller = window.windowController else { return false }
        return Bundle(for: type(of: controller)) == Bundle(for: SPUUpdater.self)
    }

    // A menu bar app should not pop an update window over someone's work. Scheduled updates,
    // critical ones too, never open a window (standardUserDriverShouldHandleShowingScheduledUpdate
    // returns false); the menu, the menu bar dot and Settings show them instead.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }
    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                               state: SPUUserUpdateState) {
        let offer = Self.offer(update), stage = UpdateModel.Stage(rawValue: state.stage.rawValue) ?? .notDownloaded
        let user = state.userInitiated
        MainActor.assumeIsolated { model.showing(offer, stage: stage, handled: handleShowingUpdate, userInitiated: user) }
    }

    nonisolated static func offer(_ item: SUAppcastItem) -> UpdateOffer {
        UpdateOffer(build: Int(item.versionString) ?? 0, version: item.displayVersionString, critical: item.isCriticalUpdate, found: Date())
    }

    // MARK: Rehearsal builds

    /// Update-rehearsal builds only (Info.plist SVUpdateRehearsal, which the release bundle
    /// check rejects): what Sparkle and the model did, one line per event, in the rehearsal's own
    /// folder, so scripts/rehearse-update.sh can require the exact outcome (REV-16).
    nonisolated static let rehearsal = Bundle.main.object(forInfoDictionaryKey: "SVUpdateRehearsal") as? Bool == true
    nonisolated static let eventsName = "rehearsal-events.log"
    nonisolated static let stateName = "rehearsal-state.json"
    nonisolated static let commandName = Notification.Name("com.zenalabs.SkydiveVoice.UpdateRehearsal.command")
    nonisolated private func note(_ line: String) {
        guard Self.rehearsal else { return }
        Self.save(Data((line + "\n").utf8), to: Self.eventsName, append: true)
    }
    nonisolated private static func save(_ data: Data, to name: String, append: Bool) {
        guard let folder = try? AppSupport.directory() else { return }
        let flags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | (append ? O_APPEND : O_TRUNC)
        let fd = open(folder.appendingPathComponent(name).path, flags, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
    /// `state`, `openSettings`, `closeWindows`, `click`, as the object of a distributed
    /// notification. Only rehearsal builds listen.
    private func listenForRehearsalCommands() {
        DistributedNotificationCenter.default().addObserver(forName: Self.commandName, object: nil, queue: .main) { [weak self] note in
            let command = note.object as? String ?? ""
            MainActor.assumeIsolated {
                guard let self else { return }
                self.note("command \(command)")
                if command == "state" { self.writeState() } else { self.rehearsalCommands[command]?() }
            }
        }
    }
    func writeState() {
        let m = model
        var state: [String: Any] = [
            "build": Self.runningBuild,
            "phase": Self.name(m.phase),
            "clickPending": m.clickPending,
            "attempts": m.attempts,
            "checksDaily": preferences.checksDaily,
            "installAutomatically": preferences.installsAutomatically,
            "status": UpdateCopy.status(m.state),
            "menu": UpdateCopy.menuTitle(m.state),
            "probe": m.probeRunning,
            "notice": m.notice,
            "listening": m.listeningToMicrophone,
        ]
        if let offer = m.phase.offer { state["offer"] = offer.build }
        if let blocker = m.blocker { state["blocker"] = blocker.rawValue }
        if let result = m.lastCheck?.result { state["lastResult"] = result.rawValue }
        if let rejected = m.rejected { state["rejectedBuild"] = rejected.build }
        // The menu's What's new row, as addWhatsNewRow shows it (nil: no row).
        if let row = whatsNew.menuRow() { state["whatsNew"] = row }
        // Update complete: how it came forward (activate, quiet), "pending" or "none"; whether it is
        // on screen and key now, and whether the app is active.
        state["updateComplete"] = complete.shown?.rawValue ?? (complete.pending != nil ? "pending" : "none")
        if let window = completeWindow() {
            state["updateCompleteVisible"] = window.isVisible
            state["updateCompleteKey"] = window.isKeyWindow
        }
        state["active"] = NSApp.isActive
        state["updatedOnLaunch"] = updatedOnLaunch
        state["windows"] = NSApp.windows.filter { $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }.map { $0.title }
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
        Self.save(data, to: Self.stateName, append: false)
    }
    static func name(_ phase: UpdatePhase) -> String {
        switch phase {
        case .idle: return "idle"
        case .available: return "available"
        case .downloading: return "downloading"
        case .ready(_, let held): return held ? "ready-held" : "ready"
        case .restarting: return "restarting"
        }
    }

    /// An error as the rehearsal and the model read it (FINAL-06): every level of the error chain
    /// as "<domain> <code>", outermost first, joined by " < ", then " signature" only when
    /// Sparkle put the failure down to the update's (Ed)DSA signature: SUSignatureError (3001), or
    /// a SUValidationError (3002) whose own description names the EdDSA or (Ed)DSA signature.
    /// Sparkle 2.9.6 reports a rejected update as SUInstallationError (4005) wrapping its
    /// installer's error, which wraps a 3002 such as "(Ed)DSA signature validation failed after
    /// using Apple code signing ...", and a badly signed feed as 1000 wrapping 3002 (M0 item 10).
    /// A generic validation failure ("No suitable bundle is found", a corrupted Apple code
    /// signature) is a 3002 too, so no code alone is proof.
    nonisolated static func describe(_ error: Error) -> String {
        var levels: [String] = []
        var signature = false
        var pending: [NSError] = [error as NSError]
        while let next = pending.first, levels.count < 8 {
            pending.removeFirst()
            levels.append("\(next.domain) \(next.code)")
            if next.domain == SUSparkleErrorDomain {
                let text = next.localizedDescription
                if next.code == 3001 || (next.code == 3002 && (text.contains("EdDSA") || text.contains("(Ed)DSA"))) { signature = true }
            }
            if let more = next.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] { pending += more }
            if let under = next.userInfo[NSUnderlyingErrorKey] as? NSError { pending.append(under) }
        }
        return levels.joined(separator: " < ") + (signature ? " signature" : "")
    }
}

extension Updates: SPUUpdaterDelegate {
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        note("found \(item.versionString)")
        let offer = Self.offer(item)
        MainActor.assumeIsolated { model.found(offer) }
    }
    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        note("no-update")
        let reason = ((error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.intValue ?? 0
        MainActor.assumeIsolated { model.notFound(reason: reason) }
    }
    /// A build whose signature was rejected is not offered again by a scheduled check for seven
    /// days; a click retries it (U18).
    nonisolated func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        let build = Int(updateItem.versionString) ?? 0
        let background = updateCheck == .updatesInBackground
        let proceed = MainActor.assumeIsolated { model.shouldProceed(build: build, background: background) }
        guard proceed else {
            throw NSError(domain: "SkydiveVoiceUpdates", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "This update was rejected recently because its signature didn’t match."])
        }
    }
    nonisolated func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
                             state: SPUUserUpdateState) {
        let offer = Self.offer(updateItem)
        let mapped: UpdateModel.Choice = choice == .skip ? .skip : choice == .install ? .install : .dismiss
        MainActor.assumeIsolated { model.choice(mapped, offer: offer) }
    }
    nonisolated func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        let offer = Self.offer(item)
        MainActor.assumeIsolated { model.willDownload(offer) }
    }
    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) { note("downloaded \(item.versionString)") }
    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        let described = Self.describe(error)
        note("download-failed \(described)")
        MainActor.assumeIsolated { model.downloadFailed(described) }
    }
    nonisolated func userDidCancelDownload(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { model.downloadCancelled() }
    }
    /// Sparkle 2.9.6 calls this once its installer started and took the update, before it
    /// unarchives or validates anything (SPUCoreBasedUpdateDriver), so an update that is then
    /// rejected was "extracted" too.
    nonisolated func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        note("extracted \(item.versionString)")
        let offer = Self.offer(item)
        MainActor.assumeIsolated { model.extracted(offer) }
    }
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) { note("will-install \(item.versionString)") }
    /// Called for our own immediate install too (M0 item 4): that one goes ahead. Sparkle's own
    /// Install and Relaunch goes through the click gate.
    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let offer = Self.offer(item)
        return MainActor.assumeIsolated { model.postpone(offer, handler: installHandler) }
    }
    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        note("will-relaunch")
        MainActor.assumeIsolated { model.willRelaunch() }
    }
    /// The update is checked and staged. Returning true holds Sparkle's update cycle until the
    /// block runs or the app quits; quitting still installs it (SPUUpdaterDelegate.h:430-437).
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        note("ready-on-quit \(item.versionString)")
        let offer = Self.offer(item)
        MainActor.assumeIsolated { model.staged(offer, block: immediateInstallHandler) }
        return true
    }
    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let described = Self.describe(error)
        note("abort \(described)")
        MainActor.assumeIsolated { model.aborted(described) }
    }
    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        MainActor.assumeIsolated { model.cycleFinished() }
    }
}
