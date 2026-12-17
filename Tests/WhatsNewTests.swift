import AppKit

// What's new (1.0.1, N3): the release notes bundled up to the running version, the page Settings >
// About shows, the quiet menu row after an update, telling an update at launch, Update complete, and
// the bundle check.

@MainActor
func whatsNewFeatureTests(only: String? = nil) throws {
    let cases: [(String, () throws -> Void)] = [
        ("releaseNotes", releaseNotesTests),
        ("whatsNew", whatsNewTests),
        ("launchDetection", launchDetectionTests),
        ("updateComplete", updateCompleteTests),
        ("bundledNotes", bundledNotesTests),
    ]
    for (name, body) in cases where only == nil || only == name { try body() }
}

// MARK: - N3: release notes, What's new

func releaseNotesTests() throws {
    precondition(ReleaseNotes.compare("1.0.10", "1.0.9") == .orderedDescending && ReleaseNotes.compare("1.1", "1.0.9") == .orderedDescending)
    precondition(ReleaseNotes.compare("1.0", "1.0.0") == .orderedSame && ReleaseNotes.compare("1.0.0", "1.0.1") == .orderedAscending)
    precondition(ReleaseNotes.isVersion("1.0.1") && !ReleaseNotes.isVersion("README") && !ReleaseNotes.isVersion("1.0.1-beta"))
    let note = ReleaseNotes.parse(version: "1.0.1", text: "Short summary.\nFirst item.\n\n  Second item.  \n")
    precondition(note == ReleaseNote(version: "1.0.1", summary: "Short summary.", items: ["First item.", "Second item."]))
    precondition(ReleaseNotes.parse(version: "1.0.1", text: "\n\n") == nil)
    // The repository's notes: what 1.0.1 shows, and 1.0.0 as an earlier update with its summary.
    let repo = ReleaseNotes.load(URL(fileURLWithPath: "docs/release-notes", isDirectory: true))
    precondition(repo.map(\.version).prefix(2) == ["1.0.1", "1.0.0"], "\(repo.map(\.version))")
    let page = ReleaseNotes.page(repo, running: "1.0.1")!
    precondition(page.current.version == "1.0.1" && !page.current.items.isEmpty && page.earlier.map(\.version) == ["1.0.0"])
    precondition(page.earlier[0].summary == "First public release.")
    // 0, 1 and 4 earlier versions: at most three, newest first, never one above the running version.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-notes-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func write(_ version: String) throws { try Data("Summary of \(version).\nItem of \(version).\n".utf8).write(to: folder.appendingPathComponent("\(version).txt")) }
    try write("1.0.0")
    precondition(ReleaseNotes.page(ReleaseNotes.load(folder), running: "1.0.0")?.earlier.isEmpty == true)
    precondition(ReleaseNotes.page(ReleaseNotes.load(folder), running: "1.0.1") == nil, "no notes for the running version: nothing to show")
    for v in ["1.0.1", "1.0.2", "1.0.10", "1.1.0", "2.0.0"] { try write(v) }
    try Data("ignored".utf8).write(to: folder.appendingPathComponent("README.md"))
    let four = ReleaseNotes.page(ReleaseNotes.load(folder), running: "1.1.0")!
    precondition(four.current.version == "1.1.0" && four.earlier.map(\.version) == ["1.0.10", "1.0.2", "1.0.1"])
    precondition(four.earlier[0].summary == "Summary of 1.0.10.")
    let one = ReleaseNotes.page(ReleaseNotes.load(folder), running: "1.0.1")!
    precondition(one.earlier.map(\.version) == ["1.0.0"])
    print("PASS release notes: line 1 is the summary, the rest the items; the page shows the running version and up to three earlier ones, newest first")
}

