import AppKit
import Foundation

// Fix round 3: the last findings of the round 2 verification (Opus N1 to N4, Astra, Neon A1, A2).

@MainActor
func round3Tests() throws {
    staleOverlayAtStartTests()
    try seekApprovalTests()
    sharedDeletionTests()
    callAttributionTests()
    freshUnmarkedTests()
    signatureRetryTests()
    streamedBaselineTests()
    existingWindowsTests()
}

/// Opus N1, Neon A1: live mode arms "fresh" (no silent baseline, so the answer on screen is
/// spoken) only when a probe really saw the overlay absent first. Monitoring that starts with
/// the overlay already on screen (a manual start, an unlock, a relaunch) keeps the baseline.
@MainActor
func staleOverlayAtStartTests() {
    // The overlay is already on screen when the watch starts.
    do {
        let rig = Rig()
        defer {rig.done()}
        var armedFresh:[Bool] = []
        let start = rig.always.host.start
        rig.always.host.start = { [unowned rig] in armedFresh.append(rig.always.overlayNew);start($0)}
        rig.overlay = true
        rig.launch()
        rig.defaults.set(true,forKey:SetupState.completedKey)
        rig.always.defaultsChanged()
        precondition(rig.host.log == ["watch"] && rig.always.isWatching)
        rig.always.probeTick()
        precondition(rig.always.scanning,"the probe hands over to the capture path")
        precondition(rig.always.overlayVerified())
        precondition(armedFresh == [false],"an overlay already up keeps the silent baseline, got \(armedFresh)")
        // The async probe monitoringChanged scheduled runs too; nothing changes.
        spin(0.05)
        precondition(armedFresh == [false] && !rig.always.overlayNew)
    }
    // A probe saw it absent, then it appears: fresh.
    do {
        let rig = Rig()
        defer {rig.done()}
        var armedFresh:[Bool] = []
        let start = rig.always.host.start
        rig.always.host.start = { [unowned rig] in armedFresh.append(rig.always.overlayNew);start($0)}
        rig.launch()
        rig.defaults.set(true,forKey:SetupState.completedKey)
        rig.always.defaultsChanged()
        rig.always.probeTick()
        precondition(!rig.always.scanning,"absent: still in standby")
        rig.overlay = true
        rig.always.probeTick()
        precondition(rig.always.overlayVerified() && armedFresh == [true],"a verified absence first, got \(armedFresh)")
    }
    // Absence seen, then monitoring restarts (unlock): the absence does not carry over.
    do {
        let rig = Rig()
        defer {rig.done()}
        var armedFresh:[Bool] = []
        let start = rig.always.host.start
        rig.always.host.start = { [unowned rig] in armedFresh.append(rig.always.overlayNew);start($0)}
        rig.launch()
        rig.defaults.set(true,forKey:SetupState.completedKey)
        rig.always.defaultsChanged()
        rig.always.probeTick()
        // Round 4: the overlay is already back when the new watch starts (restored after the
        // unlock). A watch that starts with it absent has seen its own absence (Round4Tests).
        rig.overlay = true
        rig.always.monitoringChanged(true,watching:true)
        rig.always.probeTick()
        precondition(rig.always.overlayVerified() && armedFresh == [false],"a new watch needs its own absence, got \(armedFresh)")
    }
    print("PASS live mode arms fresh only after a probe saw the overlay absent; an overlay already up at the start keeps the baseline (Opus N1, Neon A1)")
}

/// A voice that returns a short quiet tone at once (offline rendering only, never audible).
private final class Tone:VoiceBackend {
    var loaded = true
    func close() {}
    func load() throws {}
    func synthesize(_ text:String) throws -> [Float] {[Float](repeating:0.2,count:2400)}
}

