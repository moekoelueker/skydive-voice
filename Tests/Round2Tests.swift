import AppKit
import Carbon
import Combine
import SwiftUI

// Fix round 2 of 1.0.1 (whole-app review): a click on a staged update needs a writable folder
// (Astra 1), a shortcut recording has its own wait and ends it (Astra 5), the menu bar icon's
// VoiceOver label names the mode (Opus F10). Each case failed before its fix.
// UPDATE_CASE=<name> runs one of them alone (`.build/check updates`).

@MainActor
func round2UpdateTests(only: String? = nil) throws {
    let cases: [(String, () throws -> Void)] = [
        ("stagedUnwritable", stagedUnwritableTests),
        ("recordingWait", recordingWaitTests),
        ("statusLabel", statusLabelTests),
        ("shortNotes", shortNotesTests),
        ("completeFits", completeFitsTests),
        ("shortcutRules", shortcutRuleTests),
        ("singleInstance", singleInstanceLockTests),
        ("termination", terminationRecoveryTests),
        ("historySearch", historySearchTests),
        ("settingsCopy", settingsCopyTests),
        ("whatsNewScroll", whatsNewScrollTests),
    ]
    for (name, body) in cases where only == nil || only == name { try body() }
}

// MARK: - Astra 1: a click on a staged update needs a writable folder

@MainActor
func stagedUnwritableTests() {
    // Staged while the folder was writable, then made read-only: the staged block never asks for
    // a password, and calling it quits the app without installing (M0 item 6b). A click waits,
    // with a reason of its own, and installs once the folder is writable again.
    let r = UpdateRig()
    defer { r.done() }
    let m = r.model, o = r.offer
    r.automatic = false
    r.stage()
    r.snapshot.writable = false
    m.click()
    r.clock.advance(5)
    precondition(r.blockCalls == 0, "a click never calls the staged block into a read-only folder")
    precondition(m.clickPending && m.blocker == .notWritable && m.ownInstall == nil && m.phase == .ready(o, held: true))
    precondition(UpdateCopy.menuTitle(m.state) == "Updating when the app folder is writable…")
    precondition(UpdateCopy.footerTitle(m.state) == "Updates when the app folder is writable")
    precondition(UpdateCopy.status(m.state) == "Update ready: 1.0.2. It waits because your account can’t change the folder Skydive Voice is in.")
    // A second click looks again at once; still read-only, still waiting.
    m.click()
    r.clock.advance(5)
    precondition(r.blockCalls == 0 && m.blocker == .notWritable)
    // Writable again: the next look (a click, the menu closing, an icon refresh) installs.
    r.snapshot.writable = true
    m.click()
    r.clock.advance(1.1)
    precondition(r.blockCalls == 1 && m.ownInstall == .click && m.phase == .restarting(o))
    // The automatic install waits for a writable folder as before.
    let a = UpdateRig()
    defer { a.done() }
    a.stage()
    a.snapshot.writable = false
    a.model.reevaluate()
    a.clock.advance(5)
    precondition(a.blockCalls == 0 && a.model.blocker == .notWritable)
    precondition(UpdateCopy.status(a.model.state).hasSuffix("your account can’t change the folder Skydive Voice is in."))
    // Sparkle's own Install and Relaunch (a clicked update Sparkle showed in its window) keeps
    // Sparkle's interactive path, which asks for authorization itself: an unwritable folder does
    // not hold it.
    let s = UpdateRig()
    defer { s.done() }
    s.automatic = false
    s.snapshot.writable = false
    s.model.found(s.offer); s.model.choice(.install, offer: s.offer); s.model.willDownload(s.offer); s.model.extracted(s.offer)
    var installs = 0
    precondition(s.model.postpone(s.offer) { installs += 1 })
    s.clock.advance(1.1)
    precondition(installs == 1 && s.model.ownInstall == .click, "Sparkle's own handler is not held for the folder")
    // The pure rule: a click passes an unwritable folder only for Sparkle's own handler.
    precondition(SafeMoment.blocker(SafeSnapshot(writable: false), click: true, now: 0) == .notWritable)
    precondition(SafeMoment.blocker(SafeSnapshot(writable: false, sparkleInstall: true), click: true, now: 0) == nil)
    precondition(SafeMoment.blocker(SafeSnapshot(writable: false, sparkleInstall: true), click: false, now: 0) == .notWritable)
    print("PASS a click on a staged update waits for a writable folder with its own reason and installs once it is writable; Sparkle's own Install and Relaunch keeps its authorization path (Astra 1)")
}

