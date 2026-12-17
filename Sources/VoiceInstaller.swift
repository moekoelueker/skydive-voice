import AppKit
import Combine

/// The voice files as the Setup Guide and Settings see them. Main actor only.
@MainActor
final class VoiceInstaller: ObservableObject {
    #if TESTING
    /// Test builds (snapshots of Settings) never look at the real voice folder.
    static let shared = VoiceInstaller(root: FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-none/Models"))
    #else
    static let shared = VoiceInstaller()
    #endif

    enum Phase: Equatable {
        case missing, installing, installed
        case failed(String)
    }
    @Published private(set) var phase: Phase = .missing
    @Published private(set) var received: Int64 = 0
    /// True while files come from a folder the user picked rather than the network.
    @Published private(set) var importing = false
    /// True while complete files are checked against their fingerprints (off the main thread).
    @Published private(set) var checking = false

    let root: URL
    let total = VoiceFiles.totalBytes
    /// Runs before the files go away, so the app can stop its worker first.
    var willRemove: () -> Void = {}
    /// Runs after an install finishes: the app warms the voice silently.
    var didInstall: () -> Void = {}
    private var task: Task<Void, Never>?
    private var check: Task<Void, Never>?
    /// Bumped whenever earlier work must not report back (Remove data, Remove voice files).
    private var generation = 0
    /// Remove Skydive Voice data is running: nothing starts until it finished.
    private var removing = false
    private let makeTransfer: (_ sources: [URL]) -> VoiceTransfer

    init(root: URL = VoiceFiles.root, makeTransfer: ((_ sources: [URL]) -> VoiceTransfer)? = nil) {
        self.root = root
        self.makeTransfer = makeTransfer ?? { VoiceTransfer(root: root, sources: $0) }
        refresh()
    }

    /// A download, an import or a fingerprint check started or ended (true while one runs). Not
    /// for every progress step: the update gate asks again only when this changes (S2).
    var busyChanges: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest3($phase.map { $0 == .installing }, $checking, $importing)
            .map { $0 || $1 || $2 }.removeDuplicates().dropFirst().eraseToAnyPublisher()
    }
    var installed: Bool { phase == .installed }
    var working: Bool { phase == .installing }
    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    var sizeLabel: String { VoiceFiles.label(total) }
    var progressLabel: String { "\(VoiceFiles.label(received)) of \(VoiceFiles.label(total))" }
    var failure: String? { if case .failed(let message) = phase { return message } else { return nil } }

    static let damaged = "A voice file didn’t match its fingerprint. Download again to repair it; only the damaged files are fetched."

    /// Installed means checked: files present at their sizes but not stamped since they
    /// last changed (an older install, a folder placed by hand, a restored backup, an
    /// edited file) are hashed once before they count, on a background queue, so the
    /// launch and the Voice step's timer never wait for 95 MB of hashing (Opus R2). A folder
    /// whose check already failed for these exact files is shown as damaged at once: the
    /// Voice step's once-a-second refresh never starts a check again for it, so its
    /// Download button stays put (Neon round 3).
    func refresh() {
        guard task == nil, !removing else { return }
        if VoiceFiles.installed(at: root) {
            // Stamped meanwhile (the worker's load checked it): a check still running has
            // nothing left to report.
            if check != nil { stopCheck() }
            phase = .installed
        } else if VoiceFiles.complete(at: root) {
            guard check == nil else { return }
            if VoiceFiles.knownFailed(at: root) {
                // A repair download that failed keeps saying why (offline, no space), instead of
                // going back to "didn't match" at once (Neon audio 3).
                if let failure, failure != Self.damaged { return }
                phase = .failed(Self.damaged)
                return
            }
            checking = true
            let root = self.root, generation = self.generation
            check = Task.detached(priority: .utility) { [weak self] in
                let good = VoiceFiles.verifyInstall(at: root)
                await self?.checked(good, generation: generation)
            }
        } else if phase == .installed || phase == .installing {
            phase = .missing
        }
    }
    private func checked(_ good: Bool, generation: Int) {
        guard generation == self.generation else { return }
        check = nil
        checking = false
        guard task == nil else { return }
        phase = good ? .installed : .failed(Self.damaged)
    }

