import Foundation
import CryptoKit

// The Kokoro voice files: where they live, whether they are complete, and the
// download that installs them. Nothing touches the network until install starts.
// Every folder is created through AppSupport (0700, no symlinks) and every file is
// made private (0600) before it counts.

struct VoiceFile: Equatable {
    /// Relative to the Models folder.
    let path: String
    /// Relative to the Hugging Face repository root.
    let remote: String
    let size: Int64
    let sha256: String
}

enum VoiceFiles {
    static let chainFolder = "kokoro-82m-coreml/ANE"
    /// The worker's home. FluidAudio keeps its shared English assets under ~/.cache.
    static let workerHomeFolder = "worker-home"
    static let sharedFolder = "worker-home/.cache/fluidaudio/Models/kokoro"
    static let files: [VoiceFile] =
        chain.map { VoiceFile(path: "\(chainFolder)/\($0.0)", remote: "ANE/\($0.0)", size: $0.1, sha256: $0.2) }
        + shared.map { VoiceFile(path: "\(sharedFolder)/\($0.0)", remote: $0.0, size: $0.1, sha256: $0.2) }
    static let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
    static let license = "Apache-2.0"
    static var shortRevision: String { String(revision.prefix(7)) }

    /// ~/Library/Application Support/Skydive Voice/Models, as a path. Reading it never
    /// creates anything; installs create it through AppSupport.
    static var root: URL {
        AppSupport.applicationSupport
            .appendingPathComponent(AppSupport.folderName, isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }
    /// True for the app's own Models folder (created through AppSupport's chain). In test
    /// builds without a scratch base nothing is the app's folder, so asking never
    /// resolves the real one.
    static func isAppRoot(_ url: URL) -> Bool {
        #if TESTING
        guard TestIsolation.base != nil else { return false }
        #endif
        return url.standardizedFileURL.path == root.standardizedFileURL.path
    }
    static func workerHome(_ root: URL) -> URL {
        root.appendingPathComponent(workerHomeFolder, isDirectory: true)
    }
    static func remoteURL(_ file: VoiceFile) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.remote)")!
    }

    /// Where a file may sit inside a folder someone already has: this app's own layout,
    /// FluidAudio's ~/.cache/fluidaudio/Models layout, or the plain repository layout.
    /// Every candidate is still checked against the manifest's size and SHA-256.
    static func candidates(for file: VoiceFile, in folder: URL) -> [URL] {
        let name: String
        let prefixes: [String]
        if file.path.hasPrefix(chainFolder + "/") {
            name = String(file.path.dropFirst(chainFolder.count + 1))
            prefixes = [chainFolder, "Models/" + chainFolder, ".cache/fluidaudio/Models/" + chainFolder, "ANE", ""]
        } else if file.path.hasPrefix(sharedFolder + "/") {
            name = String(file.path.dropFirst(sharedFolder.count + 1))
            prefixes = [sharedFolder, ".cache/fluidaudio/Models/kokoro", "fluidaudio/Models/kokoro", "Models/kokoro", "kokoro", ""]
        } else {
            return [folder.appendingPathComponent(file.path)]
        }
        return prefixes.map { $0.isEmpty ? folder.appendingPathComponent(name) : folder.appendingPathComponent($0 + "/" + name) }
    }

    /// How many manifest files a folder holds at the right size. A quick look only;
    /// the install hashes each one before using it.
    static func matches(in folder: URL) -> Int {
        files.filter { file in candidates(for: file, in: folder).contains { size(of: $0) == file.size } }.count
    }

    /// Every file present at its exact size. Says nothing about the bytes: a same-size
    /// placeholder passes. Used for staging and diagnostics only.
    static func complete(at root: URL, files: [VoiceFile] = files) -> Bool {
        !files.isEmpty && files.allSatisfy { size(of: root.appendingPathComponent($0.path)) == $0.size }
    }

    /// Ready to use (R33): every file is complete and the stamp written after the last full
    /// SHA-256 check still matches each file's identity (device, inode, size, change time),
    /// so any write since then, even one that keeps the size, shows up. Cheap: a few hundred
    /// no-follow opens and fstats, never a hash. Before each voice start, readiness and migration.
    static func installed(at root: URL = root, files: [VoiceFile] = files) -> Bool {
        complete(at: root, files: files) && stampMatches(root, files)
    }
    /// Installed, or complete and passing the full check now (which rewrites the stamp).
    /// Hashes about 95 MB when the stamp no longer matches (a Migration Assistant or backup
    /// restore changes every file's identity): call it off the main thread only.
    static func ready(at root: URL = root, files: [VoiceFile] = files) -> Bool {
        installed(at: root, files: files) || verifyInstall(at: root, files: files)
    }

    static let stampName = ".verified"
    /// Every file's identity, read through descriptors opened one folder at a time without
    /// following any link, from the root's own two folders down (checked like the app's
    /// folders, AppSupport.openOwnedDirectory). Nil when anything is missing, a link,
    /// the wrong type or size, or not this user's.
    static func identities(_ root: URL, _ files: [VoiceFile] = files) -> [String: String]? {
        guard let rootFD = try? AppSupport.openOwnedDirectory(root, owned: 2) else { return nil }
        defer { close(rootFD) }
        return walk(rootFD, files, hash: false)
    }
    /// The same walk, hashing each file through the descriptor whose identity it returns:
    /// each must match the manifest and keep its identity while it is read. A stamp built
    /// from this covers exactly the bytes that were checked (REV-14).
    static func checkedIdentities(_ root: URL, _ files: [VoiceFile] = files) -> [String: String]? {
        guard let rootFD = try? AppSupport.openOwnedDirectory(root, owned: 2) else { return nil }
        defer { close(rootFD) }
        return walk(rootFD, files, hash: true)
    }
    #if TESTING
    /// Full checks that ran on the main thread (tests assert there are none from refresh).
    nonisolated(unsafe) static var hashesOnMain = 0
    #endif
    private static func walk(_ rootFD: Int32, _ files: [VoiceFile], hash: Bool) -> [String: String]? {
        #if TESTING
        if hash && Thread.isMainThread { hashesOnMain += 1 }
        #endif
        var result: [String: String] = [:]
        for file in files {
            guard safe(file.path), let fd = open(file.path, in: rootFD) else { return nil }
            defer { close(fd) }
            guard let before = identity(fd, size: file.size) else { return nil }
            if hash {
                guard digest(fd, size: file.size) == file.sha256, identity(fd, size: file.size) == before else { return nil }
            }
            result[file.path] = before
        }
        return result
    }
    private static func open(_ relative: String, in rootFD: Int32) -> Int32? {
        let parts = relative.split(separator: "/").map(String.init)
        guard let leaf = parts.last else { return nil }
        var dir = dup(rootFD)
        guard dir >= 0 else { return nil }
        for part in parts.dropLast() {
            let next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(dir)
            guard next >= 0 else { return nil }
            var info = stat()
            guard fstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else { close(next); return nil }
            dir = next
        }
        let fd = openat(dir, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        close(dir)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { close(fd); return nil }
        return fd
    }
    /// File identity for the stamp: changes on any write, rename over, or replacement.
    private static func identity(_ fd: Int32, size: Int64) -> String? {
        var info = stat()
        guard fstat(fd, &info) == 0, Int64(info.st_size) == size else { return nil }
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }
    private static func digest(_ fd: Int32, size: Int64) -> String? {
        var hasher = SHA256()
        var offset: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while Int64(offset) < size {
            let want = Int(min(Int64(buffer.count), size - Int64(offset)))
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, want, offset) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            offset += off_t(count)
        }
        return hex(hasher.finalize())
    }
    private struct Stamp: Codable, Equatable {
        let revision: String
        let files: [String: String]
    }
    private static func stampMatches(_ root: URL, _ files: [VoiceFile]) -> Bool {
        guard let rootFD = try? AppSupport.openOwnedDirectory(root, owned: 2) else { return false }
        defer { close(rootFD) }
        let fd = openat(rootFD, stampName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_size < 1 << 20,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd(),
              let stamp = try? JSONDecoder().decode(Stamp.self, from: data),
              stamp.revision == revision, let now = walk(rootFD, files, hash: false) else { return false }
        return stamp.files == now
    }
    /// Records that every file was just checked. Only call right after a full check:
    /// `checked` is that check's result (checkedIdentities), and the stamp is written only
    /// if the files still have exactly those identities. Written through the root's own
    /// descriptor, never through a link.
    static func writeStamp(_ root: URL, _ files: [VoiceFile] = files, checked: [String: String]? = nil) throws {
        let rootFD: Int32
        do { rootFD = try AppSupport.openOwnedDirectory(root, owned: 2) } catch { throw VoiceInstallError.files }
        defer { close(rootFD) }
        guard let now = walk(rootFD, files, hash: false), checked == nil || checked == now else { throw VoiceInstallError.files }
        let data = try JSONEncoder().encode(Stamp(revision: revision, files: now))
        // A name of its own for each write: the worker's load and the installer's check can
        // stamp the same folder at the same time after a restore, and neither may publish or
        // remove the other's half-written file (Neon round 3).
        let temporary = stampName + ".tmp." + UUID().uuidString
        let fd = openat(rootFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw VoiceInstallError.files }
        var written = 0
        while written < data.count {
            let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + written, $0.count - written) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            written += count
        }
        let privateOK = fchmod(fd, 0o600) == 0
        close(fd)
        guard written == data.count, privateOK, renameat(rootFD, temporary, rootFD, stampName) == 0 else {
            _ = unlinkat(rootFD, temporary, 0)
            throw VoiceInstallError.files
        }
    }

    private static let failures = NSLock()
    nonisolated(unsafe) private static var failedChecks: [String: [String: String]] = [:]
    /// A complete folder whose full check already failed for exactly these files, or that can
    /// never pass (a link or another owner anywhere in its path): checking it again would
    /// only repeat the failure, so the installer shows it at once (Neon round 3).
    static func knownFailed(at root: URL = root, files: [VoiceFile] = files) -> Bool {
        guard let now = identities(root, files) else { return true }
        return failures.withLock { failedChecks[root.path] == now }
    }
    /// Hashes every file against the manifest (about 95 MB, once per change) and stamps
    /// the folder when all match. A set of files that already failed is not hashed again
    /// until one of them changes. For installs made before stamps, folders someone
    /// placed by hand, restored backups, and files changed since their last check. A link
    /// anywhere in the root's own folders or below them is refused, never stamped.
    static func verifyInstall(at root: URL = root, files: [VoiceFile] = files) -> Bool {
        if installed(at: root, files: files) { return true }
        guard complete(at: root, files: files), let before = identities(root, files) else { return false }
        if failures.withLock({ failedChecks[root.path] == before }) { return false }
        guard let checked = checkedIdentities(root, files) else {
            // A file did not match its fingerprint: remembered until one of them changes.
            failures.withLock { failedChecks[root.path] = before }
            return false
        }
        // Every file matched. A stamp that cannot be written now (a full disk) or files that
        // changed during the check are not damage: nothing is remembered, the next check runs
        // again (Neon audio 7).
        guard checked == before, (try? writeStamp(root, files, checked: checked)) != nil else { return false }
        failures.withLock { failedChecks[root.path] = nil }
        return true
    }

    /// The size of a regular file. Nil for anything else, including symbolic links.
    static func size(of url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (attributes[.size] as? NSNumber)?.int64Value
    }

    /// True when the file has the expected size and SHA-256.
    static func verify(_ url: URL, _ file: VoiceFile) -> Bool {
        guard size(of: url) == file.size, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = file.size
        while remaining > 0 {
            guard let chunk = try? handle.read(upToCount: Int(min(remaining, 1 << 20))), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            remaining -= Int64(chunk.count)
        }
        return hex(hasher.finalize()) == file.sha256
    }

    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    /// "95 MB", in the decimal megabytes Finder shows.
    static func label(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }

    /// A manifest path is relative, has no empty, "." or ".." parts and no backslash.
    static func safe(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~") && !path.contains("\\")
            && !path.contains("\0") && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

enum VoiceInstallError: Error, Equatable {
    case cancelled, offline, unreachable, interrupted, damaged, files
    case server(Int)
    case space(Int64)

    init(_ error: URLError) {
        switch error.code {
        case .cancelled: self = .cancelled
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: self = .offline
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost: self = .unreachable
        default: self = .interrupted
        }
    }

    /// Worth another try from where the file stopped.
    var retryable: Bool {
        switch self {
        case .interrupted, .unreachable, .damaged: return true
        case .server(let status): return status == 408 || status == 429 || (500..<600).contains(status)
        default: return false
        }
    }

    var message: String {
        switch self {
        case .cancelled: return "Download canceled."
        case .offline: return "You’re offline. Connect to the internet, then try again."
        case .unreachable: return "Can’t reach Hugging Face. Check your connection, then try again."
        case .interrupted: return "The download stopped. Try again to continue where it left off."
        case .damaged: return "A downloaded file didn’t check out. Try again to fetch it again."
        case .files: return "Couldn’t save the voice files. Check your disk, then try again."
        case .server(let status): return "Hugging Face couldn’t send a file (error \(status)). Try again later."
        case .space(let bytes): return "Not enough free space. Free up \(max(1, Int((Double(bytes) / 1_000_000).rounded(.up)))) MB, then try again."
        }
    }
}

/// One install run. Files land in a staging folder beside Models and are checked
/// one by one; only when all of them match is the folder swapped in, so a failed or
/// canceled run never leaves a half install. Staged files survive for the next run.
final class VoiceTransfer: @unchecked Sendable {
    let files: [VoiceFile]
    let root: URL
    /// Folders someone picked that may already hold some of the files.
    let sources: [URL]
    let delays: [Double]
    let remote: (VoiceFile) -> URL
    let width: Int
    let session: URLSession
    /// A session made here belongs to this one transfer and is invalidated when it ends.
    private let ownsSession: Bool
    #if TESTING
    /// Runs right before the staged files go live (tests change a staged file here).
    var beforeInstall: ((URL) -> Void)?
    #endif

    init(files: [VoiceFile] = VoiceFiles.files, root: URL = VoiceFiles.root, sources: [URL] = [],
         session: URLSession? = nil, delays: [Double] = [1, 3, 8],
         width: Int = 4, remote: @escaping (VoiceFile) -> URL = VoiceFiles.remoteURL) {
        self.files = files
        self.root = root
        self.sources = sources
        self.session = session ?? Self.makeSession()
        self.ownsSession = session == nil
        self.delays = delays
        self.width = max(1, width)
        self.remote = remote
    }

    var staging: URL { Self.staging(for: root) }
    static func staging(for root: URL) -> URL {
        root.deletingLastPathComponent().appendingPathComponent(".\(root.lastPathComponent).download", isDirectory: true)
    }

    /// Ephemeral and uncached, so 50 MB weights never land in a URL cache too.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    /// Throws only VoiceInstallError.
    func run(progress: @escaping @Sendable (Int64) -> Void) async throws {
        defer { if ownsSession { session.invalidateAndCancel() } }
        do {
            try await perform(progress)
        } catch let error as VoiceInstallError {
            throw error
        } catch is CancellationError {
            throw VoiceInstallError.cancelled
        } catch let error as URLError {
            throw VoiceInstallError(error)
        } catch {
            throw VoiceInstallError.files
        }
    }

    private func perform(_ progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard files.allSatisfy({ VoiceFiles.safe($0.path) }) else { throw VoiceInstallError.files }
        let staging = try prepareStaging()
        let meter = Meter(files: files, report: progress)

        // Keep what an earlier run finished, then copy what a local folder already has.
        var missing: [VoiceFile] = []
        for file in files {
            try Task.checkCancellation()
            let target = staging.appendingPathComponent(file.path)
            // Every folder on the way is checked (0700, no links), resumed staging included.
            try parentFolder(of: file, in: staging)
            if VoiceFiles.verify(target, file) {
                try AppSupport.makePrivate(target)
                meter.finish(file)
            } else if try copyLocal(file, to: target, in: staging) {
                meter.finish(file)
            } else {
                missing.append(file)
            }
        }
        // A partial file larger than its target is restarted, so it counts as nothing.
        let needed = missing.reduce(Int64(0)) { total, file in
            let have = VoiceFiles.size(of: partial(for: file)).flatMap { $0 <= file.size ? $0 : nil } ?? 0
            return total + file.size - have
        }
        if needed > 0, let free = try? staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < needed + 50_000_000 {
            throw VoiceInstallError.space(needed + 50_000_000 - free)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var queue = missing[...]
            func next() {
                guard let file = queue.popFirst() else { return }
                group.addTask { try await self.download(file, in: staging, meter: meter) }
            }
            for _ in 0..<width { next() }
            while try await group.next() != nil { next() }
        }

        try Task.checkCancellation()
        #if TESTING
        beforeInstall?(staging)
        #endif
        try install(staging)
        meter.flush()
    }

    /// The folder that holds Models, created or repaired at 0700. In the app that is
    /// AppSupport's own folder; tests pass a root of their own.
    private func prepareParent() throws -> URL {
        if VoiceFiles.isAppRoot(root) {
            _ = try AppSupport.subdirectory("Models")
            return try AppSupport.directory()
        }
        return try AppSupport.ensurePrivateDirectory(root.deletingLastPathComponent())
    }

    private func prepareStaging() throws -> URL {
        do {
            _ = try prepareParent()
            let staging = try AppSupport.ensurePrivateDirectory(self.staging)
            try? AppSupport.excludeFromBackup(staging)
            return staging
        } catch {
            throw VoiceInstallError.files
        }
    }

    /// Creates each folder of `relative` under `base` at 0700, refusing symlinks.
    private func folders(_ relative: String, in base: URL) throws {
        var url = base
        for part in relative.split(separator: "/") {
            url.appendPathComponent(String(part), isDirectory: true)
            do { try AppSupport.ensurePrivateDirectory(url) } catch { throw VoiceInstallError.files }
        }
    }

    private func parentFolder(of file: VoiceFile, in base: URL) throws {
        try folders((file.path as NSString).deletingLastPathComponent, in: base)
    }

    private func partial(for file: VoiceFile) -> URL {
        staging.appendingPathComponent(file.path + ".partial")
    }

    private func copyLocal(_ file: VoiceFile, to target: URL, in staging: URL) throws -> Bool {
        let manager = FileManager.default
        // The current install first (a repair), then any folder the user picked.
        let candidates = [root.appendingPathComponent(file.path)] + sources.flatMap { VoiceFiles.candidates(for: file, in: $0) }
        for candidate in candidates where VoiceFiles.verify(candidate, file) {
            try parentFolder(of: file, in: staging)
            try? manager.removeItem(at: target)
            // On APFS this is a clone and takes no extra space.
            guard (try? manager.copyItem(at: candidate, to: target)) != nil, VoiceFiles.verify(target, file) else { continue }
            do { try AppSupport.makePrivate(target) } catch { throw VoiceInstallError.files }
            return true
        }
        return false
    }

    /// Swaps the verified staging folder in for Models in one step.
    private func install(_ staging: URL) throws {
        let manager = FileManager.default
        let expected = Set(files.map(\.path))
        if let paths = try? manager.subpathsOfDirectory(atPath: staging.path) {
            for path in paths where !expected.contains(path) {
                let url = staging.appendingPathComponent(path)
                if (try? manager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType != .typeDirectory {
                    try? manager.removeItem(at: url)
                }
            }
        }
        // Each file was hashed as it was staged. Right before they go live, every one is
        // checked again through the descriptor whose identity the stamp will record, so a
        // same-size change after staging can never be stamped as checked (REV-14).
        guard VoiceFiles.complete(at: staging, files: files), let checked = VoiceFiles.checkedIdentities(staging, files) else {
            throw VoiceInstallError.damaged
        }
        do {
            if manager.fileExists(atPath: root.path) {
                _ = try manager.replaceItemAt(root, withItemAt: staging)
            } else {
                try manager.moveItem(at: staging, to: root)
            }
            try AppSupport.ensurePrivateDirectory(root)
            try? AppSupport.excludeFromBackup(root)
        } catch {
            throw VoiceInstallError.files
        }
        // The move keeps every file's identity, so the stamp records exactly the files just
        // checked. If anything changed on the way, check them where they are now.
        if (try? VoiceFiles.writeStamp(root, files, checked: checked)) == nil {
            guard VoiceFiles.verifyInstall(at: root, files: files) else { throw VoiceInstallError.damaged }
        }
    }

    /// Retries a dropped connection from where the partial file stopped. Any attempt
    /// that gains bytes restores the retry budget, so a slow, flaky link still finishes.
    private func download(_ file: VoiceFile, in staging: URL, meter: Meter) async throws {
        let manager = FileManager.default
        let target = staging.appendingPathComponent(file.path)
        let part = partial(for: file)
        try parentFolder(of: file, in: staging)
        var budget = delays.count
        while true {
            let before = VoiceFiles.size(of: part) ?? 0
            do {
                try await fetch(file, into: part, meter: meter)
                break
            } catch let error as VoiceInstallError where error.retryable {
                if (VoiceFiles.size(of: part) ?? 0) > before { budget = delays.count }
                guard budget > 0 else { throw error }
                try await Task.sleep(for: .seconds(delays[delays.count - budget]))
                budget -= 1
            }
        }
        try? manager.removeItem(at: target)
        do {
            try manager.moveItem(at: part, to: target)
            try AppSupport.makePrivate(target)
        } catch {
            throw VoiceInstallError.files
        }
        meter.finish(file)
    }

    private func fetch(_ file: VoiceFile, into part: URL, meter: Meter) async throws {
        let manager = FileManager.default
        var offset = VoiceFiles.size(of: part) ?? 0
        if offset > file.size || (offset == 0 && manager.fileExists(atPath: part.path)) {
            try? manager.removeItem(at: part)
            offset = 0
        }
        if offset == 0, !manager.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            throw VoiceInstallError.files
        }
        guard (try? AppSupport.makePrivate(part)) != nil else { throw VoiceInstallError.files }
        var hasher = SHA256()
        if offset > 0 {
            guard let handle = try? FileHandle(forReadingFrom: part) else { throw VoiceInstallError.files }
            var left = offset
            while left > 0, let chunk = try? handle.read(upToCount: Int(min(left, 1 << 20))), !chunk.isEmpty {
                hasher.update(data: chunk)
                left -= Int64(chunk.count)
            }
            try? handle.close()
        }
        meter.update(file, offset)
        if offset < file.size {
            let stream = try FileStream(partial: part, offset: offset, expected: file.size, hasher: hasher) { meter.update(file, $0) }
            hasher = try await stream.run(session: session, url: remote(file))
        }
        guard VoiceFiles.size(of: part) == file.size, VoiceFiles.hex(hasher.finalize()) == file.sha256 else {
            try? manager.removeItem(at: part)
            meter.update(file, 0)
            throw VoiceInstallError.damaged
        }
    }
}

/// Adds up bytes across parallel files and reports at most about 20 times a second.
private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [String: Int64] = [:]
    private var reported = Date.distantPast
    private let report: @Sendable (Int64) -> Void
    init(files: [VoiceFile], report: @escaping @Sendable (Int64) -> Void) { self.report = report }

    func update(_ file: VoiceFile, _ received: Int64) {
        let total: Int64? = lock.withLock {
            bytes[file.path] = min(received, file.size)
            guard Date().timeIntervalSince(reported) >= 0.05 else { return nil }
            reported = Date()
            return bytes.values.reduce(0, +)
        }
        if let total { report(total) }
    }
    func finish(_ file: VoiceFile) {
        lock.withLock { bytes[file.path] = file.size }
        flush()
    }
    func flush() {
        let total = lock.withLock { reported = Date(); return bytes.values.reduce(0, +) }
        report(total)
    }
}