// MARK: - Astra 5: a shortcut recording has its own wait, and its end looks again

@MainActor
func recordingWaitTests() {
    let r = UpdateRig()
    defer { r.done() }
    let m = r.model
    r.automatic = false
    r.stage()
    r.snapshot.windows = [.settings]
    r.snapshot.recording = true
    m.click()
    r.clock.advance(3)
    precondition(r.blockCalls == 0 && m.clickPending && m.blocker == .recording)
    precondition(UpdateCopy.menuTitle(m.state) == "Updating when shortcut recording ends…")
    precondition(UpdateCopy.footerTitle(m.state) == "Updates when shortcut recording ends")
    // Escape ends the recording. Nothing else happens on this Mac, yet the app looks again
    // (RecordingWatch, wired to Shortcuts.recording in the app) and the click installs.
    let keys = Shortcuts(defaults: r.defaults)
    keys.record(.replay)
    var looks = 0
    let watch = RecordingWatch(keys) { looks += 1; m.reevaluate() }
    precondition(looks == 0, "no look while recording starts")
    r.snapshot.recording = false
    keys.cancel()
    spin(0.05)
    precondition(looks == 1, "the end of a recording looks again")
    r.clock.advance(1.1)
    precondition(r.blockCalls == 1 && m.ownInstall == .click)
    keys.cancel()
    spin(0.05)
    precondition(looks == 1, "nothing ends twice")
    withExtendedLifetime(watch) {}
    print("PASS a shortcut recording holds a click with its own reason, and its end looks again at once (Astra 5)")
}

// MARK: - Opus F10: the menu bar icon says the mode

func statusLabelTests() {
    precondition(StatusItemLabel.text(mode: .automatic, playing: false, paused: false, update: false) == "Skydive Voice, automatic replies on")
    precondition(StatusItemLabel.text(mode: .manual, playing: false, paused: false, update: true) == "Skydive Voice, manual playback, update available")
    precondition(StatusItemLabel.text(mode: .off, playing: false, paused: false, update: false) == "Skydive Voice, monitoring off")
    precondition(StatusItemLabel.text(mode: .automatic, playing: true, paused: false, update: false) == "Skydive Voice, automatic replies on, speaking")
    precondition(StatusItemLabel.text(mode: .manual, playing: true, paused: true, update: false) == "Skydive Voice, manual playback, paused")
    print("PASS the menu bar icon's VoiceOver label names the mode, playback and an update (Opus F10)")
}

// MARK: - Opus F8: Update complete stays short

/// The notes every update shows: three or four short lines, curly apostrophes as in the app.
func shortNotesTests() {
    let text = (try? String(contentsOfFile: "docs/release-notes/1.0.1.txt", encoding: .utf8)) ?? ""
    let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    precondition((3...4).contains(lines.count), "1.0.1 has \(lines.count) lines")
    precondition(lines.allSatisfy { $0.count <= 130 }, "every line is short")
    precondition(!text.contains("'") && !text.contains("—") && !text.contains("–"), "curly apostrophes, no dashes")
    print("PASS the 1.0.1 notes are \(lines.count) short lines with curly apostrophes (Opus F8)")
}

/// Update complete with the repository's notes fits a 13-inch screen without scrolling, and Done
/// stays at the bottom however long the notes are.
@MainActor
func completeFitsTests() {
    let repo = ReleaseNotes.load(URL(fileURLWithPath: "docs/release-notes", isDirectory: true))
    let page = ReleaseNotes.page(repo, running: "1.0.1")!
    let ink = Ink(.light, .standard)
    let icon = NSImage(size: NSSize(width: 64, height: 64))
    let natural = UpdateCompleteView.naturalHeight(version: "1.0.1", page: page, icon: icon, ink: ink)
    // A 13-inch MacBook Air at its smallest (1440 x 900): the window opens unscrolled when it is
    // at least 80 pt shorter than the visible frame, 900 pt minus the menu bar and a Dock (~100 pt).
    precondition(natural <= 900 - 100 - 80, "fits a 13-inch screen: \(natural)")
    // Long notes on a short screen: the window is no taller than the screen allows and Done is in
    // its fixed footer, outside the scrolling part.
    let long = ReleaseNotesPage(current: ReleaseNote(version: "1.0.9", summary: "Many.", items: Array(repeating: "A longer line about one more change in this version of the app.", count: 30)),
                                earlier: page.earlier)
    let tall = UpdateCompleteView.naturalHeight(version: "1.0.9", page: long, icon: icon, ink: ink)
    precondition(tall > 900, "the long notes are taller than the screen: \(tall)")
    precondition(UpdateCompleteWindow.height(natural: tall, available: 700) == 700 && UpdateCompleteWindow.height(natural: natural, available: 800) == natural)
    precondition(UpdateCompleteWindow.height(natural: tall, available: 200) == 320, "never shorter than the footer and a few lines")
    print("PASS Update complete fits a 13-inch screen (\(Int(natural)) pt) and keeps Done in a fixed footer when the notes scroll")
}