@MainActor
func whatsNewTests() {
    let notes = [ReleaseNote(version: "1.0.2", summary: "Two.", items: ["New."]), ReleaseNote(version: "1.0.1", summary: "One.", items: ["Old."])]
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    // The first launch on a newer version: one quiet row until the notes are seen.
    let r = UpdateRig(running: 7)
    defer { r.done() }
    var w = WhatsNewModel(store: r.store, running: "1.0.2", notes: notes, updated: true, now: start)
    precondition(w.menuRow(now: start) == "1.0.2" && w.page?.current.version == "1.0.2")
    precondition(r.store.whatsNew == WhatsNewRecord(version: "1.0.2", date: start))
    // A relaunch keeps it; seeing it once ends it for good.
    w = WhatsNewModel(store: r.store, running: "1.0.2", notes: notes, updated: false, now: start.addingTimeInterval(3600))
    precondition(w.menuRow(now: start.addingTimeInterval(3600)) == "1.0.2")
    w.opened()
    precondition(w.menuRow(now: start.addingTimeInterval(3600)) == nil && r.store.whatsNew == nil)
    w = WhatsNewModel(store: r.store, running: "1.0.2", notes: notes, updated: false, now: start.addingTimeInterval(7200))
    precondition(w.menuRow(now: start.addingTimeInterval(7200)) == nil)
    // Seven days pass unopened: gone, and its record with it.
    let week = UpdateRig(running: 7)
    defer { week.done() }
    let v = WhatsNewModel(store: week.store, running: "1.0.2", notes: notes, updated: true, now: start)
    precondition(v.menuRow(now: start.addingTimeInterval(WhatsNewModel.shownFor - 60)) == "1.0.2")
    precondition(v.menuRow(now: start.addingTimeInterval(WhatsNewModel.shownFor + 1)) == nil && week.store.whatsNew == nil)
    // No update this launch: no row, nothing stored; About still has the page.
    let same = UpdateRig(running: 7)
    defer { same.done() }
    let f = WhatsNewModel(store: same.store, running: "1.0.2", notes: notes, updated: false, now: start)
    precondition(f.menuRow(now: start) == nil && same.store.whatsNew == nil && f.page != nil)
    // No notes for the version that is running: nothing to show, nothing stored.
    let bare = UpdateRig(running: 8)
    defer { bare.done() }
    let b = WhatsNewModel(store: bare.store, running: "1.0.3", notes: notes, updated: true, now: start)
    precondition(b.menuRow(now: start) == nil && bare.store.whatsNew == nil && b.page == nil)
    // A record left by an older version is dropped.
    bare.store.whatsNew = WhatsNewRecord(version: "1.0.2", date: start)
    let stale = WhatsNewModel(store: bare.store, running: "1.0.2", notes: notes, updated: false, now: start)
    precondition(stale.menuRow(now: start) == "1.0.2")
    let newer = WhatsNewModel(store: bare.store, running: "1.0.3", notes: notes + [ReleaseNote(version: "1.0.3", summary: "Three.", items: ["x"])],
                              updated: false, now: start)
    precondition(newer.menuRow(now: start) == nil && bare.store.whatsNew == nil)
    print("PASS What's new: one quiet menu row from the first launch on a newer version, until seen once or 7 days pass; none without an update or notes")
}

/// UpdateStore.launched: an update is told at launch, however it arrived.
func launchDetectionTests() {
    func launch(_ prepare: (UserDefaults) -> Void, _ versions: [String]) -> [Bool] {
        let (defaults, cleanup) = scratchDefaults()
        defer { cleanup() }
        prepare(defaults)
        let store = UpdateStore(defaults: defaults)
        return versions.map { store.launched(version: $0) }
    }
    // A fresh install is never an update; the version is remembered from its first launch.
    precondition(launch({ _ in }, ["1.0.1", "1.0.1", "1.0.2", "1.0.10"]) == [false, false, true, true])
    // 1.0.0 stored no version: an existing install without it came from 1.0.0 (setup completed,
    // skipped, or Sparkle ran before).
    precondition(launch({ $0.set(true, forKey: SetupState.completedKey) }, ["1.0.1", "1.0.1"]) == [true, false])
    precondition(launch({ $0.set(true, forKey: "setup.dismissed") }, ["1.0.1"]) == [true])
    precondition(launch({ $0.set(true, forKey: "SUHasLaunchedBefore") }, ["1.0.1"]) == [true])
    // A 0.4 upgrade that has not finished the 1.0 setup chooses in the guide: not an update here.
    precondition(launch({ $0.set(true, forKey: "SUHasLaunchedBefore"); $0.set(true, forKey: "setup.upgradingFrom04") }, ["1.0.1"]) == [false])
    // Older or the same: not an update.
    precondition(launch({ $0.set("1.0.3", forKey: UpdateStore.lastVersionKey) }, ["1.0.2", "1.0.3"]) == [false, true])
    print("PASS launch detection: a newer version than the last run is an update, 1.0.0 counts for an existing install without a version, a fresh install or a 0.4 upgrade in setup never does")
}