/// Streams one response body to disk while hashing it. URLSession calls the
/// delegate on its own queue and cancellation arrives from elsewhere, hence the lock.
private final class FileStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let expected: Int64
    private let progress: (Int64) -> Void
    private var hasher: SHA256
    private var written: Int64
    private var failure: VoiceInstallError?
    private var reply: CheckedContinuation<SHA256, Error>?
    private var task: URLSessionDataTask?
    private var cancelled = false

    init(partial: URL, offset: Int64, expected: Int64, hasher: SHA256, progress: @escaping (Int64) -> Void) throws {
        guard let handle = try? FileHandle(forWritingTo: partial) else { throw VoiceInstallError.files }
        try? handle.truncate(atOffset: UInt64(offset))
        try? handle.seek(toOffset: UInt64(offset))
        self.handle = handle
        self.expected = expected
        self.hasher = hasher
        self.written = offset
        self.progress = progress
    }

    func run(session: URLSession, url: URL) async throws -> SHA256 {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        // Ranges and sizes then count the file's own bytes, never a compressed stream.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if written > 0 { request.setValue("bytes=\(written)-", forHTTPHeaderField: "Range") }
        defer { try? handle.close() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<SHA256, Error>) in
                let task = session.dataTask(with: request)
                task.delegate = self
                let go: Bool = lock.withLock {
                    guard !cancelled else { return false }
                    self.reply = reply
                    self.task = task
                    return true
                }
                if go { task.resume() } else { reply.resume(throwing: VoiceInstallError.cancelled) }
            }
        } onCancel: {
            lock.withLock { () -> URLSessionDataTask? in cancelled = true; return task }?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let failed: Bool = lock.withLock {
            switch http?.statusCode ?? 0 {
            case 200:
                // The server ignored the range: start the file over.
                if written > 0 { restart() }
                if response.expectedContentLength >= 0, response.expectedContentLength != expected { failure = .damaged }
            case 206:
                if Self.rangeStart(http) != written { restart(); failure = .interrupted }
            case 416:
                restart()
                failure = .interrupted
            case let status:
                failure = .server(status)
            }
            return failure != nil
        }
        completionHandler(failed ? .cancel : .allow)
    }

    private func restart() {
        try? handle.truncate(atOffset: 0)
        try? handle.seek(toOffset: 0)
        hasher = SHA256()
        written = 0
    }

    private static func rangeStart(_ response: HTTPURLResponse?) -> Int64? {
        guard let range = response?.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix("bytes "),
              let dash = range.firstIndex(of: "-") else { return nil }
        return Int64(range[range.index(range.startIndex, offsetBy: 6)..<dash])
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let total: Int64? = lock.withLock {
            guard failure == nil else { return nil }
            guard written + Int64(data.count) <= expected else { failure = .damaged; return nil }
            do { try handle.write(contentsOf: data) } catch { failure = .files; return nil }
            hasher.update(data: data)
            written += Int64(data.count)
            return written
        }
        if let total { progress(total) } else { dataTask.cancel() }
    }

    /// Hugging Face redirects to its file CDN. Stay on HTTPS and keep the range.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme?.lowercased() == "https" else { completionHandler(nil); return }
        var next = request
        if next.value(forHTTPHeaderField: "Range") == nil, let range = task.originalRequest?.value(forHTTPHeaderField: "Range") {
            next.setValue(range, forHTTPHeaderField: "Range")
        }
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (reply, result): (CheckedContinuation<SHA256, Error>?, Result<SHA256, Error>) = lock.withLock {
            let reply = self.reply
            self.reply = nil
            if cancelled { return (reply, .failure(VoiceInstallError.cancelled)) }
            if let failure { return (reply, .failure(failure)) }
            if let error = error as? URLError { return (reply, .failure(VoiceInstallError(error))) }
            if error != nil { return (reply, .failure(VoiceInstallError.interrupted)) }
            if task.response == nil { return (reply, .failure(VoiceInstallError.interrupted)) }
            return (reply, .success(hasher))
        }
        reply?.resume(with: result)
    }
}
