import AppKit
import ScreenCaptureKit
import Security

enum Identity {
    static let skyID = "com.openai.sky.dive"
    static let skyPath = "/Applications/ChatGPT.app/Contents/Resources/Skydive.app/Contents/MacOS/Skydive"
    static let livePath = NSHomeDirectory() + "/.codex/skydive/Skydive.app/Contents/MacOS/Skydive"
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
    static func sky() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: skyID)
            .first { !$0.isTerminated && [skyPath, livePath].contains($0.executableURL?.path ?? "") }?.processIdentifier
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
    // Optional "Topic: ..." label per answer. Stored in history, never spoken.
    var topics: [String:String] = [:]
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
            guard row[kCGWindowOwnerPID as String] as? Int32 == pid,
                  row[kCGWindowLayer as String] as? Int == 102 else {return nil}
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

    func scan(pid: pid_t,requireRecognition:Bool) async throws -> Frame {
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
            guard size.width > 0, size.height > 0 else { throw CaptureIssue.unavailable }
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
        frame.unchanged = cropCache.maySkip(crops,ids:frame.ids + [0] + cropOwners,at:now()) && !requireRecognition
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