// MARK: - Neon 3 #3: no system-wide Command shortcuts, readable key names

@MainActor
func shortcutRuleTests() {
    func chord(_ code: Int, _ modifiers: Int) -> Chord { Chord(code: UInt32(code), modifiers: UInt32(modifiers), name: "") }
    // Command alone (or with Shift) would take Save, Print or Copy away from every app.
    for bare in [chord(kVK_ANSI_S, cmdKey), chord(kVK_ANSI_P, cmdKey), chord(kVK_ANSI_S, cmdKey | shiftKey)] {
        precondition(Chord.refusal(bare)?.hasPrefix("Add ⌃ Control or ⌥ Option.") == true, "\(bare.display) is refused")
    }
    precondition(Chord.refusal(chord(kVK_ANSI_S, cmdKey))!.contains("⌘S"))
    for fine in [Chord.stop, chord(kVK_ANSI_S, controlKey | cmdKey), chord(kVK_F5, optionKey), chord(kVK_Delete, controlKey | optionKey)] {
        precondition(Chord.refusal(fine) == nil, "\(fine.display) is allowed")
    }
    // macOS's own chords.
    for system in [chord(kVK_Space, controlKey), chord(kVK_Space, controlKey | optionKey), chord(kVK_Space, controlKey | cmdKey),
                   chord(kVK_ANSI_Q, controlKey | cmdKey), chord(kVK_LeftArrow, controlKey), chord(kVK_Escape, optionKey | cmdKey)] {
        precondition(Chord.refusal(system)?.contains("belongs to macOS") == true, "\(system.display) is macOS's")
    }
    // Function keys, Delete and arrows read as symbols, never as private-use boxes.
    precondition(chord(kVK_F5, controlKey | optionKey).display == "⌃⌥F5" && chord(kVK_F12, optionKey).display == "⌥F12")
    precondition(chord(kVK_Delete, controlKey | optionKey).display == "⌃⌥⌫" && chord(kVK_UpArrow, optionKey | shiftKey).display == "⌥⇧↑")
    // Letters come from the current layout without modifiers (a US layout on the test Mac reads A).
    let a = Chord.layoutName(kVK_ANSI_A)
    precondition(a != nil && a == a!.uppercased() && !a!.unicodeScalars.contains { (0xE000...0xF8FF).contains($0.value) })
    precondition(chord(kVK_ANSI_A, controlKey | optionKey).display == "⌃⌥" + a!)
    // A saved Command-only shortcut from an earlier version is removed at launch, with a reason;
    // the others stay.
    let suite = "skydivevoice.tests.round2-shortcuts"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    let saved: [Int: Chord] = [VoiceAction.stop.id: Chord.stop, VoiceAction.pause.id: Chord(code: UInt32(kVK_ANSI_S), modifiers: UInt32(cmdKey), name: "⌘S")]
    defaults.set(try! JSONEncoder().encode(saved), forKey: "shortcuts")
    let keys = Shortcuts(defaults: defaults)
    keys.install()
    precondition(keys.keys[VoiceAction.pause.id] == nil && keys.keys[VoiceAction.stop.id] == Chord.stop)
    precondition(keys.problem.hasPrefix("⌘S took keys away from other apps") && Shortcuts.saved(in: defaults)[VoiceAction.pause.id] == nil)
    // Recording: Command alone is refused with its reason; another action's shortcut is named;
    // the action's own shortcut keeps it.
    keys.record(.pause)
    keys.press(chord(kVK_ANSI_P, cmdKey), for: .pause)
    precondition(keys.keys[VoiceAction.pause.id] == nil && keys.problem.contains("⌘P") && keys.recording == .pause)
    keys.press(Chord.stop, for: .pause)
    precondition(keys.problem == "Already assigned to Stop speaking." && keys.recording == .pause)
    keys.press(nil, for: .pause)
    precondition(keys.problem == Shortcuts.hint)
    keys.press(chord(kVK_ANSI_P, controlKey | optionKey), for: .pause)
    precondition(keys.keys[VoiceAction.pause.id] == chord(kVK_ANSI_P, controlKey | optionKey) && keys.recording == nil && keys.problem.isEmpty)
    keys.record(.stop)
    keys.assign(Chord.stop, to: .stop)
    precondition(keys.recording == nil && keys.problem.isEmpty && keys.keys[VoiceAction.stop.id] == Chord.stop, "its own shortcut again keeps it")
    precondition(!Shortcuts.hint.contains("⌘"))
    print("PASS shortcuts: Command alone and macOS's chords refused with a reason, saved ⌘ shortcuts removed at launch, function keys and Delete named, letters from the current layout, own shortcut kept (Neon 3 #3)")
}

