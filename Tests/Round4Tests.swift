import AppKit
import AVFoundation
import CoreAudio
import Foundation

// Fix round 4: the last findings of the round 3 verification (Astra, Opus low 1 to 3, nits).

@MainActor
func round4Tests() throws {
    distinctPartialFramesTests()
    staleCaptureEntryTests()
    unknownKeepsLiveCallPauseTests()
    signatureBackoffTests()
    absenceAtWatchStartTests()
    teamCacheTests()
    renderClockTests()
}

/// Astra (round 3 verification): the crop cache recognizes identical pixels twice, so a static,
/// partially covered old answer arrives as two identical partial frames. Only distinct partial
/// frames in a row (different crop fingerprints) mean an answer is still arriving.
func distinctPartialFramesTests() {
    func partial(_ print:Int?)->Frame {
        var frame = Frame(ids:[1])
        frame.partial = true
        frame.occupied = true
        frame.fingerprint = print
        return frame
    }
    var done = Frame(ids:[1],replies:["Two plus two is four."])
    done.fingerprint = 99
    // The same partial pixels twice (a static, half covered old answer), then all of it.
    var same = ReplyGate()
    same.arm()
    _ = same.read(partial(1),at:0)
    _ = same.read(partial(1),at:0.2)
    _ = same.read(done,at:0.4)
    precondition(same.read(done,at:0.6) == nil && same.silenced,"identical partial frames: still the silent baseline")
    // Two different partial frames in a row: the answer really streamed in.
    var streamed = ReplyGate()
    streamed.arm()
    _ = streamed.read(partial(1),at:0)
    _ = streamed.read(partial(2),at:0.2)
    _ = streamed.read(done,at:0.4)
    precondition(streamed.read(done,at:0.6) == "Two plus two is four.","two distinct partial frames: spoken")
    // A repeat in the middle neither counts nor breaks the run.
    var paused = ReplyGate()
    paused.arm()
    _ = paused.read(partial(1),at:0)
    _ = paused.read(partial(1),at:0.2)
    _ = paused.read(partial(2),at:0.4)
    _ = paused.read(done,at:0.6)
    precondition(paused.read(done,at:0.8) == "Two plus two is four.","a stalled stream that moves on still counts")
    // No fingerprint (the crops could not be hashed) proves nothing.
    var unknown = ReplyGate()
    unknown.arm()
    _ = unknown.read(partial(nil),at:0)
    _ = unknown.read(partial(nil),at:0.2)
    _ = unknown.read(done,at:0.4)
    precondition(unknown.read(done,at:0.6) == nil,"frames without a fingerprint do not count")
    print("PASS a streamed first answer needs two distinct partial frames; identical partial crops of an old answer stay silent (Astra)")
}

/// Astra (round 3 verification): a process whose input state can no longer be read must not keep
/// its last "capturing" entry. The entry leaves the snapshot (incomplete now), and the verdict
/// reads every process again before it trusts an incomplete snapshot; if that read fails too the
/// answer is unknown, never a stale call.
@MainActor
func staleCaptureEntryTests() {
    func settle(_ input:InputActivity) {input.flush();spin(0.05);input.flush()}
    let fake = FakeProcesses()
    fake.bundleID = "us.zoom.xos"
    fake.objects = [20]
    fake.process(20,pid:9020,capturing:true)
    let input = InputActivity(api:fake.api,retryDelays:[60])
    input.start()
    settle(input)
    precondition(input.state?.complete == true && input.state?.entries.first?.capturing == true)
    // The call ends, but the read of its input state fails.
    fake.captureUnreadable(20)
    fake.inputChanged(20)
    settle(input)
    guard let state = input.state else {preconditionFailure("still installed")}
    precondition(!state.complete,"an unreadable process makes the snapshot incomplete")
    precondition(!state.entries.contains {$0.object == 20 && $0.capturing},"the old capturing entry is gone, got \(state.entries)")
    input.stop()
    settle(input)

    // The verdict: an incomplete snapshot is checked against a fresh read first.
    let zoom = InputActivity.Entry(object:20,pid:9020,bundle:"us.zoom.xos",capturing:true)
    let identity:(pid_t)->SkydiveProcess = {SkydiveProcess(pid:$0,started:1)}
    let stale = InputActivity.Snapshot(entries:[zoom],complete:false)
    precondition(MicGuard.verdict(snapshot:stale,readNow:{[]},identity:identity) == .clear,"a fresh read wins over an incomplete snapshot")
    if case .call = MicGuard.verdict(snapshot:stale,readNow:{[zoom]},identity:identity) {} else {preconditionFailure("a fresh read still names the call")}
    if case .call = MicGuard.verdict(snapshot:stale,readNow:{nil},identity:identity) {} else {
        preconditionFailure("an entry that was read still counts when nothing else can be")
    }
    let empty = InputActivity.Snapshot(entries:[],complete:false)
    precondition(MicGuard.verdict(snapshot:empty,readNow:{nil},identity:identity) == .unknown,"nothing readable: unknown")
    print("PASS an unreadable input state drops the process's old capturing entry; an incomplete snapshot is read again before it counts (Astra)")
}