/// Astra (round 2 verification): seeking past the end is not hearing it. A Try it answer paused
/// before its first rendered sample and skipped past its end must not approve the output.
@MainActor
func seekApprovalTests() throws {
    func settle(_ seconds:Double = 0.15) {RunLoop.current.run(until:Date(timeIntervalSinceNow:seconds))}
    let fake = FakeOutputs()
    let player = Player(unit:fake.unit,route:fake.route)
    try player.offline()
    player.verifiesRender = true
    let speech = Speech(player:player,makeWorker:{Tone()},route:fake.route)
    var events:[PlaybackEvent] = []
    speech.events = {events.append($0)}
    func heard(_ id:Int?)->Bool {events.contains {if case let .audible(u) = $0 {return u.id == id};return false}}
    func ended(_ id:Int?)->Bool? {
        for event in events {if case let .ended(u,audible) = event, u.id == id {return audible}}
        return nil
    }
    func speak(_ text:String)->Int? {
        guard let target = fake.route.target(fake.route.defaultDevice(),required:nil) else {return nil}
        return speech.start(text,on:target) {_ in true}
    }
    // Paused before the first rendered sample, then skipped past the end: never heard.
    let silent = speak("Short.")
    settle(0.3)
    precondition(speech.playing && speech.buffered && !heard(silent))
    speech.togglePause()
    speech.skip(30)
    settle(0.2)
    precondition(!speech.playing && !heard(silent) && ended(silent) == false,"a seek past the end approved an unheard output")
    // Not paused, nothing rendered, skipped past the end: still not heard.
    let skipped = speak("Short.")
    settle(0.3)
    speech.skip(30)
    settle(0.2)
    precondition(!heard(skipped) && ended(skipped) == false,"a seek past the end is not hearing it")
    // Verified render progress, then a skip past the end: heard (the render proved it).
    let played = speak("Short.")
    settle(0.3)
    _ = try player.render(1)
    speech.togglePause()
    speech.skip(30)
    settle(0.2)
    precondition(heard(played),"render progress proves it was heard")
    // Rendering while it plays: heard (offline rendering delivers no played-back callback, so
    // natural completion itself is covered by the same `rendered` read on real hardware).
    let whole = speak("Short.")
    settle(0.3)
    _ = try player.render(2)
    settle(0.2)
    precondition(heard(whole),"rendered: heard")
    speech.stop(unload:true)
    print("PASS only rendered audio counts as heard: a seek past the end of an unrendered answer never approves the output (Astra)")
}

/// Astra (round 2 verification): Try it plays a found answer with no History identity, and
/// monitoring then attaches its saved record to that playback. Deleting that record, alone or
/// with Clear all, must stop it; deleting another record must not.
@MainActor
func sharedDeletionTests() {
    for clearAll in [false,true] {
        let rig = Rig()
        defer {rig.done()}
        rig.launch()
        rig.defaults.set(true,forKey:SetupState.completedKey)
        rig.always.defaultsChanged()
        var forgotten:[(Set<Double>?,Bool)] = []
        rig.always.host.forgotten = {forgotten.append(($0,$1))}
        let text = "Seven times eight is fifty six."
        // Try it finds and plays the answer (no record yet).
        rig.always.tryItFound(text)
        let ticket = 41
        let started = rig.always.speakShared(text,record:nil,from:.tryIt) {
            rig.always.playback(.queued(Utterance(id:ticket,text:text,uuid:nil,automatic:true)))
            return ticket
        }
        precondition(started?.ticket == ticket && !started!.heard)
        // Monitoring reads and saves the same note: its record joins that playback.
        let record = rig.always.record(text,topic:nil,recentTime:90)!
        precondition(rig.always.nowPlaying == record,"the saved record follows Try it's playback")
        // An unrelated answer deleted: nothing stops.
        let other = rig.always.record("Something else entirely.",topic:nil,recentTime:91)!
        if !clearAll {
            rig.always.forget(other)
            precondition(forgotten.count == 1 && !forgotten[0].1,"another answer's deletion stops nothing")
            forgotten = []
        }
        if clearAll {rig.always.clearHistory()} else {rig.always.forget(record)}
        precondition(forgotten.count == 1 && forgotten[0].1,"deleting the shared answer stops its playback (clear all: \(clearAll))")
        rig.always.playback(.ended(Utterance(id:ticket,text:text,uuid:nil,automatic:true),audible:false))
        precondition(rig.always.nowPlaying == nil)
    }
    print("PASS deleting an answer, alone or with Clear all, stops the Try it playback it shares; another answer's deletion does not (Astra)")
}

