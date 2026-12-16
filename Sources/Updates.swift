import AppKit
import Sparkle

/// Sparkle 2 with its standard interface. The feed is the appcast attached to the
/// latest GitHub release and every update must carry an EdDSA signature that matches
/// SUPublicEDKey. Sparkle asks for permission before it checks automatically.
@MainActor
final class Updates: NSObject, SPUStandardUserDriverDelegate {
    static let shared = Updates()
    private var controller: SPUStandardUpdaterController?

    /// Starts the updater once, only in a bundle that names a feed and a key.
    func start() {
        guard controller == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: Self.rehearsal ? self : nil,
                                                  userDriverDelegate: self)
    }

    var canCheck: Bool { controller?.updater.canCheckForUpdates ?? false }

    /// Where the loaded Sparkle framework lives, for the release smoke test.
    nonisolated static var frameworkPath: String { Bundle(for: SPUUpdater.self).bundlePath }

    func check() {
        // A menu bar app has no window in front; bring the update dialog forward.
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    // A menu bar app should not pop an update window over someone's work. Sparkle shows
    // scheduled updates gently and the menu offers Check for Updates… any time.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Update-rehearsal builds only (Info.plist SVUpdateRehearsal, which the release bundle
    /// check rejects): what Sparkle did, one line per event, in the rehearsal's own folder,
    /// so scripts/rehearse-update.sh can require the exact outcome (a signature rejection, an
    /// extracted update) instead of inferring it from timing (REV-16).
    nonisolated static let rehearsal = Bundle.main.object(forInfoDictionaryKey: "SVUpdateRehearsal") as? Bool == true
    nonisolated static let eventsName = "rehearsal-events.log"
    nonisolated private func note(_ line: String) {
        guard Self.rehearsal, let folder = try? AppSupport.directory() else { return }
        let fd = open(folder.appendingPathComponent(Self.eventsName).path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let data = Data((line + "\n").utf8)
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
    /// An abort as the rehearsal reads it (FINAL-06): every level of the error chain as
    /// "<domain> <code>", outermost first, joined by " < ", then " signature" only when Sparkle
    /// put the failure down to the update's (Ed)DSA signature: SUSignatureError (3001), or a
    /// SUValidationError (3002) whose own description names the EdDSA or (Ed)DSA signature.
    /// Sparkle 2.9.6 reports a rejected signature as SUInstallationError (4005) wrapping its
    /// installer's error, which wraps a 3002 such as "(Ed)DSA signature validation failed
    /// after using Apple code signing ...". A generic validation failure ("No suitable bundle
    /// is found", a corrupted Apple code signature) is a 3002 too, so no code alone is proof.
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
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) { note("found \(item.versionString)") }
    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) { note("no-update") }
    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) { note("downloaded \(item.versionString)") }
    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        note("download-failed \(Self.describe(error))")
    }
    /// Sparkle 2.9.6 calls this once its installer started and took the update, before it
    /// unarchives or validates anything (SPUCoreBasedUpdateDriver), so an update that is then
    /// rejected was "extracted" too.
    nonisolated func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) { note("extracted \(item.versionString)") }
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) { note("will-install \(item.versionString)") }
    /// The update is checked and staged: quitting now installs it. Sparkle keeps control (false).
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        note("ready-on-quit \(item.versionString)")
        return false
    }
    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { note("abort \(Self.describe(error))") }
}
