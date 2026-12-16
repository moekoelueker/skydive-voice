import Foundation
import Darwin

/// The one place that creates the app's private folder,
/// ~/Library/Application Support/Skydive Voice, and keeps it at mode 0700.
/// Every feature that writes there (voice files, history) goes through this,
/// so the order things run in never leaves a folder readable by others.
enum AppSupport {
    /// Update-rehearsal builds (Info.plist SVUpdateRehearsal, which release builds never
    /// carry) keep their own folder, so a rehearsal never reads or writes the real
    /// history or voice files.
    static let folderName = Bundle.main.object(forInfoDictionaryKey: "SVUpdateRehearsal") as? Bool == true
        ? "Skydive Voice Rehearsal" : "Skydive Voice"

    /// ~/Library/Application Support, as a path. The one place every default location
    /// (voice files, history) starts from. Test builds never resolve the real one: a test
    /// that needs the app's layout installs a scratch base it created and verified
    /// (TestIsolation), and anything else stops the test before a single write.
    static var applicationSupport: URL {
        #if TESTING
        guard let base = TestIsolation.base else {
            fatalError("A test reached the real Application Support folder. Install a scratch base with TestIsolation first.")
        }
        return base
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
    }

    static func directory(fileManager: FileManager = .default) throws -> URL {
        let base = applicationSupport
        try fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        return try ensurePrivateDirectory(base.appendingPathComponent(folderName, isDirectory: true))
    }

    static func subdirectory(_ name: String, fileManager: FileManager = .default) throws -> URL {
        try ensurePrivateDirectory(try directory(fileManager: fileManager)
            .appendingPathComponent(name, isDirectory: true))
    }

    /// Creates the folder at 0700, or repairs an existing one. Refuses symlinks,
    /// non-folders and folders owned by another user. Checks and repairs go through a
    /// descriptor opened without following links, so a swapped path cannot redirect them.
    @discardableResult
    static func ensurePrivateDirectory(_ url: URL) throws -> URL {
        let path = url.path
        if mkdir(path, 0o700) != 0 && errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteInvalidFileName) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw CocoaError(.fileWriteInvalidFileName) }
        guard info.st_uid == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        if (info.st_mode & 0o777) != 0o700 {
            guard fchmod(fd, 0o700) == 0, fstat(fd, &info) == 0, (info.st_mode & 0o777) == 0o700 else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        return url
    }

    /// Sets an existing regular file (for example a SQLite database or its -wal/-shm
    /// files) to 0600 and verifies it. Refuses symlinks and files owned by someone else.
    /// A missing file is fine (SQLite creates side files lazily).
    static func makePrivate(_ file: URL) throws {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return }
            throw CocoaError(errno == ELOOP ? .fileWriteInvalidFileName : .fileReadUnknown)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileWriteInvalidFileName) }
        guard info.st_uid == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        if (info.st_mode & 0o777) != 0o600 {
            guard fchmod(fd, 0o600) == 0, fstat(fd, &info) == 0,
                  (info.st_mode & 0o777) == 0o600 else { throw CocoaError(.fileWriteNoPermission) }
        }
    }

    /// Opens a folder whose last `owned` path components belong to the app (for history:
    /// "Skydive Voice/History") one component at a time, never following a link, and
    /// checks each is a folder owned by this user. Everything destructive starts here,
    /// so a symlinked app folder can never redirect a delete to someone else's files.
    /// Returns a descriptor the caller closes.
    static func openOwnedDirectory(_ url: URL, owned: Int) throws -> Int32 {
        var parts: [String] = []
        var base = url.standardizedFileURL
        for _ in 0..<max(1, owned) {
            parts.insert(base.lastPathComponent, at: 0)
            base = base.deletingLastPathComponent()
        }
        guard let real = realpath(base.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        var fd = open(real, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        free(real)
        guard fd >= 0 else { throw CocoaError(.fileNoSuchFile) }
        for part in parts {
            let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { throw CocoaError(errno == ENOENT ? .fileNoSuchFile : .fileWriteInvalidFileName) }
            var info = stat()
            guard fstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
                close(next)
                throw CocoaError(.fileWriteInvalidFileName)
            }
            fd = next
        }
        return fd
    }

    /// Deletes the named regular files inside a folder opened by openOwnedDirectory and
    /// verifies they are gone. Never follows a link; anything that is not a regular file
    /// owned by this user stops it. A file that is already missing is fine.
    static func removeFiles(_ names: [String], in folder: Int32) throws {
        for name in names {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw CocoaError(.fileReadUnknown)
            }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { throw CocoaError(.fileWriteInvalidFileName) }
            guard unlinkat(folder, name, 0) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
        for name in names {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// Checks a path that is about to be opened (for example the history database):
    /// it must not exist yet, or be a regular file owned by this user. Never a symlink.
    static func checkOpenable(_ file: URL) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw CocoaError(.fileReadUnknown)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
    }

    /// Keeps a folder out of Time Machine and checks that it took. History relies on
    /// this for its privacy promise, so the caller decides what a failure means.
    static func excludeFromBackup(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        target.removeAllCachedResourceValues()
        guard (try target.resourceValues(forKeys: [.isExcludedFromBackupKey])).isExcludedFromBackup == true else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

#if TESTING
/// Test builds only. The scratch Application Support base the app's default locations
/// resolve to (AppSupport.applicationSupport). Nothing is installed by default, so a test
/// that would reach the real ~/Library/Application Support/Skydive Voice stops instead.
enum TestIsolation {
    nonisolated(unsafe) private(set) static var base: URL?
    static let markerPrefix = ".skydive-voice-test-isolation-"

    enum Refusal: Error { case notTemporary, link, notOwned, noMarker, homeDiffers }

    /// Uses `home`/Library/Application Support as the base, after checking that `home` is
    /// a scratch folder the parent test created for this run: a real folder (no link on
    /// the way) under this user's temporary directory, owned by this user, holding the
    /// marker file named for `token` with `token` inside, and the home this process
    /// actually runs with. Throws before anything is written otherwise.
    static func install(home: URL, token: String) throws {
        guard !token.isEmpty, let resolved = canonical(home.path), resolved == home.path else { throw Refusal.link }
        guard let temporary = canonical(NSTemporaryDirectory()), resolved.hasPrefix(temporary + "/") else { throw Refusal.notTemporary }
        // Every folder below the temporary directory is a real folder owned by this user.
        var walked = temporary
        for part in resolved.dropFirst(temporary.count + 1).split(separator: "/") {
            walked += "/" + part
            var info = stat()
            guard lstat(walked, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw Refusal.link }
            guard info.st_uid == getuid() else { throw Refusal.notOwned }
        }
        let marker = resolved + "/" + markerPrefix + token
        var info = stat()
        guard lstat(marker, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              (try? String(contentsOfFile: marker, encoding: .utf8)) == token else { throw Refusal.noMarker }
        // The process must really run with that home (CFFIXED_USER_HOME and HOME), so
        // nothing that still asks Foundation for the home folder lands in the real one.
        guard canonical(NSHomeDirectory()) == resolved else { throw Refusal.homeDiffers }
        base = URL(fileURLWithPath: resolved, isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }
    static func canonical(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}
#endif