    /// Downloads from Hugging Face. With `folder`, matching files there are checked
    /// against the manifest and copied first; anything missing still downloads.
    func install(from folder: URL? = nil) {
        guard task == nil, !removing, !installed else { return }
        // A Download click during a fingerprint check starts the download: the check's
        // result no longer matters (Neon round 3).
        if check != nil { stopCheck() }
        if let folder, VoiceFiles.matches(in: folder) == 0 {
            phase = .failed("No matching voice files in that folder. Choose another or download them.")
            return
        }
        phase = .installing
        received = 0
        // "Checking and copying" only when the folder holds everything; otherwise most of
        // it downloads, and the label says so.
        importing = folder.map { VoiceFiles.matches(in: $0) == VoiceFiles.files.count } ?? false
        let transfer = makeTransfer(folder.map { [$0] } ?? [])
        let generation = self.generation
        task = Task { [weak self] in
            var outcome: Phase = .installed
            do {
                try await transfer.run { bytes in
                    DispatchQueue.main.async { if let self, self.working { self.received = max(self.received, bytes) } }
                }
            } catch let error as VoiceInstallError {
                outcome = error == .cancelled ? .missing : .failed(error.message)
            } catch {
                outcome = .failed(VoiceInstallError.files.message)
            }
            // Stopped for Remove data: nothing it did reports back, warms the voice or
            // changes what the window shows.
            guard let self, self.generation == generation else { return }
            self.task = nil
            self.importing = false
            self.phase = outcome
            if outcome == .installed {
                self.received = self.total
                // A worker loaded before the repair still holds the replaced files: unload it
                // before the new files warm up (Neon audio 4).
                self.willRemove()
                self.didInstall()
            } else if outcome == .missing {
                self.refresh()
            }
        }
    }

    /// Asks for a folder that already holds the voice files, then installs from it.
    func chooseFolder(for window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Use Folder"
        panel.message = "Choose a folder that already holds the Kokoro voice files. Each file is checked before it’s used."
        let pick: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
            guard response == .OK, let url = panel?.url else { return }
            self?.install(from: url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: pick) } else { pick(panel.runModal()) }
    }

    func cancel() { task?.cancel() }
    // Ends a running check: it never reports back.
    private func stopCheck() {
        generation &+= 1
        check?.cancel()
        check = nil
        checking = false
    }

    /// Remove Skydive Voice data (REV-13): cancels a download or a check and waits until it
    /// has really stopped, so nothing it does lands after the folder goes and no late
    /// completion warms the voice. Nothing new starts until finishRemoval().
    func stopForRemoval() async {
        removing = true
        generation &+= 1
        let running = task, checking = check
        running?.cancel()
        checking?.cancel()
        await running?.value
        await checking?.value
        task = nil
        check = nil
        self.checking = false
        importing = false
        received = 0
        phase = .missing
    }
    /// The folder is gone (or what stayed is reported): back to the files as they are.
    func finishRemoval() {
        removing = false
        phase = .missing
        refresh()
    }

    /// Deletes the voice files and any half-finished download. The app's own folders
    /// ("Skydive Voice" and Models) are checked first without following links, so a
    /// symlinked folder can never point the delete at someone else's files (R42).
    func remove() {
        guard task == nil, !removing else { return }
        generation &+= 1
        check?.cancel()
        check = nil
        checking = false
        willRemove()
        let manager = FileManager.default
        let staging = VoiceTransfer.staging(for: root)
        do {
            for folder in [root, staging] where (try? manager.attributesOfItem(atPath: folder.path)) != nil {
                Darwin.close(try AppSupport.openOwnedDirectory(folder, owned: 2))
                try manager.removeItem(at: folder)
            }
            phase = .missing
        } catch {
            phase = .failed("Couldn’t remove every voice file. Try again.")
        }
        received = 0
        refresh()
    }

#if TESTING
    func preview(_ phase: Phase, received: Int64 = 0, importing: Bool = false) {
        self.phase = phase
        self.received = received
        self.importing = importing
    }
#endif
}
