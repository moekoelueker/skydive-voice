import AppKit
import SwiftUI
import ServiceManagement

extension Notification.Name {
    /// Posted on the main queue right before Remove Skydive Voice data deletes the app's
    /// folder, so anything holding files open there (history) can close them first.
    static let skydiveVoiceWillRemoveData = Notification.Name("SkydiveVoiceWillRemoveData")
}

/// The uninstall helper: everything the app stored, after the user confirmed.
enum DataRemoval {

    enum Outcome: Equatable {
        case removed
        /// A file or folder stayed, or its state could not be read.
        case filesStayed
        /// Everything is gone but macOS still lists the login item.
        case loginItemStayed
    }

    /// Deletes the app's folder in Application Support (voice files and history),
    /// unregisters the login item, resets setup and removes the app's preferences
    /// (`domain`, the app's bundle identifier; nil keeps other keys and clears only the
    /// setup ones). History closes its database on .skydiveVoiceWillRemoveData before
    /// anything goes and writes nothing until setup completes again. The caller stops any
    /// voice download first (VoiceInstaller.stopForRemoval). `removeLoginItem` is
    /// GeneralSettings.removeLoginItem in the app, which also forgets that Open at login was
    /// offered, and returns whether macOS no longer lists the item. The folder counts as
    /// gone only when it is verifiably absent afterwards (REV-13).
    /// Unregisters this app's login item and says whether macOS no longer lists it, checked
    /// afterwards: unregistering an item that was never there throws too (Neon round 3).
    static func unregisterMainApp() -> Bool {
        try? SMAppService.mainApp.unregister()
        let status = SMAppService.mainApp.status
        return status != .enabled && status != .requiresApproval
    }
    /// Removes `target` without blocking the main thread on hundreds of megabytes of voice files
    /// (Neon UI 6): it moves aside at once, into a folder for items being replaced on the same
    /// volume, and that folder is deleted in the background. Where it cannot move aside, it is
    /// deleted here. `settle()` waits for the background deletions, so Help reports the outcome
    /// (and the user quits) only after the history and voice files are really gone.
    @MainActor
    static func discard(_ target: URL) {
        let manager = FileManager.default
        guard let aside = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true) else {
            try? manager.removeItem(at: target)
            return
        }
        do {
            try manager.moveItem(at: target, to: aside.appendingPathComponent("Skydive Voice data"))
        } catch {
            try? manager.removeItem(at: target)
        }
        discarding.append(Task.detached(priority: .userInitiated) { try? FileManager.default.removeItem(at: aside) })
    }
    @MainActor private static var discarding: [Task<Void, Never>] = []
    /// Waits for every background deletion `discard` started.
    @MainActor
    static func settle() async {
        while let task = discarding.first {
            discarding.removeFirst()
            await task.value
        }
    }
    @MainActor
    static func run(defaults: UserDefaults = SetupState.defaults, domain: String? = Bundle.main.bundleIdentifier,
                    folder: URL? = nil, removeLoginItem: () -> Bool = DataRemoval.unregisterMainApp) -> Outcome {
        NotificationCenter.default.post(name: .skydiveVoiceWillRemoveData, object: nil)
        let loginGone = removeLoginItem()
        let target = folder ?? VoiceFiles.root.deletingLastPathComponent()
        // lstat: a link is removed itself (removeItem never follows it); a state that
        // cannot be read is not mistaken for "already gone".
        var info = stat()
        if lstat(target.path, &info) == 0 { discard(target) }
        let gone = lstat(target.path, &info) != 0 && errno == ENOENT
        for key in [SetupState.completedKey, SetupState.stepKey, SetupGuideModel.dismissedKey, SetupState.approvedOutputsKey,
                    GeneralSettings.outputNamesKey, SetupState.migratedFrom04Key, SetupState.screenAskedKey] {
            defaults.removeObject(forKey: key)
        }
        if let domain { defaults.removePersistentDomain(forName: domain) }
        return !gone ? .filesStayed : loginGone ? .removed : .loginItemStayed
    }
}

