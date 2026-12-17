import AppKit
import ScreenCaptureKit
import os

/// Screen Recording checks for the Setup Guide's Permission step and Settings' footer.
///
/// Two answers can differ while the app runs: `preflight` is what this process may use (the
/// capture path checks it), and on some macOS versions it keeps its launch-time answer until the
/// app relaunches. `probe` asks ScreenCaptureKit for real, so it can see a switch turned on
/// since launch. When only the probe says yes, the app needs a relaunch to use the access.
enum ScreenAccess {
    static func preflight() -> Bool { CGPreflightScreenCaptureAccess() }

    /// True when ScreenCaptureKit lists the screen's windows for this process right now. Call it
    /// only after the person asked for access in this run, so it never brings up macOS's request.
    static func probe() async -> Bool {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            return true
        } catch {
            return false
        }
    }

    /// `tccutil reset ScreenCapture <bundle>`, for this app's own bundle identifier only. Never the
    /// bare service, which would reset the switch of every app on the Mac; nil for anything that
    /// is not a plain bundle identifier.
    static func resetArguments(bundle: String?) -> [String]? {
        guard let bundle, !bundle.isEmpty, !bundle.hasPrefix("-"),
              bundle.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        return ["reset", "ScreenCapture", bundle]
    }

    /// Removes macOS's Screen Recording entry for this app (all of its copies), off the main
    /// thread. Runs only after the person clicked the guide's reset button. Reports on the main
    /// queue whether tccutil succeeded.
    static func reset(bundle: String? = Bundle.main.bundleIdentifier, _ done: @escaping @MainActor (Bool) -> Void) {
        guard let arguments = resetArguments(bundle: bundle) else {
            DispatchQueue.main.async { MainActor.assumeIsolated { done(false) } }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            var succeeded = false
            if (try? process.run()) != nil {
                process.waitUntilExit()
                succeeded = process.terminationStatus == 0
            }
            log.notice("Screen Recording reset for this app: \(succeeded ? "done" : "failed", privacy: .public)")
            DispatchQueue.main.async { MainActor.assumeIsolated { done(succeeded) } }
        }
    }

    /// Which check saw the switch first, so a real run shows whether macOS needs the relaunch.
    static let log = Logger(subsystem: "com.zenalabs.SkydiveVoice", category: "screen-recording")
}

/// Settings' "Screen Recording needed" footer checks by itself while it is on screen: about once
/// a second, and at once when the app or its window comes forward. Without that footer, or with
/// Settings closed, hidden or minimized, there is no timer at all.
@MainActor
final class AccessWatch {
    nonisolated static let defaultInterval: TimeInterval = 1
    private let interval: TimeInterval
    private let needed: () -> Bool
    private let onScreen: () -> Bool
    private let check: () -> Void
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    var ticking: Bool { timer != nil }

    init(window: NSWindow, interval: TimeInterval = AccessWatch.defaultInterval,
         needed: @escaping () -> Bool, onScreen: @escaping () -> Bool, check: @escaping () -> Void) {
        self.interval = interval
        self.needed = needed
        self.onScreen = onScreen
        self.check = check
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didUnhideNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cameForward() }
            })
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cameForward() }
            })
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSApplication.didHideNotification] {
            observers.append(center.addObserver(forName: name, object: name == NSApplication.didHideNotification ? nil : window,
                                                queue: .main) { [weak self] _ in
                // After the window or app finished going away, so onScreen() reads the new state.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.update() } }
            })
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private var wanted: Bool { onScreen() && needed() }

    /// Starts or stops the timer for what is on screen now. Call it when the footer's state changes.
    func update() {
        if wanted {
            guard timer == nil else { return }
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer.tolerance = interval * 0.2
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
        }
    }
    private func tick() {
        guard wanted else { update(); return }
        check()
    }
    private func cameForward() {
        update()
        if wanted { check() }
    }
}