/// Opus low 2 (round 3 verification): while a call pauses automatic speech and that same call
/// process is still running, a check that can attribute nothing (.unknown) keeps the pause rather
/// than lifting it in the middle of the call. It lifts once the process is gone or a fresh read
/// says nothing captures.
@MainActor
func unknownKeepsLiveCallPauseTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.settings.approve(rig.output!)
    rig.launch()
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.always.defaultsChanged()
    var alive:Set<pid_t> = [999_991]
    rig.always.identity = {SkydiveProcess(pid:$0,started:alive.contains($0) ? 55 : 0)}
    rig.always.micSnapshot = {InputActivity.Snapshot(entries:[],complete:false)}
    let zoom = InputActivity.Entry(object:7,pid:999_991,bundle:"us.zoom.xos",capturing:true)
    var fresh:[InputActivity.Entry]? = [zoom]
    rig.always.micReadNow = {fresh}
    precondition(!rig.always.automaticAllowed() && rig.always.micBlocker == "Zoom")
    // Core Audio cannot be read for a moment, mid-call: the pause stays.
    fresh = nil
    precondition(!rig.always.automaticAllowed() && rig.always.micBlocker == "Zoom","unknown keeps a live call's pause")
    precondition(rig.always.callDetection == "unavailable")
    // The call process ended: unknown no longer holds anything.
    alive = []
    precondition(rig.always.automaticAllowed() && rig.always.micBlocker == nil,"the call process is gone: the pause lifts")
    // Again with a fresh read that says nothing captures.
    alive = [999_991]
    fresh = [zoom]
    precondition(!rig.always.automaticAllowed())
    fresh = []
    precondition(rig.always.automaticAllowed() && rig.always.micBlocker == nil && rig.always.callDetection == "on","a fresh clear read lifts it")
    // Unknown with no pause in place never pauses.
    fresh = nil
    precondition(rig.always.automaticAllowed() && rig.always.micBlocker == nil)
    // Astra (round 4 check): "Always allow" saved while unknown holds a pause lifts it.
    fresh = [zoom]
    precondition(!rig.always.automaticAllowed() && rig.always.micBlocker == "Zoom")
    fresh = nil
    precondition(!rig.always.automaticAllowed(),"still held while unknown")
    // Written straight to defaults: allowMicApp's change notice would clear the blocker by
    // another path in this rig (the guard is not listening here), hiding the branch under test.
    rig.defaults.set(rig.settings.micAllowedBundles.union(["us.zoom.xos"]).sorted(),forKey:"autoStart.micAllowedApps")
    precondition(rig.always.automaticAllowed() && rig.always.micBlocker == nil,"Always allow lifts a pause held during unknown")
    var allowed = rig.settings.micAllowedBundles
    allowed.remove("us.zoom.xos")
    rig.defaults.set(Array(allowed),forKey:"autoStart.micAllowedApps")
    // Stopping the guard clears the "unavailable" note with the pause.
    rig.settings.pauseForMic = false
    rig.always.micSettingsChanged()
    rig.settings.pauseForMic = true
    precondition(rig.always.callDetection == "on","the guard's reset clears unavailable")
    print("PASS unknown attribution keeps a live call's pause and lifts it once that process ends or a fresh read is clear (Opus low 2)")
}

