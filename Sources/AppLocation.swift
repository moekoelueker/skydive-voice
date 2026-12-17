import AppKit
import Darwin
import Security

/// Where this copy of the app runs from. A copy on the disk image, or one macOS
/// translocated to a random read-only path, must be moved to Applications first:
/// permissions, login items and updates would otherwise attach to a path that vanishes.
enum AppLocation {
    static var bundle: URL { Bundle.main.bundleURL }
    static let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)

    static func translocated(_ url: URL) -> Bool { url.path.contains("/AppTranslocation/") }
    static func readOnly(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }
    /// True for a translocated copy or one on a read-only volume such as the disk image.
    static func needsMove(_ url: URL = bundle) -> Bool { translocated(url) || readOnly(url) }

    /// The installed name, whatever the downloaded copy was renamed to.
    static let installedName = "Skydive Voice.app"

    enum MoveError: Error, Equatable {
        case notWritable, failed
        /// Something else has the name in Applications (another app, a link, a file).
        case occupied
        /// A newer Skydive Voice is already installed.
        case newerInstalled
        /// The copy is not this app, signed the same way.
        case notVerified
        var message: String {
            switch self {
            case .notWritable: return "Skydive Voice can’t write to Applications. Drag it there in Finder, then open it again."
            case .failed: return "Moving didn’t work. Drag Skydive Voice to Applications in Finder, then open it again."
            case .occupied: return "Something else named Skydive Voice is in Applications. Rename or remove it in Finder, then try again."
            case .newerInstalled: return "A newer Skydive Voice is already in Applications. Quit this one and open that one instead."
            case .notVerified: return "This copy of Skydive Voice couldn’t be checked. Download it again from the website."
            }
        }
    }

    /// What sits at the destination: nothing, an older or equal copy of this app (replaced),
    /// or anything else (left alone, the person decides).
    enum Existing: Equatable { case none, replaceable, occupied, newer }
    static func existing(at destination: URL, source: URL) -> Existing {
        var info = stat()
        guard lstat(destination.path, &info) == 0 else { return .none }
        guard (info.st_mode & S_IFMT) == S_IFDIR,
              let theirs = plist(destination), let ours = plist(source),
              let id = theirs["CFBundleIdentifier"] as? String, id == ours["CFBundleIdentifier"] as? String else { return .occupied }
        let installed = theirs["CFBundleVersion"] as? String ?? "0", mine = ours["CFBundleVersion"] as? String ?? "0"
        return installed.compare(mine, options: .numeric) == .orderedDescending ? .newer : .replaceable
    }
    private static func plist(_ app: URL) -> [String: Any]? {
        let url = app.appendingPathComponent("Contents/Info.plist")
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
    /// The copy is this very app: its signature is valid and meets the running app's own
    /// designated requirement (same team, same identifier). Only then is its quarantine
    /// cleared, so the rule Gatekeeper already applied to this copy carries over (REV-15).
    static func sameSignedApp(_ copy: URL) -> Bool {
        var me: SecCode?, mine: SecStaticCode?, requirement: SecRequirement?, staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(copy as CFURL, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        return SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), requirement) == errSecSuccess
    }

    /// Copies the app into Applications as "Skydive Voice.app", whatever the download was
    /// renamed to, and clears the download quarantine on the copy once its signature is
    /// checked, so macOS does not translocate it again. The new copy is made complete
    /// beside the old one first; only an older or equal Skydive Voice there goes to the
    /// Trash, and the new one takes its name. Anything else at that name, or a newer
    /// Skydive Voice, is left alone and reported. A failed copy leaves the existing app
    /// untouched; a failed swap puts it back.
    static func moveToApplications(from source: URL = bundle, into folder: URL = applications,
                                   verify: (URL) -> Bool = sameSignedApp,
                                   trash: (URL) throws -> URL? = { url in
                                       var moved: NSURL?
                                       try FileManager.default.trashItem(at: url, resultingItemURL: &moved)
                                       return moved as URL?
                                   }) throws -> URL {
        let manager = FileManager.default
        guard manager.isWritableFile(atPath: folder.path) else { throw MoveError.notWritable }
        let destination = folder.appendingPathComponent(installedName, isDirectory: true)
        guard destination.standardizedFileURL != source.standardizedFileURL else { return destination }
        guard let identifier = plist(source)?["CFBundleIdentifier"] as? String else { throw MoveError.failed }
        removeStaleStaged(in: folder, identifier: identifier)
        switch existing(at: destination, source: source) {
        case .occupied: throw MoveError.occupied
        case .newer: throw MoveError.newerInstalled
        case .none, .replaceable: break
        }
        let staged = folder.appendingPathComponent(stagedPrefix + UUID().uuidString + ".app", isDirectory: true)
        do {
            try manager.copyItem(at: source, to: staged)
        } catch {
            try? manager.removeItem(at: staged)
            throw MoveError.failed
        }
        guard verify(staged) else {
            try? manager.removeItem(at: staged)
            throw MoveError.notVerified
        }
        clearQuarantine(staged)
        var old: URL?
        do {
            // Checked again right before the swap: only this app's older copy is trashed.
            switch existing(at: destination, source: source) {
            case .occupied: throw MoveError.occupied
            case .newer: throw MoveError.newerInstalled
            case .replaceable: old = try trash(destination)
            case .none: break
            }
            try manager.moveItem(at: staged, to: destination)
        } catch {
            if let old, (try? manager.attributesOfItem(atPath: destination.path)) == nil { try? manager.moveItem(at: old, to: destination) }
            try? manager.removeItem(at: staged)
            throw error as? MoveError ?? MoveError.failed
        }
        return destination
    }

    static let stagedPrefix = ".Skydive Voice-"
    /// Hidden copies an earlier move left behind when it was interrupted (a crash or a forced
    /// quit between the copy and the swap): exactly this app's staging name with a UUID, a
    /// real folder (never a link) owned by this user, holding this app's bundle identifier.
    /// Anything else in Applications is never touched (Opus round 3). Only one copy of the
    /// app runs at a time (SingleInstance), so no other move is in progress.
    static func removeStaleStaged(in folder: URL, identifier: String) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(stagedPrefix) && name.hasSuffix(".app") {
            let middle = name.dropFirst(stagedPrefix.count).dropLast(".app".count)
            guard UUID(uuidString: String(middle)) != nil else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
                  plist(url)?["CFBundleIdentifier"] as? String == identifier else { continue }
            try? manager.removeItem(at: url)
        }
    }

    static func clearQuarantine(_ url: URL) {
        _ = removexattr(url.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let items = FileManager.default.enumerator(atPath: url.path) else { return }
        for case let item as String in items {
            _ = removexattr(url.appendingPathComponent(item).path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    /// Quits and opens `app` once this process has exited. The app allows one instance.
    static func relaunch(_ app: URL = bundle) {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Waits up to 20 seconds for this process to exit; never waits forever.
        waiter.arguments = ["-c", "i=0; while /bin/kill -0 \"$1\" 2>/dev/null && [ $i -lt 100 ]; do /bin/sleep 0.2; i=$((i+1)); done; /bin/kill -0 \"$1\" 2>/dev/null || exec /usr/bin/open \"$2\"",
                            "sh", String(getpid()), app.path]
        waiter.standardOutput = FileHandle.nullDevice
        waiter.standardError = FileHandle.nullDevice
        guard (try? waiter.run()) != nil else { return }
        // The new copy opens in the background (a menu bar app is not brought forward at
        // launch). Yielding to its bundle identifier lets its activate() succeed, so the guide it
        // reopens can get the keyboard focus too (cooperative activation, NSApplication.h); the
        // guide's window comes forward either way (SetupGuideWindow.show).
        if let identifier = Bundle.main.bundleIdentifier { NSApp.yieldActivation(toApplicationWithBundleIdentifier: identifier) }
        NSApp.terminate(nil)
    }
}
