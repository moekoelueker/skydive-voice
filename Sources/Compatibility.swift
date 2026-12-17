import AppKit
import Darwin

/// Skydive changes without notice. This build was verified against one version; when a
/// different version shows windows that fail the overlay allowlist, say so calmly.
enum SkydiveCompatibility {
    /// The Skydive version this release was tested with (CFBundleShortVersionString).
    static let testedVersion = "26.1213.1002518"
    static let dismissedKey = "compatibility.dismissedSkydiveVersion"
    static let notice = "Skydive updated. Replies may not work until Skydive Voice updates."
    static let helpURL = URL(string: "https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac")!

    /// The installed Skydive's version: the running copy first, then the known install paths.
    static func installedVersion(pid: pid_t? = nil) -> String? {
        var bundles: [URL] = []
        if let pid, let url = NSRunningApplication(processIdentifier: pid)?.bundleURL { bundles.append(url) }
        bundles += Identity.knownPaths.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        }
        for bundle in bundles {
            if let version = version(of: bundle) { return version }
        }
        return nil
    }

    /// Read from disk every time. Bundle(url:) caches Info.plist for the life of the
    /// process, so an always-on app would never notice Skydive updating in place.
    static func version(of bundle: URL) -> String? {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }

    static var installed: Bool {
        Identity.knownPaths.contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Skydive's on-screen windows above ordinary app windows: how many there are and
    /// how many sit at the overlay layer the capture allowlist accepts. Metadata only.
    static func windows(pid: pid_t) -> (elevated: Int, overlay: Int) {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return (0, 0)
        }
        var elevated = 0, overlay = 0
        for row in info where row[kCGWindowOwnerPID as String] as? Int32 == pid {
            let layer = row[kCGWindowLayer as String] as? Int ?? 0
            let alpha = row[kCGWindowAlpha as String] as? Double ?? 1
            let bounds = row[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let width = bounds["Width"] as? Double ?? 0, height = bounds["Height"] as? Double ?? 0
            guard layer >= 20, alpha > 0.05, width >= 40, height >= 20 else { continue }
            elevated += 1
            if layer == 102 { overlay += 1 }
        }
        return (elevated, overlay)
    }
}

/// Decides when to show the notice. Fed every few seconds while monitoring.
struct CompatibilityWatch {
    static let needed = 3
    private(set) var strikes = 0

    /// `visible`: Skydive windows on screen above ordinary windows. `failing`: none of
    /// them passed the overlay allowlist in this check. A hidden Skydive never counts.
    mutating func observe(version: String?, visible: Int, failing: Bool, dismissed: String?) -> Bool {
        guard let version, version != SkydiveCompatibility.testedVersion, dismissed != version,
              visible > 0, failing else {
            strikes = 0
            return false
        }
        strikes += 1
        return strikes >= Self.needed
    }

    /// Checks in a row where the overlay passed but its notes did not parse (Opus F9).
    private(set) var unparsed = 0
    /// The overlay itself passes, but a Skydive version other than the tested one shows note
    /// regions that never parse: its answer format may have changed. `regions`: the last read
    /// saw notes that did not parse (unmarked answers excluded: they mean the custom
    /// instructions were reset, which the pill explains). `parsed`: it read a marked answer,
    /// which resets the count. Neither (nothing on screen) keeps it.
    mutating func observeNotes(version: String?, regions: Bool, parsed: Bool, dismissed: String?) -> Bool {
        guard let version, version != SkydiveCompatibility.testedVersion, dismissed != version else {
            unparsed = 0
            return false
        }
        if parsed { unparsed = 0; return false }
        guard regions else { return false }
        unparsed += 1
        return unparsed >= Self.needed
    }
}

/// What Copy diagnostics puts on the clipboard: versions and states only. Never an
/// answer, a window title, a file path or a user name.
struct Diagnostics {
    var appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    var appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    var system = ProcessInfo.processInfo.operatingSystemVersionString
    var chip = Diagnostics.sysctl("machdep.cpu.brand_string") ?? "unknown"
    var skydiveVersion: String?
    var skydiveInstalled = false
    var skydiveRunning = false
    var skydiveVerified = false
    var overlayMatched = false
    var captureStatus = ""
    var permission = false
    var mode = ""
    var voiceStatus = ""
    var voiceFiles = 0
    var setupCompleted = false
    var location = "Applications"
    var updatesStarted = false
    var updatesChecks = false
    var updatesAutomatic = false
    var updates = UpdateDiagnostics()
    /// The status line Settings shows, for Help's list.
    var updateStatus = ""
    var updateProblem = false
    /// What became of the last answer (LastNote): a reason only, never text or time.
    var lastNote: LastNote?
    /// The current output's name (Help only, never copied) and whether it is approved.
    var outputName: String?
    var outputApproved = false
    /// The call guard: "on", "off" or "unavailable" (no process could be named as using the
    /// microphone, so nothing pauses for calls).
    var callDetection = "on"

    static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return String(cString: value)
    }

    var text: String {
        let yes = { (flag: Bool) in flag ? "yes" : "no" }
        return """
        Skydive Voice \(appVersion) (\(appBuild)), running from \(location)
        macOS \(system), \(chip)
        Skydive \(skydiveVersion ?? "not found"), tested with \(SkydiveCompatibility.testedVersion); installed \(yes(skydiveInstalled)), running \(yes(skydiveRunning)), verified \(yes(skydiveVerified))
        Overlay matched: \(yes(overlayMatched)); capture status: \(captureStatus)
        Screen Recording allowed: \(yes(permission)); monitoring: \(mode); call detection: \(callDetection)
        Voice: \(voiceStatus); voice files: \(voiceFiles) of \(VoiceFiles.files.count), revision \(VoiceFiles.shortRevision)
        Setup completed: \(yes(setupCompleted)); last answer: \(lastAnswerText); output approved: \(outputName == nil ? "unknown" : yes(outputApproved))
        \(updateText)
        """
    }

    /// The last answer's outcome for Copy diagnostics: a reason only (Opus F1).
    var lastAnswerText: String {
        switch lastNote?.outcome {
        case nil: return "none yet"
        case .spoken?: return "spoken"
        case .found?: return "found, automatic replies off"
        case let .skipped(reason)?: return "not spoken (\(reason.rawValue))"
        }
    }

    /// Update lines (U30): switches, the last check and its result, what is pending, a rejected
    /// build and failed installs this launch. No paths.
    var updateText: String {
        let on = { (flag: Bool) in flag ? "on" : "off" }
        let last = updates.lastCheck.map { "\($0.date.formatted(.iso8601)) \(UpdateCopy.result($0.result))" } ?? "never"
        let rejected = updates.rejected.map { "build \($0.build) on \($0.date.formatted(.iso8601.year().month().day()))" } ?? "none"
        return """
        Updates: \(updatesStarted ? "running" : "not started"); daily checks \(on(updatesChecks)), automatic install \(on(updatesAutomatic))
        Last update check: \(last); pending: \(updates.pending ?? "none"); rejected: \(rejected); failed installs this launch: \(updates.attempts)
        """
    }
}