/// When and how Update complete comes forward.
@MainActor
func updateCompleteTests() throws {
    // A click of ours: in front and active. Everything else (automatic, install on quit, Sparkle's
    // dialog in 1.0.0): quiet. Switched off or no update: nothing.
    precondition(AfterUpdateFocus.after(updated: true, showAfter: true, installed: .click) == .activate)
    precondition(AfterUpdateFocus.after(updated: true, showAfter: true, installed: .automatic) == .quiet)
    precondition(AfterUpdateFocus.after(updated: true, showAfter: true, installed: nil) == .quiet)
    precondition(AfterUpdateFocus.after(updated: true, showAfter: false, installed: .click) == nil)
    precondition(AfterUpdateFocus.after(updated: false, showAfter: true, installed: .click) == nil)
    // Our install records its kind, and the next launch reads it.
    let r = UpdateRig()
    defer { r.done() }
    r.automatic = false
    r.stage()
    r.model.click()
    r.clock.advance(1.1)
    precondition(r.store.installing?.kind == "click")
    r.relaunch(running: 7)
    precondition(r.model.installedOnLaunch && r.model.installedKind == .click)
    let a = UpdateRig()
    defer { a.done() }
    a.stage()
    a.clock.advance(1.1)
    precondition(a.store.installing?.kind == "automatic")
    a.relaunch(running: 7)
    precondition(a.model.installedKind == .automatic)
    // A record from before the kind was stored: quiet.
    let old = UpdateRig(running: 7) { UpdateStore(defaults: $0).installing = UpdateInstalling(from: 6, to: 7, version: "1.0.2") }
    defer { old.done() }
    precondition(old.model.installedOnLaunch && old.model.installedKind == nil)
    // It waits while the Setup Guide is on screen or an answer plays, then shows once.
    var blocked = false, shown: [AfterUpdateFocus] = [], watching = false
    let p = UpdateCompletePresenter(pending: .quiet)
    // The menu bar icon refreshes before the app connects it: nothing shows yet.
    p.showIfFree()
    precondition(p.pending == .quiet && p.shown == nil)
    p.connect(blocked: { blocked }, present: { shown.append($0) }, watchWindows: { watching = $0 })
    blocked = true
    p.showIfFree()
    precondition(shown.isEmpty && watching && p.pending == .quiet)
    blocked = false
    p.showIfFree(); p.showIfFree()
    precondition(shown == [.quiet] && !watching && p.shown == .quiet && p.pending == nil)
    // Seen some other way first (the menu row or About): never shown.
    let q = UpdateCompletePresenter(pending: .activate)
    var never = 0
    q.connect(blocked: { false }, present: { _ in never += 1 }, watchWindows: { _ in })
    q.cancel()
    q.showIfFree()
    precondition(never == 0)
    // "Show this after updates": on by default and written only when changed; Settings and the
    // window share it.
    precondition(r.store.showAfterUpdate && r.defaults.object(forKey: UpdateStore.showAfterKey) == nil)
    r.model.showAfterUpdates = false
    precondition(!r.store.showAfterUpdate)
    r.relaunch()
    precondition(!r.model.showAfterUpdates)
    // Plain copy.
    for line in [UpdateCompleteCopy.title("1.0.1"), UpdateCompleteCopy.support, UpdateCompleteCopy.thanks, UpdateCompleteCopy.showAfter,
                 UpdateCompleteCopy.showAfterSetting, UpdateCompleteCopy.coffee, UpdateCompleteCopy.star] {
        precondition(!line.contains("—") && !line.contains("–") && !line.contains("!"), line)
    }
    print("PASS Update complete: active after a click, quiet otherwise, nothing when off; waits for the Setup Guide and answers, shows once; the setting is shared and on by default")
}

/// build.sh bundles the notes up to the running version; check-bundle.sh allows exactly those.
func bundledNotesTests() throws {
    guard let path = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_APP"] else { print("SKIP bundled notes: no app"); return }
    let manager = FileManager.default
    let app = URL(fileURLWithPath: path)
    let bundled = app.appendingPathComponent("Contents/Resources/ReleaseNotes", isDirectory: true)
    let names = try manager.contentsOfDirectory(atPath: bundled.path).sorted()
    precondition(names == ["1.0.0.txt", "1.0.1.txt"], "\(names)")
    for name in names {
        let inApp = try Data(contentsOf: bundled.appendingPathComponent(name))
        let inRepo = try Data(contentsOf: URL(fileURLWithPath: "docs/release-notes/" + name))
        precondition(inApp == inRepo, name)
    }
    func check(_ change: (URL) throws -> Void) throws -> Int32 {
        let folder = manager.temporaryDirectory.appendingPathComponent("skydive-voice-bundle-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("Skydive Voice.app")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = [app.path, copy.path]
        try ditto.run(); ditto.waitUntilExit()
        try change(copy)
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "scripts/check-bundle.sh")
        check.arguments = [copy.path]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        try check.run(); check.waitUntilExit()
        return check.terminationStatus
    }
    let untouched = try check { _ in }
    let above = try check { try Data("x\ny\n".utf8).write(to: $0.appendingPathComponent("Contents/Resources/ReleaseNotes/1.0.2.txt")) }
    let other = try check { try Data("x".utf8).write(to: $0.appendingPathComponent("Contents/Resources/ReleaseNotes/README.md")) }
    let stray = try check { try Data("x".utf8).write(to: $0.appendingPathComponent("Contents/Resources/notes.txt")) }
    precondition(untouched == 0 && above != 0 && other != 0 && stray != 0, "bundle check: \(untouched) \(above) \(other) \(stray)")
    print("PASS bundled notes: the app carries docs/release-notes up to its version, and the bundle check allows exactly those")
}
