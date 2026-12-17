import AppKit
import ScreenCaptureKit
import Security

enum Identity {
    static let skyID = "com.openai.sky.dive"
    static let skyPath = "/Applications/ChatGPT.app/Contents/Resources/Skydive.app/Contents/MacOS/Skydive"
    static let livePath = NSHomeDirectory() + "/.codex/skydive/Skydive.app/Contents/MacOS/Skydive"
    /// ChatGPT installed for one user only (common on managed Macs).
    static let userPath = NSHomeDirectory() + "/Applications/ChatGPT.app/Contents/Resources/Skydive.app/Contents/MacOS/Skydive"
    static var knownPaths: [String] { [skyPath, livePath, userPath] }
    // The voice worker's own identity check lives in Kokoro.swift (WorkerIdentity).
    static func matches(_ pid: pid_t) -> Bool {
        var requirement: SecRequirement?
        let rule = "identifier \"\(skyID)\" and anchor apple generic and certificate leaf[subject.OU] = \"2DC432GLL2\""
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == 0,
              let requirement else { return false }
        var guest: SecCode?
        let attrs = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        return SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &guest) == 0
            && guest.map { SecCodeCheckValidity($0, [], requirement) == 0 } == true
    }
    /// The running Skydive: a copy at a known install path first, then any other copy whose code
    /// signature is OpenAI's Skydive (Neon core 4: ChatGPT in a subfolder or behind a link was
    /// "not found" forever). The signature check runs once per process launch.
    static func sky() -> pid_t? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: skyID).filter { !$0.isTerminated }
        let known = Set(knownPaths)
        if let app = running.first(where: { app in
            guard let url = app.executableURL else { return false }
            return known.contains(url.path) || known.contains(url.resolvingSymlinksInPath().path)
        }) { return app.processIdentifier }
        return running.first { verified(pid: $0.processIdentifier, launched: $0.launchDate) }?.processIdentifier
    }
    /// The signature check and its clock, seams for tests.
    nonisolated(unsafe) static var signatureCheck: (pid_t) -> Bool = matches
    nonisolated(unsafe) static var clock: () -> Double = now
    /// A failed check is tried again for as long as that process runs, first after this many
    /// seconds, then twice as long each time, up to once a minute: a transient Security framework
    /// failure never hides a Skydive copy outside the known paths for good (round 2 and round 3
    /// verification, Astra).
    static let signatureRetryAfter = 2.0
    static let signatureRetryCap = 60.0
    /// The wait after `failures` failed checks in a row.
    static func signatureBackoff(_ failures: Int) -> Double {
        min(signatureRetryCap, signatureRetryAfter * pow(2, Double(min(max(0, failures - 1), 16))))
    }
    private struct Check { let launched: Date; var ok: Bool; var failures: Int; var at: Double }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var checked: [pid_t: Check] = [:]
    /// Successes are kept for the process launch. A process without a launch date is never kept:
    /// its pid may already belong to another process (Neon A5).
    static func verified(pid: pid_t, launched: Date?) -> Bool {
        guard pid > 0 else { return false }
        guard let launched else { return signatureCheck(pid) }
        let t = clock()
        lock.lock()
        let known = checked[pid].flatMap { $0.launched == launched ? $0 : nil }
        lock.unlock()
        if let known {
            if known.ok { return true }
            if t - known.at < signatureBackoff(known.failures) { return false }
        }
        let ok = signatureCheck(pid)
        lock.lock()
        if checked.count > 16 { checked.removeAll() }
        checked[pid] = Check(launched: launched, ok: ok, failures: ok ? 0 : (known?.failures ?? 0) + 1, at: t)
        lock.unlock()
        return ok
    }
    /// A window row that is Skydive's overlay: the overlay layer, visible, and not empty
    /// (Neon core 5: a zero-size or transparent helper window stalled updates and capture).
    static func overlayWindow(_ row: [String: Any], pid: pid_t) -> Bool {
        guard row[kCGWindowOwnerPID as String] as? Int32 == pid, row[kCGWindowLayer as String] as? Int == 102,
              (row[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
              let raw = row[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw) else { return false }
        return bounds.width >= 1 && bounds.height >= 1
    }
}
enum CaptureIssue: String, Error {
    static func permissionLost(_ error:Error) -> Bool {
        let e = error as NSError
        return (error as? CaptureIssue) == .denied ||
            (e.domain == SCStreamErrorDomain && e.code == -3801)
    }
    case noWindow = "Waiting for a visible Skydive window"
    case denied = "Allow Screen Recording, then reopen"
    case missing = "Waiting for Skydive"
    case identity = "Cannot verify Skydive"
    case unavailable = "No supported Skydive overlay"
    case opaque = "Overlay is opaque or unsupported"
    case busy = "Too many overlay regions"
    case failed = "Capture failed. Check permission"
}
struct Frame {
    var unchanged = false
    var ids: [UInt32] = []
    var replies: Set<String> = []
    var origins: [String:Set<UInt32>] = [:]
    var sizes: [String:Set<Int>] = [:]
    var unmarkedWidths = Set<Int>()
    var occupied = false
    var regionCount = 0
    // Notes that did not parse, by kind (BubbleReader.classify). The text stays only in this
    // frame; ReplyGate keeps keyed digests and counts, never the words.
    var unmarked: Set<String> = []
    var filtered: Set<String> = []
    // A marked answer still arriving ("Voice reply: ..." without its end yet).
    var partial = false
    // Optional "Topic: ..." label per answer. Stored in history, never spoken.
    var topics: [String:String] = [:]
    // Every window of this Skydive that still exists, on screen or not (nil: unknown). A note's
    // window missing from it was destroyed (Skydive recreated its overlay), not moved to a
    // display that is off (Neon core 1).
    var existing: Set<UInt32>?
    // The crop cache's process-randomized hash of this frame's crops (nil: none). Two partial
    // frames in a row count as an answer still arriving only when these differ (round 3, Astra).
    var fingerprint: Int?
}
actor OverlaySource {
    private var cropCache = CropCache()
    private var cache = [SCWindow]()
    private var updated = -Double.infinity
    private var owner: pid_t?

    // WindowServer metadata is cheaper than rebuilding the ScreenCaptureKit catalog.
    // Cached filters are valid only for the same verified PID and exact visible IDs.
    func windows(_ pid: pid_t) async throws -> [SCWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else {throw CaptureIssue.failed}
        let ids = Set(info.compactMap { row -> UInt32? in
            guard Identity.overlayWindow(row, pid: pid) else {return nil}
            return row[kCGWindowNumber as String] as? UInt32
        })
        guard !ids.isEmpty else {cache = []; throw CaptureIssue.noWindow}
        guard ids.count <= 6 else {throw CaptureIssue.busy}
        if owner == pid && now()-updated < 8 && Set(cache.map(\.windowID)) == ids {return cache}
        let available = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:false)
        let selected = available.windows.filter {
            $0.owningApplication?.processID == pid && $0.owningApplication?.bundleIdentifier == Identity.skyID
                && $0.windowLayer == 102 && $0.isOnScreen && ids.contains($0.windowID)
        }
        guard Set(selected.map(\.windowID)) == ids else {throw CaptureIssue.unavailable}
        owner = pid
        cache = selected
        updated = now()
        return cache
    }

    /// Whether a scan of `scanned` must also read every window that exists: only when a note
    /// still on screen was seen in a window this scan did not capture (Opus N4). The full list
    /// is the costliest WindowServer read, and the gate needs it only for that case.
    static func needsExisting(noteWindows: Set<UInt32>, scanned: Set<UInt32>) -> Bool {
        !noteWindows.isSubset(of: scanned)
    }
    /// Every window of `pid` that exists, on screen or not. Metadata only.
    static func existingWindows(_ pid: pid_t) -> Set<UInt32>? {
        guard let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String:Any]] else { return nil }
        return Set(info.compactMap { row in
            row[kCGWindowOwnerPID as String] as? Int32 == pid ? row[kCGWindowNumber as String] as? UInt32 : nil
        })
    }

    func scan(pid: pid_t,requireRecognition:Bool,noteWindows:Set<UInt32> = []) async throws -> Frame {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureIssue.denied }
        let windows = try await windows(pid)
        guard Identity.sky() == pid, Identity.matches(pid) else { throw CaptureIssue.identity }

        var frame = Frame()
        var crops = [CGImage]()
        var cropOwners = [UInt32]()
        var succeeded = false
        defer { if !succeeded {cropCache = CropCache()} }
        for w in windows {
            try Task.checkCancellation()
            guard Identity.sky() == pid, CGPreflightScreenCaptureAccess() else { throw CaptureIssue.failed }
            let filter = SCContentFilter(desktopIndependentWindow: w)
            let config = SCStreamConfiguration()
            let size = filter.contentRect.size
            // An empty window holds no answer: skip it rather than fail the whole read.
            guard size.width > 0, size.height > 0 else { continue }
            let scale = min(Double(filter.pointPixelScale), 2, sqrt(12_000_000 / (size.width * size.height)))
            config.width = max(1, Int(size.width * scale))
            config.height = max(1, Int(size.height * scale))
            config.showsCursor = false
            config.capturesAudio = false
            config.shouldBeOpaque = false
            config.ignoreShadowsSingleWindow = true
            config.includeChildWindows = false
            config.backgroundColor = CGColor.clear
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try Task.checkCancellation()
            frame.ids.append(w.windowID)
            let regions = try BubbleReader.crops(image,into:&frame)
            crops += regions
            cropOwners += Array(repeating:w.windowID,count:regions.count)
        }
        frame.ids.sort()
        if Self.needsExisting(noteWindows:noteWindows,scanned:Set(frame.ids)) {frame.existing = Self.existingWindows(pid)}
        frame.unchanged = cropCache.maySkip(crops,ids:frame.ids + [0] + cropOwners,at:now()) && !requireRecognition
        frame.fingerprint = cropCache.fingerprint
        if !frame.unchanged {
            for (crop,owner) in zip(crops,cropOwners) {
                try Task.checkCancellation()
                try BubbleReader.inspectCrop(crop,into:&frame,owner:owner)
            }
        }
        succeeded = true
        return frame
    }
}