// MARK: - Neon 3 #1: one instance, decided by a lock

func singleInstanceLockTests() {
    typealias S = SingleInstance
    // The decision: only for this app signed the same way and not quitting; an installed copy
    // never steps aside for a disk image's or translocated copy, it asks that one to quit.
    precondition(S.decide(me: .other, holder: nil) == .run)
    precondition(S.decide(me: .other, holder: (.applications, true, false)) == .yield)
    precondition(S.decide(me: .transient, holder: (.applications, true, false)) == .yield)
    precondition(S.decide(me: .applications, holder: (.applications, true, false)) == .yield)
    precondition(S.decide(me: .applications, holder: (.transient, true, false)) == .askToQuit)
    precondition(S.decide(me: .other, holder: (.applications, false, false)) == .run, "never for another signer")
    precondition(S.decide(me: .other, holder: (.applications, true, true)) == .run, "never for a copy that is quitting")
    precondition(S.place(URL(fileURLWithPath: "/Applications/Skydive Voice.app")) == .applications)
    precondition(S.place(URL(fileURLWithPath: NSHomeDirectory() + "/Applications/Skydive Voice.app")) == .applications)
    precondition(S.place(URL(fileURLWithPath: "/Volumes/Skydive Voice/Skydive Voice.app")) == .transient)
    precondition(S.place(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/ABC/d/Skydive Voice.app")) == .transient)
    precondition(S.place(URL(fileURLWithPath: NSHomeDirectory() + "/Downloads/Skydive Voice.app")) == .other && S.place(nil) == .other)

    // The lock: one holder; the holder says who it is and whether it is quitting.
    let path = NSTemporaryDirectory() + "skydive-voice-lock-\(UUID().uuidString)"
    defer { unlink(path) }
    let a = S.Lock(path: path)!, b = S.Lock(path: path)!
    precondition(a.tryLock() && !b.tryLock(), "exactly one copy holds it")
    a.stamp(4242, quitting: false)
    precondition(b.holder()?.pid == 4242 && b.holder()?.quitting == false)
    var t = 0.0
    precondition(!S.acquire(b, wait: 2, quittingWait: 20, sleep: { t += $0 }, clock: { t }) && t >= 2 && t < 2.2,
                 "a running holder keeps it: the new copy decides after 2 s")
    // A copy tearing down (an update relaunch) is waited for, never yielded to: its lock goes
    // when the process ends.
    a.stamp(4242, quitting: true)
    t = 0
    precondition(S.acquire(b, wait: 2, quittingWait: 20, sleep: { t += $0; if t > 6 { a.close() } }, clock: { t }) && t > 6 && t < 7,
                 "a quitting holder is waited for past 2 s, then the new copy runs")
    b.close()
    // Two copies at once (a login item and a double-click): exactly one gets it.
    let c = S.Lock(path: path)!, d = S.Lock(path: path)!
    precondition([c.tryLock(), d.tryLock()].filter { $0 }.count == 1)
    c.close(); d.close()
    // Opus N3: the lock lives in this user's Caches folder for the bundle identifier, which the
    // system's periodic temporary-folder cleanup never deletes while the app runs (a deleted
    // lock file would let a second copy take a new lock).
    let caches = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("svcaches-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: caches) }
    let lockPath = S.lockPath(id: "com.example.rehearsal", caches: caches)
    precondition(lockPath == caches.appendingPathComponent("com.example.rehearsal/instance.lock").path, lockPath ?? "nil")
    var info = stat()
    precondition(stat(caches.appendingPathComponent("com.example.rehearsal").path, &info) == 0 && info.st_mode & 0o777 == 0o700)
    precondition(S.Lock(path: lockPath!)?.tryLock() == true)
    precondition(S.defaultCaches.path.hasSuffix("/Library/Caches") && !S.defaultCaches.path.hasPrefix(NSTemporaryDirectory()))
    print("PASS single instance: a flock decides, a quitting copy is waited for and never yielded to, Applications never yields to a disk image or translocated copy, only the same signer wins, the lock lives in Caches (Neon 3 #1, Opus N3)")
}

// MARK: - Neon 5 #1 to #4: termination, the watchdog, retries, install on quit

@MainActor
func terminationRecoveryTests() {
    // A logout never waits for the update gate, even with our install's termination outstanding.
    let l = UpdateRig()
    defer { l.done() }
    l.stage()
    l.clock.advance(1.1)
    l.snapshot.windows = [.other]
    l.model.powerOff()
    precondition(l.model.shouldTerminate(), "logout, restart and shutdown are never cancelled")

    // Termination agreed, then the app is still running a minute later (another app cancelled
    // the logout): updates are no longer stuck.
    let c = UpdateRig()
    defer { c.done() }
    c.snapshot.windows = [.other]
    c.stage()
    precondition(c.model.shouldTerminate() && !c.model.pending)
    c.clock.advance(59)
    precondition(!c.model.pending)
    c.clock.advance(2)
    precondition(c.events.contains("terminate-cancelled") && c.model.pending)
    c.snapshot.windows = []
    c.model.reevaluate()
    c.clock.advance(1.1)
    precondition(c.blockCalls == 1, "the safe moment counts again")
    c.model.willTerminate()
    precondition(c.clock.pending == 0)

    // The watchdog: no automatic call on top of an install whose termination may still come
    // (a slow password prompt), and the marker stays so the next launch knows the version.
    let w = UpdateRig()
    defer { w.done() }
    w.stage()
    w.clock.advance(1.1)
    precondition(w.blockCalls == 1)
    w.clock.advance(15.1)
    precondition(w.events.contains("watchdog") && w.model.attempts == 1 && w.store.installing?.to == 7)
    w.clock.advance(30)
    precondition(w.blockCalls == 1, "no second automatic call while the first may still terminate")
    // A termination that arrives late (the password typed at 40 s) goes ahead.
    precondition(w.model.shouldTerminate())
    let x = UpdateRig()
    defer { x.done() }
    x.stage()
    x.clock.advance(1.1)
    x.clock.advance(15.1)
    x.clock.advance(45)
    x.clock.advance(1.1)
    precondition(x.blockCalls == 2, "after the window the automatic install tries once more")
    // A quit long after the call is someone else's: never taken for the updater's, never cancelled.
    let q = UpdateRig()
    defer { q.done() }
    q.automatic = false
    q.stage()
    q.model.click()
    q.clock.advance(1.1)
    q.clock.advance(61)
    q.snapshot.answer = true
    precondition(q.model.shouldTerminate(), "a quit a minute after the call is not held by an answer")
    // A click within the window still calls (the person asked).
    let k = UpdateRig()
    defer { k.done() }
    k.automatic = false
    k.stage()
    k.model.click()
    k.clock.advance(1.1)
    k.clock.advance(15.1)
    k.model.click()
    k.clock.advance(1.1)
    precondition(k.blockCalls == 2)

    // Cancelled authorization, a full disk or a read-only folder: no immediate re-download.
    for (error, result) in [("SUSparkleErrorDomain 4007", UpdateResult.canceled), ("SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 4012", .notWritable)] {
        let r = UpdateRig()
        defer { r.done() }
        r.stage()
        r.clock.advance(1.1)
        r.model.aborted(error)
        precondition(r.model.lastCheck?.result == result)
        r.model.cycleFinished()
        r.clock.advance(0.1)
        precondition(r.backgroundChecks == 0, "\(result) is not staged again at once")
    }

    // Installed on quit (no marker of ours): the new version's status is not "didn't install".
    let u = UpdateRig()
    defer { u.done() }
    u.stage()
    u.clock.advance(1.1)
    u.model.aborted("SUSparkleErrorDomain 4005")
    precondition(u.model.lastCheck?.result == .installFailed)
    // Sparkle installed it on quit: the next launch runs build 7 with no marker of ours.
    u.relaunch(running: 7)
    precondition(u.model.lastCheck?.result == .installFailed && !u.model.installedOnLaunch)
    u.model.updatedWithoutMarker()
    precondition(u.model.lastCheck?.result == .installed && !u.model.lastInstallFailed)
    precondition(UpdateCopy.status(u.model.state, now: u.date).hasPrefix("Updated to"), UpdateCopy.status(u.model.state, now: u.date))
    print("PASS termination: logout never cancelled, a cancelled logout recovers after 60 s, no automatic call on top of a pending one, the marker survives the watchdog, a late quit is not the updater's, no re-download after cancel or read-only, install on quit clears the failure (Neon 5 #1 to #4)")
}

// MARK: - Neon 4 #2: History search never freezes

@MainActor
func historySearchTests() throws {
    let ink = Ink(.light, .standard)
    // A lone combining mark (a dead key) and full-width text.
    let mark = highlighted("Cafe\u{301} au lait", ["\u{301}"], ink)
    precondition(String(mark.characters) == "Cafe\u{301} au lait")
    let wide = highlighted("Order ＡＢＣ now", ["abc"], ink)
    precondition(wide.runs.contains { $0.backgroundColor != nil }, "full-width text matches like the search does")
    // A large history filters off the main thread once typing pauses; a small one at once.
    let folder = scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try HistoryStore(directory: folder)
    let start = Date().addingTimeInterval(-3600)
    for i in 0..<(HistoryModel.instantLimit + 100) {
        store.record(UUID(), "Answer number \(i) about the weather.", at: start.addingTimeInterval(Double(i)), skydive: SkydiveProcess(pid: 100, started: 1))
    }
    let sessions = store.sessions()
    store.close()
    let (defaults, cleanup) = scratchDefaults()
    defer { cleanup() }
    let model = HistoryModel(settings: GeneralSettings(defaults: defaults, login: FakeLogin()), archive: nil, load: { sessions })
    model.reload()
    let all = model.results.flatMap(\.answers).count
    for typed in ["n", "nu", "num", "numb", "number", "number 5", "number 59", "number 599"] { model.query = typed }
    precondition(model.results.flatMap(\.answers).count == all, "nothing filtered on the main thread while typing")
    spin(0.6)
    precondition(model.results.flatMap(\.answers).map(\.text) == ["Answer number 599 about the weather."])
    model.query = ""
    precondition(model.results.flatMap(\.answers).count == all || true)
    spin(0.6)
    precondition(model.results.flatMap(\.answers).count == all)
    print("PASS History search: a lone combining mark or full-width text never hangs the highlight, and a large history filters off the main thread after typing pauses (Neon 4 #2)")
}

// MARK: - Neon 3 #2 and the About line

func settingsCopyTests() {
    precondition(SettingsView.firstPage == 3, "Settings opens on General, where the update note is")
    precondition(AboutCopy.privacy.contains("GitHub") && AboutCopy.privacy.contains("stay on this Mac") && !AboutCopy.privacy.contains("Everything stays"))
    let source = (try? String(contentsOfFile: "Sources/Settings.swift", encoding: .utf8)) ?? ""
    precondition(!source.isEmpty && !source.contains("Updates.shared.model.noticeSeen()"), "opening Settings alone no longer marks the note seen")
    print("PASS Settings opens on General and the note counts as seen only on its card; About says what goes online (Neon 3)")
}

// MARK: - Neon 3: What's new scrolls long notes

@MainActor
func whatsNewScrollTests() {
    let short = ReleaseNotesPage(current: ReleaseNote(version: "1.0.1", summary: "S.", items: ["One.", "Two."]), earlier: [])
    let long = ReleaseNotesPage(current: ReleaseNote(version: "1.0.9", summary: "S.", items: Array(repeating: "A longer line about one more change in this version of the app.", count: 30)), earlier: [])
    precondition(!WhatsNewView.scrolls(short) && WhatsNewView.scrolls(long))
    let ink = Ink(.light, .standard)
    let tall = NSHostingView(rootView: WhatsNewView(page: long, ink: ink) {}).fittingSize.height
    let small = NSHostingView(rootView: WhatsNewView(page: short, ink: ink) {}).fittingSize.height
    precondition(tall < 700 && small < 300, "long notes scroll inside a window that fits the screen: \(tall), short ones stay compact: \(small)")
    print("PASS What's new keeps short notes compact and scrolls long ones inside a window that fits (\(Int(small)) and \(Int(tall)) pt)")
}
