import Foundation
import Darwin
import Security

enum VoiceIssue: String, Error {
    case missing = "Voice not installed. Open Setup Guide"
    case signature = "Could not verify the voice helper. Reinstall the app"
    case timeout = "Voice timed out. Retry voice"
    case malformed = "Unexpected voice data. Retry voice"
    case stopped = "Voice stopped"
    case failed = "Kokoro unavailable. Retry voice"
}

/// The embedded worker must carry this identifier and be signed by the same team as
/// the app. Anything else is refused before launch and again once it is running.
enum WorkerIdentity {
    static let identifier = "com.zenalabs.SkydiveVoice.Worker"
    static var embedded: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/SkydiveVoiceWorker")
    }

    /// This process's own team identifier, or nil when it is unsigned or ad hoc.
    static let ownTeam: String? = {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return team(of: staticCode)
    }()

    static func team(of code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String else { return nil }
        return team
    }
    static func team(at url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        return team(of: code)
    }

    /// Apple-issued certificate (Apple Development or Developer ID) from `team`.
    static func requirement(team: String?) -> SecRequirement? {
        guard let team, team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        let rule = "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    /// The file on disk, fully validated, before it is started.
    static func valid(_ url: URL, team: String?) -> Bool {
        guard let requirement = requirement(team: team) else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    /// The process that actually started, so a swapped file cannot slip through.
    static func valid(pid: pid_t, team: String?) -> Bool {
        guard let requirement = requirement(team: team) else { return false }
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }
}

/// Whether the voice can start without Skydive: every pinned voice file is in place at
/// its exact size, and the embedded worker is present and passes the same-team signature
/// check. History uses this for Replay and its "voice files not installed" state.
enum VoiceReadiness {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var verified: Set<String> = []

    static func ready(root: URL = VoiceFiles.root, worker: URL = WorkerIdentity.embedded,
                      team: String? = WorkerIdentity.ownTeam) -> Bool {
        VoiceFiles.installed(at: root) && workerValid(worker, team: team)
    }

    /// The signed bundle does not change while the app runs (an update relaunches it),
    /// so a worker that passed the full check once is not hashed again.
    static func workerValid(_ worker: URL, team: String?) -> Bool {
        let key = worker.path + "\u{1}" + (team ?? "")
        guard FileManager.default.isExecutableFile(atPath: worker.path) else { return false }
        if lock.withLock({ verified.contains(key) }) { return true }
        guard WorkerIdentity.valid(worker, team: team) else { return false }
        lock.withLock { _ = verified.insert(key) }
        return true
    }
}

// One serial queue owns protocol I/O. The lock lets Stop retire only its own child
// during a blocked read. No message text is sent in argv, environment or logs.
// docs/PROTOCOL.md describes the frames.
final class Kokoro {
    private let helper: URL
    private let root: URL
    private let team: String?
    init(helper: URL = WorkerIdentity.embedded, root: URL = VoiceFiles.root, team: String? = WorkerIdentity.ownTeam) {
        self.helper = helper
        self.root = root
        self.team = team
    }

    static let synthesisTimeout = 25.0
    /// Checks the samples of an audio reply before they reach the player.
    static func samples(_ reply: WorkerMessage) throws -> [Float] {
        guard let values = reply.samples(), values.count <= 1_440_000,
              values.allSatisfy({ $0.isFinite && abs($0) <= 4 }),
              values.contains(where: { abs($0) > 0.001 }) else { throw VoiceIssue.malformed }
        // Kokoro may overshoot full scale (up to +12 dB here): scale such a chunk down to it
        // instead of clipping harshly in the listener's ears (Neon audio 11).
        let peak = values.reduce(Float(0)) { max($0, abs($1)) }
        return peak > 1 ? values.map { $0 / peak } : values
    }

    private let lock = NSLock()
    private let proc = Process()
    private let input = Pipe(), output = Pipe()
    private var closed = false
    private(set) var loaded = false
    var processID: pid_t { proc.processIdentifier }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        if proc.isRunning {
            proc.terminate()
            DispatchQueue.global().asyncAfter(deadline:.now()+0.25) { [proc] in
                if proc.isRunning { _ = Darwin.kill(proc.processIdentifier,SIGKILL) }
            }
        }
    }
    deinit { close() }

    /// Starts the worker, checks who it is and agrees on a protocol version.
    func start() throws {
        guard FileManager.default.isExecutableFile(atPath:helper.path), WorkerIdentity.valid(helper,team:team) else {
            throw VoiceIssue.signature
        }
        proc.executableURL = helper
        // FluidAudio reads its shared G2P assets from ~/.cache; this home keeps them in Models.
        // CFFIXED_USER_HOME is honored under the hardened runtime (checked with a Developer ID
        // signed build); HOME points there too, so nothing in the worker reaches ~/.cache.
        proc.environment = ["CFFIXED_USER_HOME":VoiceFiles.workerHome(root).path,
                            "PATH":"/usr/bin:/bin", "HOME":VoiceFiles.workerHome(root).path]
        proc.qualityOfService = .userInitiated
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = FileHandle.nullDevice
        try lock.withLock {
            guard !closed else { throw VoiceIssue.stopped }
            try proc.run()
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard WorkerIdentity.valid(pid:proc.processIdentifier,team:team) else { close(); throw VoiceIssue.signature }
        // A worker that never answers is stopped here, not left to the caller.
        let hello: WorkerMessage
        do { hello = try exchange(.hello(),timeout:10) } catch { close(); throw error }
        guard hello.type == .hello, hello.version.map({ (WorkerProtocol.minVersion...WorkerProtocol.maxVersion).contains($0) }) == true,
              hello.voices?.contains(WorkerProtocol.voice) == true else { close(); throw VoiceIssue.signature }
    }
    func load() throws {
        // Installed means verified (VoiceFiles.installed: complete and stamped after the
        // last full SHA-256 check), never only the right sizes. Complete files whose stamp
        // no longer matches (a Migration Assistant or backup restore changes every file's
        // identity) are checked once here, on the worker's background queue, and stamped.
        guard VoiceFiles.ready(at:root) else {throw VoiceIssue.missing}
        try start()
        let reply: WorkerMessage
        do { reply = try exchange(.load(id:UUID(),directory:root.path),timeout:60) } catch { close(); throw error }
        if reply.code == WorkerMessage.Code.modelMissing { close(); throw VoiceIssue.missing }
        guard reply.type == .loaded else { close(); throw VoiceIssue.failed }
        loaded = true
    }
    #if TESTING
    /// Load without the app-side file check: what the worker itself finds in `root`.
    func loadReply() throws -> WorkerMessage {
        try start()
        return try exchange(.load(id:UUID(),directory:root.path),timeout:60)
    }
    #endif
    func synthesize(_ text:String) throws -> [Float] {
        guard loaded, (1...180).contains(text.count) else {throw VoiceIssue.failed}
        // A 180-character piece full of unusual words can take over 10 s on a busy older Mac.
        let reply = try exchange(.synthesize(id:UUID(),text:text),timeout:Self.synthesisTimeout)
        guard reply.type == .audio else {throw VoiceIssue.failed}
        return try Self.samples(reply)
    }
    private func exact(_ count:Int, by deadline:Double) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        var data = Data()
        while data.count < count {
            let ms = Int32(max(0,(deadline-now())*1000))
            guard ms > 0 else { throw VoiceIssue.timeout }
            var item = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            let n = poll(&item,1,ms)
            if n < 0 && errno == EINTR {continue}
            guard n > 0 else { throw VoiceIssue.timeout }
            var part = Data(count:min(65536,count-data.count))
            let readCount = part.withUnsafeMutableBytes { Darwin.read(fd,$0.baseAddress,$0.count) }
            if readCount < 0 && errno == EINTR {continue}
            guard readCount > 0 else {throw VoiceIssue.failed}
            data.append(part.prefix(readCount))
        }
        return data
    }
    /// Sends one frame and waits for its reply. A hello reply carries no id; every
    /// other reply must echo the request's id.
    private func exchange(_ request: WorkerMessage, timeout:Double) throws -> WorkerMessage {
        try lock.withLock {
            guard !closed else {throw VoiceIssue.stopped}
            guard proc.isRunning else {throw VoiceIssue.failed}
        }
        guard let packet = try? WorkerFraming.encode(request) else {throw VoiceIssue.failed}
        try input.fileHandleForWriting.write(contentsOf:packet)
        let deadline = now()+timeout
        guard let size = WorkerFraming.length(try exact(4,by:deadline)) else {throw VoiceIssue.malformed}
        let body = try exact(size,by:deadline)
        guard let reply = try? WorkerFraming.decode(body) else {throw VoiceIssue.malformed}
        guard reply.id == request.id else { throw VoiceIssue.malformed }
        return reply
    }
}