@MainActor
final class TroubleshootingModel: ObservableObject {
    @Published var diagnostics = Diagnostics()
    @Published var copied = false
    @Published var notice = false
    @Published var removed: DataRemoval.Outcome?
    @Published var removing = false
    var snapshot: () -> Diagnostics = { Diagnostics() }
    var noticeActive: () -> Bool = { false }
    var dismissNotice: () -> Void = {}
    var checkForUpdates: () -> Void = {}
    var openGuide: () -> Void = {}
    var removeData: () async -> DataRemoval.Outcome = { .filesStayed }
    /// The last answer's outcome (LastNote): Help's first row and Copy diagnostics.
    var lastNote: @MainActor () -> LastNote? = { NoteLog.shared.last }
    /// The current output's name and whether automatic replies may play on it (Opus F10).
    var output: @MainActor () -> (name: String, approved: Bool)? = {
        OutputInfo.current().map { ($0.name, GeneralSettings.shared.isApproved($0.uid)) }
    }
    /// Copies the Skydive instruction (Help's unmarked-answer row).
    var copyInstruction: () -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(instructionText(compact: false), forType: .string)
    }
    /// Resets this app's Screen Recording switch (ScreenAccess.reset), after Remove data.
    var resetAccess: (@escaping @MainActor (Bool) -> Void) -> Void = { ScreenAccess.reset($0) }
    @Published var accessReset: Bool?
    @Published var instructionCopied = false
    /// Quit goes through the app's own Quit, which no update holds back (U11).
    var quit: () -> Void = {
        if !NSApp.sendAction(NSSelectorFromString("quit"), to: nil, from: nil) { NSApp.terminate(nil) }
    }
    func remove() {
        guard !removing else { return }
        removing = true
        Task { @MainActor in
            let outcome = await removeData()
            await DataRemoval.settle()
            removed = outcome
            removing = false
        }
    }

    func refresh() {
        var d = snapshot()
        d.lastNote = lastNote()
        if let current = output() { d.outputName = current.name; d.outputApproved = current.approved }
        diagnostics = d
        notice = noticeActive()
    }
    func copy() {
        var d = snapshot()
        d.lastNote = lastNote()
        if let current = output() { d.outputName = current.name; d.outputApproved = current.approved }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(d.text, forType: .string)
        copied = true
        // "Diagnostics copied" goes back to the button's own name after a moment (Neon UI 6).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.copied = false }
    }
    func copyInstructionAgain() {
        copyInstruction()
        instructionCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.instructionCopied = false }
    }
    func resetScreenRecording() {
        accessReset = nil
        resetAccess { [weak self] done in self?.accessReset = done }
    }
    /// Help's first row (Opus F1): never a green check while answers are being skipped.
    static func answerRow(_ last: LastNote?) -> (ok: Bool, detail: String) {
        guard let last else { return (true, "No answers read since Skydive Voice started.") }
        let time = last.at.formatted(date: .omitted, time: .shortened)
        switch last.outcome {
        case .spoken: return (true, "Last answer spoken at \(time).")
        case .found: return (true, "Last answer found at \(time). Automatic replies were off.")
        case let .skipped(reason): return (false, "Last answer not spoken at \(time). \(reason.explanation)")
        }
    }
}