/// Astra (round 3 verification): a failed Skydive signature check is never final. Checks back off
/// from 2 seconds, doubling up to once a minute, and keep going, so a copy outside the known paths
/// is found once the Security framework answers again.
func signatureBackoffTests() {
    let saved = Identity.signatureCheck
    let savedClock = Identity.clock
    defer {Identity.signatureCheck = saved;Identity.clock = savedClock}
    var calls:[Double] = [], answer = false, t = 5000.0
    Identity.signatureCheck = {_ in calls.append(t);return answer}
    Identity.clock = {t}
    let launched = Date(timeIntervalSince1970:1_800_000_100)
    // Ten minutes of failures, asked once a second.
    for _ in 0..<600 {
        _ = Identity.verified(pid:70_011,launched:launched)
        t += 1
    }
    let gaps = zip(calls.dropFirst(),calls).map {$0 - $1}
    precondition(gaps.prefix(5) == [2,4,8,16,32],"doubling from 2 s, got \(gaps)")
    precondition(gaps.dropFirst(5).allSatisfy {$0 == 60} && gaps.count > 8,"then once a minute, without end, got \(gaps)")
    // The Security framework answers again: found at the next check, and kept.
    answer = true
    t += 60
    precondition(Identity.verified(pid:70_011,launched:launched),"recovers after many failures")
    let count = calls.count
    precondition(Identity.verified(pid:70_011,launched:launched) && calls.count == count,"a success is kept")
    print("PASS a failed Skydive signature check backs off to once a minute and keeps trying, so it recovers (Astra)")
}

/// Opus low 1 (round 3 verification): a watch that starts while Skydive runs with no overlay on
/// screen has seen the overlay absent. An overlay that appears before the first probe tick is new,
/// and its answer is spoken.
@MainActor
func absenceAtWatchStartTests() {
    let rig = Rig()
    defer {rig.done()}
    var armedFresh:[Bool] = []
    let start = rig.always.host.start
    rig.always.host.start = { [unowned rig] in armedFresh.append(rig.always.overlayNew);start($0)}
    rig.overlay = false
    rig.launch()
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.always.defaultsChanged()
    precondition(rig.host.log == ["watch"] && rig.always.isWatching)
    // The overlay appears before any probe tick ran.
    rig.overlay = true
    rig.always.probeTick()
    precondition(rig.always.overlayVerified() && armedFresh == [true],"absent at the watch's start, then up: fresh, got \(armedFresh)")
    print("PASS a watch that starts with the overlay absent arms fresh when it appears, even before the first probe tick (Opus low 1)")
}

/// Opus low 3 (round 3 verification): a signing team that could not be read is not cached, so
/// "Always allow" by team works once the read succeeds.
@MainActor
func teamCacheTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.always.identity = {SkydiveProcess(pid:$0,started:9)}
    var reads = 0
    var value:String? = nil
    rig.always.teamRead = {_ in reads += 1;return value}
    precondition(rig.always.team(4321) == nil && reads == 1)
    value = "TEAMID1234"
    precondition(rig.always.team(4321) == "TEAMID1234" && reads == 2,"a failed read is tried again")
    precondition(rig.always.team(4321) == "TEAMID1234" && reads == 2,"a team that was read is kept")
    print("PASS only signing teams that were read are cached (Opus low 3)")
}

/// Nit (round 3 verification): Player.position reads the player's clock under the same rule as
/// renderingNow, only from a render time with a valid sample time.
func renderClockTests() {
    precondition(!Player.readable(nil))
    precondition(!Player.readable(AVAudioTime(hostTime:1_000)),"a host time alone is not enough")
    precondition(Player.readable(AVAudioTime(sampleTime:480,atRate:48_000)))
    precondition(Player.readable(AVAudioTime(hostTime:1_000,sampleTime:480,atRate:48_000)))
    print("PASS the playback position reads the player clock only from a valid sample time (nit)")
}