/// Astra, Neon A2 (round 2 verification): the call guard pauses only on positive attribution of
/// microphone capture to a listed call app. When no process can be attributed (Core Audio's
/// process objects unreadable, now and in the listeners' snapshot), a running input device and a
/// running browser are not a call: nothing pauses, the check is retried, and Copy diagnostics says
/// call detection is unavailable. "Allow anyway" with two call apps capturing never loops.
@MainActor
func callAttributionTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.settings.approve(rig.output!)
    rig.launch()
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.always.defaultsChanged()
    // Nothing can be attributed: an incomplete snapshot and no fresh read. OBS or dictation has an
    // input running and a browser is open; neither is a call.
    rig.always.micSnapshot = {InputActivity.Snapshot(entries:[],complete:false)}
    var reads = 0
    rig.always.micReadNow = {reads += 1;return nil}
    precondition(rig.always.automaticAllowed() && rig.always.micBlocker == nil,"unknown attribution never pauses")
    precondition(rig.always.callDetection == "unavailable","diagnostics say so, got \(rig.always.callDetection)")
    var d = Diagnostics()
    d.callDetection = rig.always.callDetection
    precondition(d.text.contains("call detection: unavailable"))
    // Retried: the next check reads again, and a positive read pauses.
    let before = reads
    precondition(rig.always.automaticAllowed() && reads > before,"each check reads again")
    rig.always.micReadNow = {[InputActivity.Entry(object:3,pid:999_981,bundle:"us.zoom.xos",capturing:true)]}
    precondition(!rig.always.automaticAllowed() && rig.always.micBlocker == "Zoom" && rig.always.callDetection == "on")
    // Readable again and clear: back to on.
    rig.always.micReadNow = {[]}
    precondition(rig.always.automaticAllowed() && rig.always.callDetection == "on")
    // The guard switched off: off.
    rig.settings.pauseForMic = false
    precondition(rig.always.callDetection == "off")
    rig.settings.pauseForMic = true

    // Two call apps capturing at once: one click each, and both stay allowed (no loop).
    let safari = InputActivity.Entry(object:4,pid:999_982,bundle:"com.apple.Safari",capturing:true)
    let chrome = InputActivity.Entry(object:5,pid:999_983,bundle:"com.google.Chrome",capturing:true)
    var mic = [safari,chrome]
    rig.always.micEntries = {mic}
    precondition(!rig.always.automaticAllowed())
    var clicks = 0
    while !rig.always.automaticAllowed() && clicks < 5 {
        clicks += 1
        rig.always.allowMicAnyway(shown:rig.always.micBlocker!)
    }
    precondition(clicks == 2 && rig.always.automaticAllowed(),"each call process allowed once, got \(clicks) clicks")
    precondition(rig.always.automaticAllowed() && rig.always.automaticAllowed(),"stays allowed")
    // A new call process still pauses; the allowances survive a relaunch.
    mic.append(InputActivity.Entry(object:6,pid:999_984,bundle:"us.zoom.xos",capturing:true))
    precondition(!rig.always.automaticAllowed() && rig.always.micBlocker == "Zoom")
    mic.removeLast()
    let again = AlwaysOn(settings:rig.settings,archive:rig.archive)
    again.watcher.find = {rig.running}
    again.locked = {false}
    again.output = {rig.output}
    again.micEntries = {mic}
    again.install()
    precondition(again.automaticAllowed(),"both allowances kept across a relaunch")
    again.watcher.stop()
    // A value saved by a build that kept one process still reads.
    rig.defaults.set(try! JSONEncoder().encode(SkydiveProcess(pid:999_982,started:0)),forKey:AlwaysOn.micOverrideKey)
    let legacy = AlwaysOn(settings:rig.settings,archive:rig.archive)
    legacy.watcher.find = {rig.running}
    legacy.locked = {false}
    legacy.output = {rig.output}
    legacy.micEntries = {[safari]}
    legacy.install()
    precondition(legacy.automaticAllowed(),"a single saved process still counts")
    legacy.watcher.stop()
    print("PASS the call guard pauses only on a call app it can name; unknown attribution never pauses, is retried and shows as unavailable; Allow anyway covers two call apps without looping (Astra, Neon A2)")
}