struct TroubleshootingView: View {
    @ObservedObject var model: TroubleshootingModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var confirming = false
    private var ink: Ink { Ink(scheme, contrast) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Not hearing replies?").font(.system(size: 24, weight: .bold))
                if model.notice { noticeCard }
                checks
                HStack(spacing: 10) {
                    Button("Open Setup Guide") { model.openGuide() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                    Button(model.copied ? "Diagnostics copied" : "Copy diagnostics") { model.copy() }.buttonStyle(CapsuleAction(ink: ink))
                }
                Text("Diagnostics list versions and on or off states only, never answers, file paths or names. Paste them into a bug report.")
                    .font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
                removal
            }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 15, weight: .medium)).foregroundStyle(ink.ink)
        .frame(width: 540, height: 640).background(ink.canvas).tint(ink.accent)
        .onAppear { model.refresh() }
        .alert("Remove Skydive Voice data?", isPresented: $confirming) {
            Button("Remove", role: .destructive) { model.remove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the voice files, your answer history and Skydive Voice’s settings, turns off Open at login and resets setup.")
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .background(ink.surface, in: RoundedRectangle(cornerRadius: 17))
            .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(ink.line))
    }

    private func check(_ ok: Bool, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? ink.accent : ink.warning).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(detail).font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
            }
        }.accessibilityElement(children: .combine)
    }

    private var noticeCard: some View {
        card {
            Label(SkydiveCompatibility.notice, systemImage: "info.circle").font(.system(size: 15, weight: .semibold))
            Text("This version was tested with Skydive \(SkydiveCompatibility.testedVersion). You have \(model.diagnostics.skydiveVersion ?? "another version").")
                .font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Check for Updates") { model.checkForUpdates() }.buttonStyle(CapsuleAction(ink: ink, primary: true))
                Button("Dismiss for this version") { model.dismissNotice(); model.refresh() }.buttonStyle(CapsuleAction(ink: ink))
            }
        }
    }

    private var checks: some View {
        let d = model.diagnostics
        let answers = TroubleshootingModel.answerRow(d.lastNote)
        return card {
            check(answers.ok, "Answers", answers.detail)
            if d.lastNote?.reason == .unmarked {
                Button(model.instructionCopied ? "Copied" : "Copy Skydive instruction") { model.copyInstructionAgain() }
                    .buttonStyle(CapsuleAction(ink: ink, primary: true, compact: true)).padding(.leading, 28)
            }
            check(d.mode == "automatic", "Automatic replies", Self.modeDetail(d))
            if let name = d.outputName {
                check(d.outputApproved, "Output approved", d.outputApproved ? "\(name) may play answers by itself."
                      : "\(name) is not approved yet. Automatic replies ask before they play there.")
            }
            check(d.permission, "Screen Recording", d.permission ? "Allowed" : "Off. Open Setup Guide to turn it on.")
            check(d.skydiveRunning && d.skydiveVerified, "Skydive", Self.skydiveDetail(d))
            check(d.overlayMatched, "Skydive’s answers", d.overlayMatched ? "Overlay found" : "No overlay seen yet. Ask Skydive something while monitoring is on.")
            check(d.voiceFiles == VoiceFiles.files.count, "Voice files", d.voiceFiles == VoiceFiles.files.count ? "Installed" : "Not installed")
            check(!VoiceIssue.allFailures.contains(d.voiceStatus), "Voice", d.voiceStatus)
            if !d.updateStatus.isEmpty { check(!d.updateProblem, "Updates", d.updateStatus) }
        }
    }

    static func removalText(_ outcome: DataRemoval.Outcome) -> String {
        switch outcome {
        case .removed: return "Voice files and history are gone. To finish:"
        case .filesStayed: return "Some files could not be removed. Quit the app, then try again. To finish:"
        case .loginItemStayed: return "Voice files and history are gone, but Open at login is still on. Turn it off in System Settings > General > Login Items. To finish:"
        }
    }

    static func modeDetail(_ d: Diagnostics) -> String {
        switch d.mode {
        case "automatic": return "On. New answers play by themselves."
        case "manual": return "Off. Manual playback: choose Replay to listen."
        default: return "Monitoring is off. It turns on when you open Skydive."
        }
    }

    /// Facts only: the installed and the tested version, never a warning by itself.
    static func skydiveDetail(_ d: Diagnostics) -> String {
        let versions = "version \(d.skydiveVersion ?? "unknown"), tested with \(SkydiveCompatibility.testedVersion)"
        if d.skydiveRunning && !d.skydiveVerified { return "Running, but its code signature could not be verified (\(versions))." }
        if d.skydiveRunning { return "Running, \(versions)" }
        if !d.skydiveInstalled { return "Not found on this Mac" }
        return "Not running. Start it with its shortcut."
    }

    private var removal: some View {
        card {
            Text("Remove Skydive Voice data").font(.system(size: 15, weight: .semibold))
            if let removed = model.removed {
                Text(Self.removalText(removed)).font(.system(size: 13)).foregroundStyle(removed == .removed ? ink.detail : ink.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Text("1. Remove the Skydive Voice paragraph from ChatGPT Settings > Skydive > Custom instructions.\n2. Reset Skydive Voice’s Screen Recording permission:")
                    .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(model.accessReset == true ? "Permission reset" : "Reset Screen Recording") { model.resetScreenRecording() }
                        .buttonStyle(CapsuleAction(ink: ink)).disabled(model.accessReset == true)
                    if model.accessReset == false {
                        Text("Couldn’t reset it. Turn Skydive Voice off in System Settings > Privacy & Security > Screen & System Audio Recording.")
                            .font(.system(size: 12)).foregroundStyle(ink.warning).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("3. Quit Skydive Voice and drag it to the Trash.").font(.system(size: 13))
                Button("Quit Skydive Voice") { model.quit() }.buttonStyle(CapsuleAction(ink: ink))
            } else {
                Text("Deletes the voice files, your history and the app’s settings, and turns off Open at login. Use this before you uninstall.")
                    .font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
                Button(model.removing ? "Removing…" : "Remove Skydive Voice data…") { confirming = true }
                    .buttonStyle(CapsuleAction(ink: ink)).disabled(model.removing)
            }
        }
    }
}

final class TroubleshootingWindow: NSWindow, NSWindowDelegate {
    let model: TroubleshootingModel
    /// The checks refresh every two seconds, only while the window is on screen.
    private var ticker: Timer?
    var ticking: Bool { ticker != nil }
    private var observers: [NSObjectProtocol] = []
    /// On screen right now (visible and not minimized). A seam for tests.
    var onScreen: () -> Bool = { false }
    init(model: TroubleshootingModel) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640), styleMask: [.titled, .closable, .miniaturizable],
                   backing: .buffered, defer: false)
        title = "Skydive Voice Help"
        isReleasedWhenClosed = false
        delegate = self
        contentView = NSHostingView(rootView: TroubleshootingView(model: model))
        center()
        onScreen = { [weak self] in self.map { $0.isVisible && !$0.isMiniaturized } ?? false }
        // Command-H stops the refresh; coming back restarts it while Help is on screen (Opus R1).
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.visibilityChanged(false) }
            },
            center.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { if let self, self.onScreen() { self.visibilityChanged(true) } }
            },
        ]
    }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
    /// A regular window while open: Dock, Command-Tab and the Edit menu (Copy) work (R14).
    func show() {
        AppWindows.present(self)
        visibilityChanged(true)
    }
    func visibilityChanged(_ visible: Bool) {
        if visible {
            guard ticker == nil else { return }
            model.refresh()
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.refresh() }
            }
            timer.tolerance = 0.4
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        } else {
            ticker?.invalidate()
            ticker = nil
        }
    }
    func windowWillClose(_ notification: Notification) { visibilityChanged(false) }
    func windowWillMiniaturize(_ notification: Notification) { visibilityChanged(false) }
    func windowDidDeminiaturize(_ notification: Notification) { visibilityChanged(true) }
}