/// Astra (round 2 verification): a fresh arm (the overlay newly appeared) treats everything on
/// it as new, unmarked answers included. Two unmarked answers in a row from the first frame show
/// the one-time pill after the second, not the third.
@MainActor
func freshUnmarkedTests() {
    var gate = ReplyGate()
    gate.arm()
    _ = gate.read(Frame(ids:[1]),at:0)
    _ = gate.read(Frame(ids:[1]),at:0.2)
    gate.armFresh(at:1)
    let log = NoteLog()
    var warnings = 0
    func show(_ text:String,at t:Double) {
        var frame = Frame(ids:[1])
        frame.regionCount = 1
        frame.unmarked = [text]
        for step in 0..<2 {
            _ = gate.read(frame,at:t + Double(step) * 0.2)
            for reason in gate.skipped where log.skipped(reason) {warnings += 1}
        }
    }
    show("The first unmarked answer.",at:1)
    precondition(log.unmarkedRun == 1,"the first unmarked answer on a fresh overlay counts, got \(log.unmarkedRun)")
    show("The second unmarked answer.",at:2)
    precondition(log.unmarkedRun == 2 && warnings == 1,"the one-time pill after two, got \(log.unmarkedRun) \(warnings)")
    show("The third unmarked answer.",at:3)
    precondition(warnings == 1,"only once")
    // A plain arm keeps them as the silent baseline: the answer already on screen does not count.
    var quiet = ReplyGate()
    quiet.arm()
    var frame = Frame(ids:[1])
    frame.unmarked = ["Already there."]
    _ = quiet.read(frame,at:0)
    _ = quiet.read(frame,at:0.2)
    precondition(quiet.skipped.isEmpty)
    print("PASS a fresh overlay counts its first unmarked answer: the one-time pill shows after two in a row (Astra)")
}

/// Astra (round 2 verification): a Skydive copy outside the known paths is found by its code
/// signature. A failed check (a transient Security framework error at launch) must not stick for
/// the whole process lifetime: only successes are kept, failures are checked again, spaced out. A process with no launch date is never cached (a reused pid).
func signatureRetryTests() {
    let saved = Identity.signatureCheck
    let savedClock = Identity.clock
    defer {Identity.signatureCheck = saved;Identity.clock = savedClock}
    var calls = 0, answer = false, t = 1000.0
    Identity.signatureCheck = {_ in calls += 1;return answer}
    Identity.clock = {t}
    let launched = Date(timeIntervalSince1970:1_800_000_000)
    precondition(!Identity.verified(pid:70_001,launched:launched) && calls == 1)
    precondition(!Identity.verified(pid:70_001,launched:launched) && calls == 1,"not checked again at once")
    t += Identity.signatureRetryAfter
    answer = true
    precondition(Identity.verified(pid:70_001,launched:launched) && calls == 2,"a failure is checked again")
    precondition(Identity.verified(pid:70_001,launched:launched) && calls == 2,"a success is kept")
    // A copy that is not Skydive: checked again with growing waits (round 4: never given up for
    // good; Round4Tests.signatureBackoffTests covers the cap and the recovery).
    answer = false
    calls = 0
    for _ in 0..<40 {
        _ = Identity.verified(pid:70_002,launched:launched)
        t += Identity.signatureRetryAfter
    }
    precondition(calls == 6,"2, 4, 8, 16 and 32 s apart within 80 s, got \(calls)")
    // A new launch of that pid starts over.
    precondition(!Identity.verified(pid:70_002,launched:launched.addingTimeInterval(5)) && calls == 7)
    // No launch date: never cached, a reused pid is checked again.
    answer = true
    calls = 0
    precondition(Identity.verified(pid:70_003,launched:nil) && Identity.verified(pid:70_003,launched:nil) && calls == 2)
    print("PASS a failed Skydive signature check is retried with growing waits; only successes stick (Astra)")
}

/// Opus N2: an answer counts as still arriving at the baseline only when a partial note shows in
/// two changed frames in a row. One partial frame (an OCR glitch as the overlay fades in over an
/// old answer) no longer makes the old answer speak.
func streamedBaselineTests() {
    var arriving = Frame(ids:[1])
    arriving.partial = true
    arriving.occupied = true
    arriving.fingerprint = 1
    // Round 4: only distinct partial frames count, so the second one shows more of the answer.
    var more = arriving
    more.fingerprint = 2
    let done = Frame(ids:[1],replies:["Two plus two is four."])
    var once = ReplyGate()
    once.arm()
    _ = once.read(arriving,at:0)
    _ = once.read(done,at:0.2)
    precondition(once.read(done,at:0.4) == nil && once.silenced,"one partial frame: still the silent baseline")
    var twice = ReplyGate()
    twice.arm()
    _ = twice.read(arriving,at:0)
    _ = twice.read(more,at:0.2)
    _ = twice.read(done,at:0.4)
    precondition(twice.read(done,at:0.6) == "Two plus two is four.","two partial frames in a row: spoken")
    // Interrupted by a frame with no partial note: the run starts over.
    var broken = ReplyGate()
    broken.arm()
    _ = broken.read(arriving,at:0)
    var other = Frame(ids:[1])
    other.occupied = true
    _ = broken.read(other,at:0.2)
    _ = broken.read(more,at:0.4)
    _ = broken.read(done,at:0.6)
    precondition(broken.read(done,at:0.8) == nil,"not two in a row")
    print("PASS a streamed first answer needs a partial note in two changed frames in a row (Opus N2)")
}

/// Opus N4: the list of every window Skydive has (on screen or not) is read only when a note's
/// window is missing from the scan, not on every 0.4 s scan.
func existingWindowsTests() {
    var gate = ReplyGate()
    gate.arm()
    precondition(gate.noteWindows.isEmpty)
    let note = Frame(ids:[7],replies:["It is blue."],origins:["It is blue.":[7]])
    _ = gate.read(note,at:0)
    _ = gate.read(note,at:0.2)
    precondition(gate.noteWindows == [7])
    precondition(!OverlaySource.needsExisting(noteWindows:gate.noteWindows,scanned:[7]),"every note window scanned: no extra read")
    precondition(!OverlaySource.needsExisting(noteWindows:[],scanned:[7]))
    precondition(OverlaySource.needsExisting(noteWindows:gate.noteWindows,scanned:[9]),"a note's window missing: read them")
    // The window went away (Skydive recreated its overlay): with the extra read the old note clears.
    var recreated = Frame(ids:[9])
    recreated.existing = OverlaySource.needsExisting(noteWindows:gate.noteWindows,scanned:[9]) ? [9] : nil
    _ = gate.read(recreated,at:0.4)
    _ = gate.read(recreated,at:1.8)
    let again = Frame(ids:[9],replies:["It is blue."],origins:["It is blue.":[9]])
    _ = gate.read(again,at:2.0)
    precondition(gate.read(again,at:2.2) == "It is blue.","the same answer in the new window is new")
    print("PASS Skydive's full window list is read only when a note's window is missing from the scan (Opus N4)")
}
