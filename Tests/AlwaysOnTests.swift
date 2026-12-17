import CoreAudio
import AppKit
import Security
import ServiceManagement

// Always on: policy, controller with a fake host, microphone guard during
// speech, stale notes across suspension, topic grammar and the Setup observer.

final class FakeLogin:LoginItemService {
    var status:SMAppService.Status = .notRegistered
    var registers = 0
    var unregisters = 0
    var approval = false
    /// Unregistering fails and the item stays (REV-13).
    var stuck = false
    /// Registering fails and nothing changes (Neon core 3).
    var refuses = false
    func register() throws {
        registers += 1
        if refuses {throw CocoaError(.fileWriteNoPermission)}
        status = approval ? .requiresApproval : .enabled
    }
    func unregister() throws {
        unregisters += 1
        if stuck {throw CocoaError(.fileWriteNoPermission)}
        status = .notRegistered
    }
    func openSettings() {}
}

func scratchDefaults()->(UserDefaults,()->Void) {
    let name = "skydivevoice.tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName:name)!
    return (defaults,{defaults.removePersistentDomain(forName:name)})
}
func scratchFolder()->URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("svtest-"+UUID().uuidString,isDirectory:true)
    try? FileManager.default.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    return url
}
func spin(_ seconds:Double) {RunLoop.current.run(until:Date(timeIntervalSinceNow:seconds))}

@MainActor
func policyTests() {
    let a = SkydiveProcess(pid:100,started:1000)
    let relaunch = SkydiveProcess(pid:100,started:2000)
    let approvedAuto = AutoStartPolicy.Decision.start(automatic:true,prompt:false)

    // Setup gate: nothing arms before the Setup Guide completes.
    var gated = AutoStartPolicy()
    precondition(gated.found(a,monitoring:false,locked:false) == .nothing && gated.phase == .idle)
    precondition(gated.setAllowed(enabled:true,setupDone:true,monitoring:false,locked:false) == .watch)

    // Background launch only watches. Automatic needs a verified overlay.
    var p = AutoStartPolicy()
    p.setupDone = true
    precondition(p.found(a,monitoring:false,locked:false) == .watch && p.phase == .watching)
    precondition(p.found(a,monitoring:true,locked:false) == .nothing)
    precondition(p.overlay(approved:true) == approvedAuto && p.phase == .live)
    precondition(p.overlay(approved:true) == .nothing)

    // New output: manual plus the one-click prompt.
    var fresh = AutoStartPolicy()
    fresh.setupDone = true
    _ = fresh.found(a,monitoring:false,locked:false)
    precondition(fresh.overlay(approved:false) == .start(automatic:false,prompt:true))

    // Locked at launch: deferred until unlock.
    var locked = AutoStartPolicy()
    locked.setupDone = true
    precondition(locked.found(a,monitoring:false,locked:true) == .nothing)
    precondition(locked.resumed(running:a,monitoring:false,approved:true,locked:true) == .nothing)
    precondition(locked.resumed(running:a,monitoring:false,approved:true,locked:false) == .watch)

    // Lock and unlock, same process, same approved output: automatic again.
    p.suspended(monitoring:true,output:"HP",automatic:true)
    p.suspended(monitoring:false)
    precondition(p.held?.phase == .live)
    precondition(p.resumed(running:a,monitoring:false,output:"HP",approved:true,locked:false) == approvedAuto)
    // Unlock on a different, unapproved output: manual and the prompt.
    p.suspended(monitoring:true,output:"HP",automatic:true)
    precondition(p.resumed(running:a,monitoring:false,output:"SPK",approved:false,locked:false) == .start(automatic:false,prompt:true))
    // Watching before the lock: watching after it, never live without an overlay.
    var w = AutoStartPolicy()
    w.setupDone = true
    _ = w.found(a,monitoring:false,locked:false)
    w.suspended(monitoring:true)
    precondition(w.resumed(running:a,monitoring:false,approved:true,locked:false) == .watch)

    // Echo pause, then the overlay returns or the screen unlocks: stays manual.
    var e = AutoStartPolicy()
    e.setupDone = true
    _ = e.found(a,monitoring:false,locked:false)
    _ = e.overlay(approved:true)
    e.echoPaused()
    e.suspended(monitoring:true)
    precondition(e.resumed(running:a,monitoring:false,approved:true,locked:false) == .start(automatic:false,prompt:false))

    // Manual off, lock and unlock with the same Skydive process: stays off.
    var m = AutoStartPolicy()
    m.setupDone = true
    _ = m.found(a,monitoring:false,locked:false)
    _ = m.overlay(approved:true)
    m.userTurnedOff()
    m.suspended(monitoring:false)
    precondition(m.resumed(running:a,monitoring:false,approved:true,locked:false) == .nothing)
    // Companion restart with Skydive unchanged: the persisted latch holds.
    var restarted = AutoStartPolicy()
    restarted.setupDone = true
    restarted.latch = m.latch
    precondition(restarted.found(a,monitoring:false,locked:false) == .nothing)
    // Background relaunch (same pid, new start time): watches, keeps the latch
    // until the person actually opens Skydive.
    precondition(restarted.gone() == .nothing)
    precondition(restarted.found(relaunch,monitoring:false,locked:false) == .watch && restarted.latch != nil)
    precondition(restarted.gone() == .stop && restarted.latch != nil)
    precondition(restarted.found(relaunch,monitoring:false,locked:false) == .watch)
    precondition(restarted.overlay(approved:true) == approvedAuto && restarted.latch == nil)

    // Manual choice holds for the process: re-arms in manual only.
    var chose = AutoStartPolicy()
    chose.setupDone = true
    _ = chose.found(a,monitoring:false,locked:false)
    _ = chose.overlay(approved:true)
    chose.userChoseManual()
    chose.suspended(monitoring:true)
    precondition(chose.resumed(running:a,monitoring:false,approved:true,locked:false) == .start(automatic:false,prompt:false))
    chose.userStartedAutomatic()
    precondition(chose.latch == nil)

    // SV-02: unlock restores automatic only on the output it used before the lock.
    var o = AutoStartPolicy()
    o.setupDone = true
    _ = o.found(a,monitoring:false,locked:false)
    _ = o.overlay(approved:true)
    o.suspended(monitoring:true,output:"HP",automatic:true)
    precondition(o.held?.output == "HP" && o.held?.automatic == true)
    precondition(o.resumed(running:a,monitoring:false,output:"SPK",approved:true,locked:false) == .start(automatic:false,prompt:true),
                 "another approved output after unlock: manual and the question")
    precondition(o.awaitingOutput == "HP")
    o.outputReturned()
    precondition(o.awaitingOutput == nil)
    o.suspended(monitoring:true,output:"HP",automatic:true)
    precondition(o.resumed(running:a,monitoring:false,output:"HP",approved:true,locked:false) == approvedAuto,"same output: automatic again")
    // A manual session that locked on one output and woke on another stays manual.
    o.userChoseManual()
    o.suspended(monitoring:true,output:"HP",automatic:false)
    precondition(o.resumed(running:a,monitoring:false,output:"SPK",approved:true,locked:false) == .start(automatic:false,prompt:false))
    precondition(o.awaitingOutput == nil)

    // SV-07: automatic start turned off while automatic replies are live: manual now.
    var live = AutoStartPolicy()
    live.setupDone = true
    _ = live.found(a,monitoring:false,locked:false)
    _ = live.overlay(approved:true)
    precondition(live.setAllowed(enabled:false,setupDone:true,monitoring:true,automatic:true,locked:false) == .manual)
    precondition(live.setAllowed(enabled:false,setupDone:true,monitoring:true,automatic:false,locked:false) == .nothing)

    // REV-01: automatic start turned off while live is a manual choice for this Skydive
    // run. No output, approval or lock event turns automatic speech back on, not even
    // turning the setting on again; only an explicit start does.
    let ask = AutoStartPolicy.Decision.start(automatic:false,prompt:true)
    var off = AutoStartPolicy()
    off.setupDone = true
    _ = off.found(a,monitoring:false,locked:false)
    _ = off.overlay(approved:true)
    precondition(off.setAllowed(enabled:false,setupDone:true,monitoring:true,automatic:true,locked:false) == .manual)
    precondition(off.intent == .manual && off.latched(.manual) && !off.resumes(on:"HP",approved:true))
    precondition(off.setAllowed(enabled:true,setupDone:true,monitoring:true,locked:false) == .nothing && off.intent == .manual,
                 "turning the setting on again does not restart automatic speech")
    off.suspended(monitoring:true,output:"HP",automatic:false)
    precondition(off.resumed(running:a,monitoring:false,output:"HP",approved:true,locked:false) == .start(automatic:false,prompt:false))
    off.userStartedAutomatic()
    precondition(off.resumes(on:"HP",approved:true) && off.latch == nil,"the click starts it again")
    // The same while paused on an unapproved output with the question showing.
    var asking = AutoStartPolicy()
    asking.setupDone = true
    _ = asking.found(a,monitoring:false,locked:false)
    precondition(asking.overlay(approved:false) == ask)
    precondition(asking.setAllowed(enabled:false,setupDone:true,monitoring:true,automatic:false,locked:false) == .manual)
    precondition(asking.intent == .manual && !asking.resumes(on:"HP",approved:true))

    // REV-02: a second lock cycle on another approved output never bypasses the
    // earlier output, and an unknown earlier output always needs the click.
    var twice = AutoStartPolicy()
    twice.setupDone = true
    _ = twice.found(a,monitoring:false,locked:false)
    _ = twice.overlay(approved:true)
    twice.suspended(monitoring:true,output:"A",automatic:true)
    precondition(twice.resumed(running:a,monitoring:false,output:"B",approved:true,locked:false) == ask && twice.awaitingOutput == "A")
    twice.suspended(monitoring:true,output:"B",automatic:false)
    precondition(twice.resumed(running:a,monitoring:false,output:"B",approved:true,locked:false) == ask,"second lock and unlock on B still asks")
    precondition(twice.awaitingOutput == "A" && !twice.resumes(on:"B",approved:true) && twice.resumes(on:"A",approved:true))
    twice.suspended(monitoring:true,output:"B",automatic:false)
    precondition(twice.resumed(running:a,monitoring:false,output:"A",approved:true,locked:false) == approvedAuto && twice.awaitingOutput == nil,
                 "back on A: automatic again")
    twice.suspended(monitoring:true,output:nil,automatic:true)
    precondition(twice.resumed(running:a,monitoring:false,output:"B",approved:true,locked:false) == ask && twice.intent == .click)
    precondition(!twice.resumes(on:"A",approved:true) && !twice.resumes(on:"B",approved:true),"unknown earlier output: only the click")
    twice.suspended(monitoring:true,output:"B",automatic:false)
    precondition(twice.resumed(running:a,monitoring:false,output:"B",approved:true,locked:false) == ask && twice.intent == .click)
    twice.userStartedAutomatic()
    precondition(twice.resumes(on:"B",approved:true))
    // A manual session never comes back automatic, whatever the output.
    var plain = AutoStartPolicy()
    plain.setupDone = true
    _ = plain.found(a,monitoring:false,locked:false)
    _ = plain.overlay(approved:true)
    plain.userChoseManual()
    plain.suspended(monitoring:true,output:"A",automatic:false)
    precondition(plain.resumed(running:a,monitoring:false,output:"A",approved:true,locked:false) == .start(automatic:false,prompt:false))

    // Opus round 3: paused on an unapproved output when the Mac locked, automatic speech
    // resumes by itself on the output it last played on, and only there.
    var paused = AutoStartPolicy()
    paused.setupDone = true
    _ = paused.found(a,monitoring:false,locked:false)
    _ = paused.overlay(approved:true)
    paused.suspended(monitoring:true,output:"B",automatic:false,lastAutomatic:"A")
    precondition(paused.resumed(running:a,monitoring:false,output:"A",approved:true,locked:false) == approvedAuto,"back on A after the unlock")
    paused.suspended(monitoring:true,output:"B",automatic:false,lastAutomatic:"A")
    precondition(paused.resumed(running:a,monitoring:false,output:"C",approved:true,locked:false) == ask && paused.awaitingOutput == "A",
                 "another approved output still asks; A alone resumes")
    paused.suspended(monitoring:true,output:"B",automatic:false,lastAutomatic:"A")
    precondition(paused.resumed(running:a,monitoring:false,output:"A",approved:false,locked:false) == ask,"A no longer approved: asks")
    var unheard = AutoStartPolicy()
    unheard.setupDone = true
    _ = unheard.found(a,monitoring:false,locked:false)
    _ = unheard.overlay(approved:true)
    unheard.suspended(monitoring:true,output:"B",automatic:false)
    precondition(unheard.resumed(running:a,monitoring:false,output:"A",approved:true,locked:false) == ask && unheard.intent == .click,
                 "nothing played automatically yet: only the click")

    // INS-07: monitoring started by hand before Skydive runs binds to the process that
    // appears and ends when it quits; the next Skydive is reconciled with the preferences.
    let next = SkydiveProcess(pid:101,started:3000)
    var bound = AutoStartPolicy()
    bound.setupDone = true
    bound.userChoseManual()
    precondition(bound.found(a,monitoring:true,locked:false) == .nothing && bound.phase == .live && bound.latched(.manual))
    precondition(bound.gone() == .stop,"Skydive quits: the manual session ends with it")
    precondition(bound.found(next,monitoring:false,locked:false) == .watch && bound.overlay(approved:true) == approvedAuto,
                 "the next Skydive starts from a watch and automatic start applies again")
    var early2 = AutoStartPolicy()
    early2.setupDone = true
    early2.userStartedAutomatic()
    precondition(early2.found(a,monitoring:true,locked:false) == .nothing && early2.phase == .live)
    precondition(early2.gone() == .stop,"an automatic session started before Skydive ends with it too")
    // Automatic start turned off while live, and on again, within one Skydive run: manual
    // for that run only.
    var toggled = AutoStartPolicy()
    toggled.setupDone = true
    _ = toggled.found(a,monitoring:false,locked:false)
    _ = toggled.overlay(approved:true)
    precondition(toggled.setAllowed(enabled:false,setupDone:true,monitoring:true,automatic:true,locked:false) == .manual && toggled.phase == .live)
    precondition(toggled.setAllowed(enabled:true,setupDone:true,monitoring:true,locked:false) == .nothing && toggled.intent == .manual)
    precondition(toggled.gone() == .stop,"the run ends: monitoring stops")
    precondition(toggled.found(next,monitoring:false,locked:false) == .watch && toggled.overlay(approved:true) == approvedAuto,
                 "the manual choice does not outlive its Skydive process")
    // With automatic start still off, a session the person runs is bound the same way and
    // the next launch starts nothing by itself.
    var offRun = AutoStartPolicy()
    offRun.setupDone = true
    offRun.enabled = false
    offRun.userChoseManual()
    precondition(offRun.found(a,monitoring:true,locked:false) == .nothing && offRun.phase == .live)
    precondition(offRun.setAllowed(enabled:false,setupDone:true,monitoring:true,locked:false) == .nothing && offRun.phase == .live)
    precondition(offRun.gone() == .stop && offRun.found(next,monitoring:false,locked:false) == .nothing)

    // REV-03: manual chosen before Skydive runs binds to the process that appears, so
    // lock and unlock on an approved output stay manual.
    var early = AutoStartPolicy()
    early.setupDone = true
    early.userChoseManual()
    precondition(early.pendingManual && early.latch == nil)
    precondition(early.found(a,monitoring:true,locked:false) == .nothing && early.latched(.manual) && early.intent == .manual)
    early.suspended(monitoring:true,output:"HP",automatic:false)
    precondition(early.resumed(running:a,monitoring:false,output:"HP",approved:true,locked:false) == .start(automatic:false,prompt:false))
    // Monitoring stopped before Skydive appeared: the choice ends with that session.
    var ended = AutoStartPolicy()
    ended.setupDone = true
    ended.userChoseManual()
    ended.monitoringStopped()
    precondition(ended.found(a,monitoring:false,locked:false) == .watch && ended.latch == nil)
    // The silent watch never wants automatic speech before an overlay.
    precondition(ended.intent == .manual && !ended.resumes(on:"HP",approved:true))

    // Skydive quits: stop. Setting turned off while watching: stop.
    var q = AutoStartPolicy()
    q.setupDone = true
    _ = q.found(a,monitoring:false,locked:false)
    precondition(q.setAllowed(enabled:false,setupDone:true,monitoring:true,locked:false) == .stop)
    precondition(q.setAllowed(enabled:true,setupDone:true,monitoring:false,locked:false) == .watch)
    precondition(q.gone() == .stop && q.gone() == .nothing)
    precondition(SkydiveProcess.lookup(getpid())?.pid == getpid() && SkydiveProcess.lookup(getpid())!.started > 0)
    print("PASS auto start policy: setup gate, background launch, overlay arm, unlock, latches, relaunch")
}

@MainActor
final class HostLog {
    var enabled = false
    var automatic = false
    var log:[String] = []
}

@MainActor
func controllerTests() throws {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let login = FakeLogin()
    let settings = GeneralSettings(defaults:defaults,login:login)
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let archive = HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    let always = AlwaysOn(settings:settings,archive:archive)
    var running:SkydiveProcess? = SkydiveProcess(pid:4242,started:77)
    var overlay = false
    var output = OutputInfo(uid:"HEADPHONES-UID",name:"Headphones",kind:.headphones)
    var clock = 0.0
    var mic:[InputActivity.Entry]? = []
    always.watcher.find = {running}
    always.locked = {false}
    always.output = {output}
    always.overlayVisible = {_ in overlay}
    always.clock = {clock}
    always.micEntries = {mic}
    let host = HostLog()
    var armedFresh:[Bool] = []
    always.host = AlwaysOn.Host(
        monitoring:{(host.enabled,host.automatic)},
        watch:{host.enabled = true;host.automatic = false;host.log.append("watch");always.monitoringChanged(true,watching:true)},
        start:{armedFresh.append(always.overlayNew);host.enabled = true;host.automatic = $0;host.log.append("start \($0)");always.monitoringChanged(true)},
        stop:{host.enabled = false;host.automatic = false;host.log.append("stop");always.monitoringChanged(false)},
        setAutomatic:{host.automatic = $0;host.log.append("auto \($0)")},
        stopAutomaticSpeech:{host.log.append("hush")})

    // Before setup: nothing arms and no login item is registered.
    always.install()
    settings.registerOnFirstLaunch()
    precondition(host.log.isEmpty && login.registers == 0 && !always.probeRunning)
    defaults.set(true,forKey:SetupState.completedKey)
    always.defaultsChanged()
    precondition(login.registers == 1 && settings.openAtLogin == .on)
    // Hidden Skydive: silent watch, metadata probe only, no capture loop.
    precondition(host.log == ["watch"] && always.isWatching && always.probeRunning && !always.scanning)
    spin(0.05)
    precondition(!always.scanning)
    // A probe sees the overlay absent (explicitly, not only the async first check above): only
    // that makes its later appearance new (Opus N1).
    always.probeTick()
    precondition(!always.scanning && always.probeRunning)
    // Overlay appears: the probe leaves standby, the capture path verifies it.
    overlay = true
    always.probeTick()
    precondition(always.scanning && !always.probeRunning)
    precondition(always.overlayVerified())
    // Opus F2: the overlay came up after standby verified its absence, so live mode arms fresh
    // (the answer that brought it up is new); the flag does not outlive the start.
    precondition(armedFresh == [true] && !always.overlayNew)
    // First time on this output: manual plus the one-click prompt.
    precondition(host.log.last == "start false" && always.prompt?.name == "Headphones")
    var state = ServiceState(mode:.manual)
    always.annotate(&state)
    precondition(state.action == .approve && state.actionTitle == "Speak here" && state.label == "Waiting for your OK")
    always.approvePrompt(uid:"HEADPHONES-UID")
    precondition(host.automatic && always.prompt == nil && settings.isApproved("HEADPHONES-UID"))

    // A -> B (unapproved speakers) pauses with the speaker prompt, back to A resumes.
    output = OutputInfo(uid:"BuiltInSpeakerDevice",name:"MacBook Pro Speakers",kind:.speaker)
    always.outputChanged()
    precondition(!host.automatic && always.prompt?.promptTitle == "Always speak on MacBook Pro Speakers?")
    precondition(always.prompt?.promptDetail == "People nearby will hear answers.")
    precondition(!always.automaticAllowed())
    output = OutputInfo(uid:"HEADPHONES-UID",name:"Headphones",kind:.headphones)
    always.outputChanged()
    precondition(host.automatic && always.prompt == nil && always.automaticAllowed())

    // Overlay hidden past the grace period: back to the probe only.
    always.overlayAbsent()
    clock = 5
    always.overlayAbsent()
    precondition(always.scanning)
    clock = 11
    always.overlayAbsent()
    precondition(!always.scanning && always.probeRunning)

    // Microphone guard (fix round 2): only a call app capturing pauses automatic speech.
    // Skydive, the ChatGPT app, Apple's speech service (Skydive's own voice input runs through
    // corespeechd, owner field test), recorders, dictation apps and unnamed daemons never do.
    mic = [InputActivity.Entry(object:1,pid:4242,bundle:"com.openai.sky.dive",capturing:true),
           InputActivity.Entry(object:2,pid:5151,bundle:"com.openai.chat",capturing:true),
           InputActivity.Entry(object:5,pid:5152,bundle:"com.apple.corespeechd",capturing:true),
           InputActivity.Entry(object:6,pid:5153,bundle:"com.obsproject.obs-studio",capturing:true),
           InputActivity.Entry(object:7,pid:5154,bundle:"",capturing:true)]
    precondition(always.automaticAllowed() && always.micBlocker == nil,"only calls pause")
    mic! += [InputActivity.Entry(object:3,pid:999_999,bundle:"us.zoom.xos",capturing:true)]
    precondition(!always.automaticAllowed() && always.micMessage == "Automatic speech paused: Zoom is using the microphone")
    precondition(always.micBlockerBundle == "us.zoom.xos")
    // A call that starts while automatic audio is pending stops it.
    always.playback(.queued(Utterance(id:1,text:"Answer.",uuid:nil,automatic:true)))
    always.input.changed()
    precondition(host.log.last == "hush")
    always.allowMicAnyway(shown:"Zoom")
    precondition(always.automaticAllowed())
    // Astra 4: the allowance covers that call process only. A call in a browser (Google Meet in
    // Chrome's helper process) still pauses, and so does a new Zoom process.
    mic! += [InputActivity.Entry(object:8,pid:999_998,bundle:"com.google.Chrome.helper",capturing:true)]
    precondition(!always.automaticAllowed() && always.micBlocker == "Google Chrome")
    mic!.removeLast()
    precondition(always.automaticAllowed())
    mic![mic!.count-1] = InputActivity.Entry(object:9,pid:999_997,bundle:"us.zoom.xos",capturing:true)
    precondition(!always.automaticAllowed() && always.micBlocker == "Zoom","a new call process pauses again")
    mic!.removeLast()
    // Process objects unreadable even by a fresh read: nothing can be named, so nothing pauses
    // (round 2 verification: an open browser and a running input are not a call).
    let strict = AlwaysOn(settings:settings,archive:archive)
    strict.output = {output}
    strict.micEntries = {nil}
    precondition(strict.automaticAllowed() && strict.micBlocker == nil && strict.callDetection == "unavailable")
    // Listeners not ready yet (no snapshot): a fresh one-time read decides.
    strict.micSnapshot = {nil}
    strict.micReadNow = {[InputActivity.Entry(object:5,pid:5152,bundle:"com.apple.corespeechd",capturing:true)]}
    precondition(strict.automaticAllowed(),"a fresh read that shows only Skydive's speech service")
    strict.micReadNow = {[InputActivity.Entry(object:4,pid:999_995,bundle:"com.apple.FaceTime",capturing:true)]}
    precondition(!strict.automaticAllowed() && strict.micBlocker == "FaceTime")
    mic = []
    precondition(MicGuard.blocker(snapshot:.init(entries:[InputActivity.Entry(object:9,pid:getpid(),bundle:"us.zoom.xos",capturing:true)],complete:true),
                                  readNow:{nil},identity:{SkydiveProcess(pid:$0,started:0)}) == nil,"never this app")

    // Suspension: no probe while locked; unlock restores after the debounce.
    always.suspend()
    precondition(!always.probeRunning && !always.scanning)
    host.enabled = false
    always.resume()
    precondition(host.log.last == "watch" || host.log.last?.hasPrefix("start") == true)

    // Manual off holds across a restart of this controller (persisted latch).
    always.userTurnedOff()
    always.host.stop()
    let again = AlwaysOn(settings:settings,archive:archive)
    again.watcher.find = {running}
    again.locked = {false}
    let other = HostLog()
    again.host = AlwaysOn.Host(monitoring:{(other.enabled,other.automatic)},watch:{other.log.append("watch")},
                               start:{other.log.append("start \($0)")},stop:{other.log.append("stop")})
    again.install()
    precondition(other.log.isEmpty)
    // Kill and relaunch Skydive: watches; arms on the first verified overlay.
    running = nil
    again.watcher.refresh()
    running = SkydiveProcess(pid:4243,started:99)
    again.watcher.refresh()
    precondition(other.log == ["watch"])

    // Skydive quits: monitoring stops, no timers remain.
    running = nil
    always.watcher.refresh()
    precondition(!always.probeRunning && !always.scanning)
    again.watcher.stop()
    always.watcher.stop()

    // Open at login: registered once; turning it off is never undone.
    settings.setOpenAtLogin(false)
    settings.registerOnFirstLaunch()
    precondition(login.registers == 1 && settings.openAtLogin == .off)
    let (fresh,freshCleanup) = scratchDefaults()
    defer {freshCleanup()}
    let pending = FakeLogin()
    pending.approval = true
    fresh.set(true,forKey:SetupState.completedKey)
    let needs = GeneralSettings(defaults:fresh,login:pending)
    needs.registerOnFirstLaunch()
    precondition(needs.openAtLogin == .needsApproval)
    // Approved outputs list and Remove.
    precondition(settings.approved.map(\.name) == ["Headphones"])
    settings.remove("HEADPHONES-UID")
    precondition(settings.approved.isEmpty && !settings.isApproved("HEADPHONES-UID"))
    print("PASS always-on controller: setup gate, two-stage watch, approval prompt, A-B-A output, mic guard, latch restart, login item")
}

// Automatic speech is rechecked right before each chunk plays.
@MainActor
func micGuardSpeechTests() {
    final class Voice:VoiceBackend {
        var loaded = true
        func close() {}
        func load() throws {}
        func synthesize(_ text:String) throws -> [Float] {
            Thread.sleep(forTimeInterval:text.hasPrefix("Slow") ? 0.3 : 0.04)
            return [1]
        }
    }
    final class Sink:PCMPlayer {
        var rate:Float = 1
        var position = 0
        var output:OutputTarget?
        var count:Int {received.count}
        var received:[Float] = []
        var stops = 0
        func pause(_ value:Bool) {}
        func seek(_ seconds:Int) throws {}
        func stop() {stops += 1}
        func enqueue(_ samples:[Float],last:Bool,finished:@escaping (Bool)->Void) throws {received += samples}
    }
    var call = false
    let allowed = {!call}
    let sink = Sink()
    let voice = Speech(player:sink,makeWorker:{Voice()})
    // Before admission: the app does not start automatic speech at all.
    call = true
    precondition(!allowed())
    // During synthesis: the first chunk is refused when it is ready.
    call = false
    voice.start("Slow answer.",valid:{_ in allowed()})
    spin(0.1)
    call = true
    spin(0.4)
    precondition(sink.received.isEmpty && !voice.playing)
    // During playback: the next chunk is refused and playback stops.
    call = false
    voice.start("First part. Second part.",valid:{ first in
        if !first {call = true}
        return allowed()
    })
    spin(0.3)
    precondition(sink.received.count == 1 && !voice.playing)
    // Right after the call ends: speaks again.
    call = false
    voice.start("Hello again.",valid:{_ in allowed()})
    spin(0.2)
    precondition(sink.received.count == 2)
    print("PASS mic guard before admission, during synthesis, during playback and after the call")
}

// A note already visible when monitoring arms is recorded but never spoken,
// and dedupe digests survive a suspension.
func staleNoteTests() {
    var g = ReplyGate()
    let blank = Frame(ids:[1])
    let old = Frame(ids:[1],replies:["Old note."],origins:["Old note.":[1]])
    // Arm with a note already up, then the overlay vanishes for a while.
    g.arm()
    _ = g.read(old,at:0)
    precondition(g.read(old,at:0.2) == nil && g.accepted == ["Old note."] && g.recent.first?.0 == "Old note.")
    for t in stride(from:0.4,to:4,by:0.4) {g.overlayGone(at:t)}
    precondition(g.read(old,at:4.2) == nil && g.read(old,at:4.4) == nil)
    // A held baseline survives a long gap when the arm saw no overlay yet.
    var h = ReplyGate()
    h.arm()
    for t in stride(from:0.0,to:3,by:0.4) {h.overlayGone(at:t)}
    _ = h.read(old,at:3.1)
    precondition(h.read(old,at:3.3) == nil && h.accepted == ["Old note."])
    let fresh = Frame(ids:[1],replies:["New note."],origins:["New note.":[1]])
    _ = h.read(fresh,at:3.5)
    precondition(h.read(fresh,at:3.7) == "New note.")
    // Suspension (lock), then unlock: the same note on another display is not new.
    var s = ReplyGate()
    _ = s.read(blank,at:0)
    let both = Frame(ids:[1,2],replies:["Seen."],origins:["Seen.":[1,2]])
    _ = s.read(both,at:0.2)
    precondition(s.read(both,at:0.4) == "Seen.")
    s.clearHistory()
    s.reset()
    precondition(s.recent.isEmpty)
    s.arm()
    for t in stride(from:10.0,to:14,by:0.4) {s.overlayGone(at:t)}
    let second = Frame(ids:[2],replies:["Seen."],origins:["Seen.":[2]])
    precondition(s.read(second,at:14.1) == nil && s.read(second,at:14.3) == nil)
    // Simultaneous answers are all recorded, none spoken.
    var m = ReplyGate()
    _ = m.read(blank,at:0)
    _ = m.read(blank,at:0.2)
    let pair = Frame(ids:[1],replies:["One.","Two."])
    _ = m.read(pair,at:0.4)
    precondition(m.read(pair,at:0.6) == nil && m.accepted == ["One.","Two."])
    print("PASS stale notes after unlock, two displays, baseline and simultaneous answers recorded silently")
}

func topicTests() throws {
    let both = BubbleReader.parseMarked("Topic: Weekend weather\nVoice reply: It will rain. End reply.")
    precondition(both == BubbleReader.Marked(answer:"It will rain.",topic:"Weekend weather"))
    precondition(BubbleReader.parseMarked("Topic: Dinner plans.\n[[Pasta tonight.]]") == .init(answer:"Pasta tonight.",topic:"Dinner plans"))
    precondition(BubbleReader.parseMarked("Toplc: Weekend weather\nVoice reply: Yes. End reply.")?.topic == "Weekend weather")
    precondition(BubbleReader.parseMarked("T0pic; Trip\nVoice note: Pack light. End note.") == .init(answer:"Pack light.",topic:"Trip"))
    // Empty topic: the answer stays, no topic.
    precondition(BubbleReader.parseMarked("Topic:\nVoice reply: Yes. End reply.") == .init(answer:"Yes.",topic:nil))
    // Topic on the same line: not the grammar, stays silent. A label wrapped over two lines
    // is still a topic (Neon core 7: the answer was dropped); three lines are not.
    precondition(BubbleReader.parseMarked("Topic: Weather. Voice reply: It will rain. End reply.") == nil)
    precondition(BubbleReader.parseMarked("Topic: A long\ntopic line\nVoice reply: Yes. End reply.") == .init(answer:"Yes.",topic:"A long topic line"))
    precondition(BubbleReader.parseMarked("Topic: A\nlong\ntopic\nVoice reply: Yes. End reply.") == nil)
    // Dates and year ranges are not codes; long digit runs still are.
    precondition(BubbleReader.parse("Voice reply: The season runs 2025-2026. End reply.") == "The season runs 2025-2026.")
    precondition(BubbleReader.parse("Voice reply: It ships on 2026-12-16. End reply.") == "It ships on 2026-12-16.")
    precondition(BubbleReader.parse("Voice reply: Your code is 482913. End reply.") == nil)
    precondition(BubbleReader.parse("Voice reply: Call 555-123-4567. End reply.") == nil)
    // "Topic:" inside the markers is ordinary answer text.
    precondition(BubbleReader.parseMarked("Voice reply: Topic: Weather. It rains. End reply.") == .init(answer:"Topic: Weather. It rains.",topic:nil))
    precondition(BubbleReader.parseMarked("[[Topic: Weather.]]") == .init(answer:"Topic: Weather.",topic:nil))
    // A label that looks like a secret is dropped; the answer is kept.
    precondition(BubbleReader.parseMarked("Topic: api key reset\n[[It is set.]]") == .init(answer:"It is set.",topic:nil))
    precondition(BubbleReader.parseMarked("Topic: see https://x.y\n[[Ok then.]]")?.topic == nil)
    // A topic never rescues a malformed reply.
    precondition(BubbleReader.parseMarked("Topic: Fine\nVoice reply: unfinished") == nil)
    precondition(BubbleReader.parseMarked("Topic: Fine\n[[One]] [[Two]]") == nil)
    // Without a topic, parsing is unchanged.
    precondition(BubbleReader.parse(Check.sample) == Check.answer)
    // Real Vision read of a two-line note: the topic is stored, never spoken.
    let frame = try Check.read(Check.fixture([("Topic: Weekend weather\nVoice reply: It will rain. End reply.",300,300)]))
    precondition(frame.replies == ["It will rain."] && frame.topics["It will rain."] == "Weekend weather")
    var g = ReplyGate()
    _ = g.read(Frame(ids:frame.ids),at:0)
    _ = g.read(frame,at:0.2)
    let spoken = g.read(frame,at:0.4)
    precondition(spoken == "It will rain.")
    let words = segments(spoken!).joined(separator:" ")
    precondition(!words.contains("Topic") && !words.contains("Weekend"))
    // The optional instruction adds the topic line; the standard one is unchanged. Its
    // own example, followed literally, is a note that parses and reads (SV-11).
    let topical = topicInstructionText()
    precondition(topical != instruction && topical.hasPrefix(String(instruction.prefix(40))))
    let lines = topical.components(separatedBy:"\n")
    guard let at = lines.firstIndex(where:{$0.hasPrefix("Topic:")}), at + 1 < lines.count else {preconditionFailure("no topic example line")}
    let example = lines[at] + "\n" + lines[at+1]
    precondition(lines[at+1].hasPrefix("Voice reply:") && lines[at].count < 40,"topic alone on its own line")
    precondition(BubbleReader.parseMarked(example) == .init(answer:"Your answer here.",topic:"Short topic here"))
    let rendered = try Check.read(Check.fixture([(example,260,300)]))
    precondition(rendered.replies == ["Your answer here."] && rendered.topics["Your answer here."] == "Short topic here","the example survives OCR")
    print("PASS topic grammar: anchored line, OCR variants, empty and mid-body topic, compact markers, never spoken")
}

@MainActor
func observerTests() {
    enum Script {case blank, note(String)}
    func observer(_ frames:[Script],repeatLast:Bool = true)->(SetupObserver,()->Int) {
        var index = 0
        let o = SetupObserver(scan:{ _,_,_ in
            let step = frames[min(index,frames.count-1)]
            index += 1
            switch step {
            case .blank: return Frame(ids:[1])
            case let .note(text): return Frame(ids:[1],replies:[text],regionCount:1)
            }
        },skydive:{4242})
        return (o,{index})
    }
    var events:[SetupObserver.Event] = []
    // Success: silent baseline first, then the new note.
    let (ok,_) = observer([.blank,.blank,.note("Hi there."),.note("Hi there.")])
    ok.start(timeout:5) {events.append($0)}
    spin(1.6)
    precondition(events == [.found(answer:"Hi there.",topic:nil)] && !ok.running)
    // A note already on screen is ignored; the next new one is reported.
    events = []
    let (stale,_) = observer([.note("Old."),.note("Old."),.note("Old."),.note("New."),.note("New.")])
    stale.start(timeout:5) {events.append($0)}
    spin(2.0)
    precondition(events == [.found(answer:"New.",topic:nil)])
    // Timeout.
    events = []
    let (quiet,_) = observer([.blank])
    quiet.start(timeout:0.5) {events.append($0)}
    spin(1.2)
    precondition(events == [.timedOut])
    // Cancel stops scanning and reports once.
    events = []
    let (cancelled,count) = observer([.blank])
    cancelled.start(timeout:10) {events.append($0)}
    spin(0.5)
    cancelled.cancel()
    let scans = count()
    spin(0.6)
    precondition(events == [.cancelled] && count() == scans && !cancelled.running)
    cancelled.cancel()
    precondition(events == [.cancelled])
    // Neon A1: Skydive's overlay was gone (or Skydive not running) when listening
    // started, then the answer appears complete in its very first frames: found.
    func gapThenNote(skydiveRunning:Bool)->SetupObserver {
        // Five checks with no overlay (or no Skydive), then the finished note.
        var checks = 0
        return SetupObserver(scan:{ _,_,_ in
            checks += 1
            if checks <= 5 {throw CaptureIssue.noWindow}
            return Frame(ids:[1],replies:["Four."],regionCount:1)
        },skydive:{
            if skydiveRunning || checks >= 5 {return 4242}
            checks += 1
            return nil
        })
    }
    for running in [true,false] {
        events = []
        let gap = gapThenNote(skydiveRunning:running)
        gap.start(timeout:6) {events.append($0)}
        spin(3.4)
        precondition(events == [.found(answer:"Four.",topic:nil)],"a complete note after a verified gap is new (skydive running: \(running))")
    }
    // An unmarked overlay seen during the session makes a timeout read as the marker.
    let adapter = SetupObserverAdapter(observer:SetupObserver(scan:{ _,_,_ in Frame(ids:[1],regionCount:1)},skydive:{4242}),timeout:0.6)
    var problems:[TryItProblem?] = [], active:[Bool] = []
    adapter.activityChanged = {active.append($0)}
    adapter.start(onAnswer:{_ in},onTimeout:{problems.append($0)})
    spin(1.2)
    precondition(problems == [.noMarker] && active == [true,false],"unmarked overlay -> noMarker; activity reported")
    print("PASS setup observer: found, stale note ignored, timeout, cancel, note complete after a gap, unmarked overlay diagnosis")
}

// Per-app allowlist: a recorder like OBS can keep the mic open.
@MainActor
func micAllowListTests() {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let always = AlwaysOn(settings:settings,archive:HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults))
    let output = OutputInfo(uid:"HEADPHONES-UID",name:"Headphones",kind:.headphones)
    settings.approve(output)
    always.output = {output}
    // Signing teams as the code signature would report them.
    var teams:[pid_t:String] = [777_001:"TEAMS-TEAM",777_002:"ZOOM-TEAM",777_003:"IMPOSTOR"]
    always.team = {teams[$0]}
    let teamsCall = InputActivity.Entry(object:1,pid:777_001,bundle:"com.microsoft.teams2",capturing:true)
    let zoom = InputActivity.Entry(object:2,pid:777_002,bundle:"us.zoom.xos",capturing:true)
    var mic:[InputActivity.Entry] = [teamsCall]
    always.micEntries = {mic}
    // Not allowed yet: paused, with both actions offered.
    precondition(!always.automaticAllowed() && always.micBlockerBundle == "com.microsoft.teams2")
    var state = ServiceState(mode:.automatic)
    always.annotate(&state)
    precondition(state.label == "Automatic speech paused" && state.action == .allowMic && state.micAlways)
    precondition(state.actionTitle == "Allow anyway for this session" && state.explanation == "Microsoft Teams is using the microphone.")
    precondition(state.micBundle == "com.microsoft.teams2")
    // REV-06: the row named Teams, but Zoom took the mic before the click: nothing is allowed,
    // and the controls now name Zoom.
    mic = [zoom]
    always.alwaysAllowMic(bundle:state.micBundle)
    precondition(settings.micAllowed.isEmpty && always.micBlockerBundle == "us.zoom.xos","a stale row allows nothing")
    mic = [teamsCall]
    // Always allow: stored by bundle identifier and signing team, speaks while Teams captures.
    always.alwaysAllowMic(bundle:"com.microsoft.teams2")
    precondition(settings.micAllowedBundles == ["com.microsoft.teams2"] && settings.micAllowed.count == 1)
    precondition(defaults.stringArray(forKey:"autoStart.micAllowedApps") == ["com.microsoft.teams2"])
    precondition(defaults.dictionary(forKey:GeneralSettings.micAllowedTeamsKey) as? [String:String] == ["com.microsoft.teams2":"TEAMS-TEAM"])
    precondition(always.automaticAllowed() && always.micBlocker == nil)
    // A process that only claims the identifier (another signing team) still pauses.
    mic = [InputActivity.Entry(object:3,pid:777_003,bundle:"com.microsoft.teams2",capturing:true)]
    precondition(!always.automaticAllowed() && always.micBlockerBundle == "com.microsoft.teams2","identifier alone is not enough")
    // A call app not allowed, capturing at the same time, still pauses.
    mic = [teamsCall,zoom]
    precondition(!always.automaticAllowed() && always.micBlockerBundle == "us.zoom.xos")
    mic = [teamsCall]
    precondition(always.automaticAllowed())
    // The list survives a relaunch; Remove pauses again.
    let relaunched = GeneralSettings(defaults:defaults,login:FakeLogin())
    precondition(relaunched.micAllowed.map(\.bundle) == ["com.microsoft.teams2"])
    settings.removeMicApp("com.microsoft.teams2")
    precondition(settings.micAllowed.isEmpty && !always.automaticAllowed() && always.micBlocker != nil)
    precondition(defaults.object(forKey:GeneralSettings.micAllowedTeamsKey) == nil)
    // An entry saved by 1.0.0 (no team) keeps working, matched by bundle identifier alone, and
    // one for a helper's identifier covers that helper. A non-call app on the old list changes nothing.
    defaults.set(["com.obsproject.obs-studio","us.zoom.xos"],forKey:"autoStart.micAllowedApps")
    defaults.set(["com.obsproject.obs-studio":"OBS","us.zoom.xos":"zoom.us"],forKey:"autoStart.micAllowedNames")
    settings.reload()
    mic = [zoom,InputActivity.Entry(object:4,pid:777_004,bundle:"us.zoom.xos.helper",capturing:true)]
    teams[777_002] = "ANY"
    precondition(always.automaticAllowed() && settings.micAllowed.count == 2,"1.0.0 entries keep working")
    settings.removeMicApp("us.zoom.xos")
    settings.removeMicApp("com.obsproject.obs-studio")
    teams[777_002] = "ZOOM-TEAM"
    // No process API (two call apps running): nothing can be named, so nothing pauses, and
    // "Always allow" for an unnamed app adds nothing (round 2 verification).
    always.micEntries = {nil}
    precondition(always.automaticAllowed() && always.micBlocker == nil && always.callDetection == "unavailable")
    var unknown = ServiceState(mode:.automatic)
    always.annotate(&unknown)
    precondition(unknown.action != .allowMic)
    always.alwaysAllowMic(bundle:"")
    precondition(settings.micAllowed.isEmpty)

    // INS-02: the Settings footer's buttons act on what they were drawn with. The actions
    // are taken from the rendered state (Display.primaryAction(for:), as SettingsView
    // does), then the microphone changes hands before the click.
    let display = Display()
    always.connect(display)
    always.watcher.find = {SkydiveProcess(pid:4242,started:77)}
    always.watcher.refresh()
    var refreshed = 0
    always.host.refresh = {refreshed += 1}
    always.micEntries = {mic}
    mic = [teamsCall]
    _ = always.automaticAllowed()
    var drawn = ServiceState(mode:.automatic)
    always.annotate(&drawn)
    display.service = drawn
    let allowAlways = display.allowMicAlwaysAction(for:display.service)
    let allowSession = display.primaryAction(for:display.service)
    precondition(drawn.action == .allowMic && drawn.micBundle == "com.microsoft.teams2")
    mic = [zoom]
    _ = always.automaticAllowed()
    var now = ServiceState(mode:.automatic)
    always.annotate(&now)
    display.service = now // the newer state is what Settings shows next
    allowAlways()
    precondition(settings.micAllowed.isEmpty && always.micBlockerBundle == "us.zoom.xos","Always allow drawn for Teams never allows Zoom")
    allowSession()
    precondition(!always.automaticAllowed() && always.micBlockerBundle == "us.zoom.xos","Allow anyway drawn for Teams never lets Zoom through")
    // Drawn for the app that is still capturing: both work.
    display.allowMicAlwaysAction(for:display.service)()
    precondition(settings.micAllowedBundles == ["us.zoom.xos"] && always.automaticAllowed())
    settings.removeMicApp("us.zoom.xos")
    display.primaryAction(for:display.service)()
    precondition(always.automaticAllowed(),"the session allow for the call it named")
    precondition(refreshed > 0)
    print("PASS mic allowlist: allowed call app speaks (bundle and signing team), 1.0.0 entries kept, other call app still pauses, remove pauses again, relaunch keeps the list, Settings buttons act on the app they named (INS-02)")
}

@MainActor
func approvalTests() {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let login = FakeLogin()
    let settings = GeneralSettings(defaults:defaults,login:login)
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let always = AlwaysOn(settings:settings,archive:HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults))
    let headphones = OutputInfo(uid:"HP",name:"Headphones",kind:.headphones)
    let speakers = OutputInfo(uid:"SPK",name:"MacBook Pro Speakers",kind:.speaker)
    var output = headphones
    var running:SkydiveProcess? = SkydiveProcess(pid:4242,started:77)
    var overlay = false
    always.watcher.find = {running}
    always.locked = {false}
    always.output = {output}
    always.overlayVisible = {_ in overlay}
    always.micEntries = {[]}
    let host = HostLog()
    always.host = AlwaysOn.Host(
        monitoring:{(host.enabled,host.automatic)},
        watch:{host.enabled = true;host.automatic = false;host.log.append("watch");always.monitoringChanged(true,watching:true)},
        start:{host.enabled = true;host.automatic = $0;host.log.append("start \($0)");always.monitoringChanged(true)},
        stop:{host.enabled = false;host.automatic = false;host.log.append("stop");always.monitoringChanged(false)},
        setAutomatic:{host.automatic = $0;host.log.append("auto \($0)")},
        manual:{host.automatic = false;host.log.append("manual: \($0)")},
        stopAutomaticSpeech:{host.log.append("hush")})

    // Open at login before setup: the Settings switch cannot register it (SV-07).
    always.install()
    settings.setOpenAtLogin(true)
    precondition(login.registers == 0 && settings.openAtLogin == .off && !settings.setupComplete)
    defaults.set(true,forKey:SetupState.completedKey)
    always.defaultsChanged()
    precondition(settings.setupComplete && login.registers == 1)

    // First overlay on unapproved headphones: the question names them.
    overlay = true
    always.probeTick()
    precondition(always.overlayVerified() && always.prompt?.uid == "HP")
    var state = ServiceState(mode:.manual)
    always.annotate(&state)
    precondition(state.askOutputUID == "HP")
    // The route changes to speakers after the question was drawn: that click approves nothing.
    output = speakers
    always.approvePrompt(uid:"HP")
    precondition(!settings.isApproved("HP") && !settings.isApproved("SPK") && !host.automatic)
    precondition(always.prompt?.uid == "SPK" && always.prompt?.promptDetail == "People nearby will hear answers.","the question follows the new output")
    // INS-02: the Settings footer's Speak here button, taken from the state it was drawn
    // with (as SettingsView does), keeps naming headphones after the route moved to the
    // speakers: the click approves neither, and the question follows the new output.
    output = headphones
    always.outputChanged()
    let display = Display()
    always.connect(display)
    var drawn = ServiceState(mode:.manual)
    always.annotate(&drawn)
    display.service = drawn
    precondition(drawn.action == .approve && drawn.askOutputUID == "HP")
    let speakHere = display.primaryAction(for:display.service)
    output = speakers
    always.outputChanged()
    var now = ServiceState(mode:.manual)
    always.annotate(&now)
    display.service = now
    precondition(now.askOutputUID == "SPK")
    speakHere()
    precondition(!settings.isApproved("HP") && !settings.isApproved("SPK") && !host.automatic && always.prompt?.uid == "SPK","a stale Speak here approves nothing")
    output = headphones
    always.outputChanged()
    var again = ServiceState(mode:.manual)
    always.annotate(&again)
    display.service = again
    display.primaryAction(for:display.service)()
    precondition(settings.isApproved("HP") && host.automatic && always.prompt == nil,"drawn for the current output, it approves")

    // Remove the output in use in Settings > Playback while automatic audio plays:
    // the audio stops, automatic turns off and the question comes back (Neon A5).
    always.playback(.queued(Utterance(id:1,text:"Answer.",uuid:nil,automatic:true)))
    host.log = []
    settings.remove("HP")
    precondition(host.log.contains("hush") && !host.automatic && always.prompt?.uid == "HP","removal acts at once")
    always.playback(.ended(Utterance(id:1,text:"Answer.",uuid:nil,automatic:true),audible:true))
    always.approvePrompt(uid:"HP")
    precondition(host.automatic)

    // Automatic start turned off in Settings while automatic replies are live (SV-07).
    always.playback(.queued(Utterance(id:2,text:"Answer.",uuid:nil,automatic:true)))
    host.log = []
    settings.autoStart = false
    precondition(host.log == ["hush","manual: \(AlwaysOn.autoStartOffMessage)"] && !host.automatic && host.enabled,"manual now, monitoring stays on")
    always.playback(.ended(Utterance(id:2,text:"Answer.",uuid:nil,automatic:true),audible:true))
    // REV-01: no route change, approval change or setting change turns it back on.
    output = speakers
    always.outputChanged()
    output = headphones
    always.outputChanged()
    precondition(!host.automatic && always.prompt == nil,"route changes stay manual")
    settings.approve(OutputInfo(uid:"OTHER",name:"Studio Display",kind:.speaker))
    settings.remove("OTHER")
    precondition(!host.automatic && always.prompt == nil,"approval changes stay manual")
    settings.autoStart = true
    precondition(!host.automatic && always.prompt == nil,"turning the setting on again stays manual for this run")
    // Only the explicit start turns automatic speech on again.
    host.automatic = true
    always.userStartedAutomatic(on:headphones)

    // Unlock on a different, previously approved output: manual and asks; the earlier
    // output coming back resumes automatic (SV-02).
    settings.approve(speakers)
    host.automatic = true
    always.suspend()
    host.enabled = false;host.automatic = false
    output = speakers
    always.resume()
    precondition(host.enabled && !host.automatic && always.prompt?.uid == "SPK","speakers wait for a click")
    // Another route event on the same speakers changes nothing.
    always.outputChanged()
    precondition(!host.automatic && always.prompt?.uid == "SPK")
    output = headphones
    always.outputChanged()
    precondition(host.automatic && always.prompt == nil,"the earlier output resumes")

    // Started by hand before Skydive opened, then A -> B -> A (Neon A11).
    always.userTurnedOff()
    always.host.stop()
    running = nil
    always.watcher.refresh()
    host.enabled = true;host.automatic = true
    always.monitoringChanged(true)
    always.userStartedAutomatic(on:headphones)
    running = SkydiveProcess(pid:5000,started:1)
    always.watcher.refresh()
    host.automatic = false // the app switches to manual on the route change first
    output = OutputInfo(uid:"NEW",name:"USB Headset",kind:.headphones)
    always.outputChanged()
    precondition(always.prompt?.uid == "NEW","B asks")
    output = headphones
    always.outputChanged()
    precondition(host.automatic && always.prompt == nil,"A resumes")
    always.watcher.stop()
    always.monitoringChanged(false)

    // REV-03: manual mode started before Skydive runs, Skydive launches, lock, unlock on
    // an approved output: still manual, nothing speaks by itself.
    host.enabled = false;host.automatic = false
    running = nil
    always.watcher.start()
    always.userChoseManual()
    host.enabled = true
    always.monitoringChanged(true)
    running = SkydiveProcess(pid:6000,started:2)
    always.watcher.refresh()
    precondition(always.policy.latched(.manual),"the manual choice belongs to the new Skydive process")
    output = headphones
    always.suspend()
    host.enabled = false
    always.monitoringChanged(false)
    always.resume()
    precondition(host.enabled && !host.automatic && always.prompt == nil,"unlock stays manual")
    always.outputChanged()
    precondition(!host.automatic)
    // INS-07: Skydive quits without a lock: the manual session bound to it ends. The next
    // launch follows the preferences (automatic start on): a watch, then automatic replies
    // on the approved output.
    host.log = []
    running = nil
    always.watcher.refresh()
    precondition(host.log == ["stop"] && !host.enabled,"the manual session ended with its Skydive process")
    running = SkydiveProcess(pid:6001,started:3)
    always.watcher.refresh()
    precondition(host.log == ["stop","watch"])
    overlay = true
    always.probeTick()
    precondition(always.overlayVerified() && host.automatic && host.log.last == "start true","the next Skydive speaks automatically")
    // Automatic start turned off while live and on again in the same run: manual for that
    // run; Skydive quits and opens again: automatic again.
    settings.autoStart = false
    precondition(host.enabled && !host.automatic)
    settings.autoStart = true
    precondition(host.enabled && !host.automatic,"stays manual for this run (REV-01)")
    host.log = []
    running = nil
    always.watcher.refresh()
    precondition(host.log == ["stop"] && !host.enabled,"quitting ends that run's manual session")
    running = SkydiveProcess(pid:6002,started:4)
    always.watcher.refresh()
    always.probeTick()
    precondition(always.overlayVerified() && host.automatic,"manual did not outlive its process")

    // Opus round 3: automatic speech was heard on the headphones, the route moved to
    // unapproved speakers (paused, the question showing), the Mac locked there and woke on
    // the headphones: automatic again, no question.
    always.playback(.queued(Utterance(id:70,text:"Answer.",uuid:nil,automatic:true)))
    always.playback(.audible(Utterance(id:70,text:"Answer.",uuid:nil,automatic:true)))
    always.playback(.ended(Utterance(id:70,text:"Answer.",uuid:nil,automatic:true),audible:true))
    output = OutputInfo(uid:"DESK",name:"Desk Speakers",kind:.speaker)
    precondition(!settings.isApproved("DESK"))
    always.outputChanged()
    precondition(!host.automatic && always.prompt?.uid == "DESK")
    always.suspend()
    host.enabled = false;host.automatic = false
    always.monitoringChanged(false)
    output = headphones
    always.resume()
    precondition(host.enabled && host.automatic && always.prompt == nil,"back on the output it last spoke on")
    // Neon round 4: an audible event for a request that is no longer the current one, arriving
    // after the route moved to unapproved speakers, never makes those speakers the output
    // automatic speech resumes on: back on the headphones it resumes without a question.
    always.playback(.queued(Utterance(id:71,text:"Answer.",uuid:nil,automatic:true)))
    always.playback(.audible(Utterance(id:71,text:"Answer.",uuid:nil,automatic:true)))
    always.playback(.ended(Utterance(id:71,text:"Answer.",uuid:nil,automatic:true),audible:true))
    output = OutputInfo(uid:"DESK",name:"Desk Speakers",kind:.speaker)
    always.outputChanged()
    precondition(!host.automatic)
    always.playback(.audible(Utterance(id:70,text:"Answer.",uuid:nil,automatic:true)))
    always.suspend()
    host.enabled = false;host.automatic = false
    always.monitoringChanged(false)
    output = headphones
    always.resume()
    precondition(host.enabled && host.automatic && always.prompt == nil,"a stale audible event changes nothing")
    always.watcher.stop()
    always.monitoringChanged(false)
    print("PASS approvals: route change before the click, Remove while live, auto start off while live (REV-01), login before setup, unlock on another output, manual-before-launch output changes and lock (REV-03)")
}

// Call guard listeners and completeness (SV-05, Neon A6, Neon A10).
@MainActor
func callGuardTests() {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let input = InputActivity()
    input.offline = true
    let always = AlwaysOn(settings:settings,archive:HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults),input:input)
    always.watcher.find = {nil}
    let output = OutputInfo(uid:"HP",name:"Headphones",kind:.headphones)
    settings.approve(output)
    always.output = {output}
    // Process objects that cannot be read now either.
    always.micReadNow = {nil}
    var log:[String] = []
    always.host = AlwaysOn.Host(monitoring:{(true,true)},stopAutomaticSpeech:{log.append("hush")})
    always.install()
    // The silent watch (Skydive hidden) never listens to Core Audio.
    always.monitoringChanged(true,watching:true)
    precondition(!input.active,"no listeners while only watching")
    always.monitoringChanged(true)
    precondition(input.active,"live monitoring listens")
    // Turning the guard off and on in Settings stops and starts the listeners at once.
    settings.pauseForMic = false
    precondition(!input.active)
    // Turned on while automatic audio plays during a call: that audio stops now.
    always.playback(.queued(Utterance(id:1,text:"Answer.",uuid:nil,automatic:true)))
    input.simulate([InputActivity.Entry(object:7,pid:999_997,bundle:"us.zoom.xos",capturing:true)])
    settings.pauseForMic = true
    precondition(input.active && log == ["hush"] && always.micBlocker != nil,"enabling the guard during playback")
    // Allowing that app in Settings clears the pause immediately.
    settings.allowMicApp("us.zoom.xos",name:"zoom.us")
    precondition(always.micBlocker == nil && always.automaticAllowed())
    settings.removeMicApp("us.zoom.xos")
    precondition(always.micBlocker != nil)
    // An incomplete snapshot (one process unreadable) is not trusted for "no call", but with
    // nothing readable now either nothing can be named: no pause, shown as unavailable.
    input.simulate([],failures:1)
    precondition(always.automaticAllowed() && always.callDetection == "unavailable")
    // A fresh one-time read that works decides: a call app capturing pauses, only Skydive's
    // speech service does not.
    always.micReadNow = {[InputActivity.Entry(object:6,pid:999_989,bundle:"us.zoom.xos",capturing:true)]}
    precondition(!always.automaticAllowed() && always.micBlocker == "Zoom" && always.callDetection == "on")
    always.micReadNow = {[InputActivity.Entry(object:5,pid:5152,bundle:"com.apple.corespeechd",capturing:true)]}
    precondition(always.automaticAllowed() && always.micBlocker == nil,"a fresh read clears it")
    always.micReadNow = {nil}
    input.simulate([],listRead:false)
    precondition(always.automaticAllowed() && always.callDetection == "unavailable")
    input.simulate([])
    precondition(always.automaticAllowed() && always.callDetection == "on")
    precondition(InputActivity.complete(installed:true,listRead:true,failures:0) && !InputActivity.complete(installed:true,listRead:true,failures:2))
    // A capturing process without a bundle identifier (a daemon, a command-line tool) is not a call.
    precondition(MicGuard.blocker(snapshot:.init(entries:[InputActivity.Entry(object:9,pid:999_994,bundle:"",capturing:true)],complete:true),
                                  readNow:{nil},identity:{SkydiveProcess(pid:$0,started:0)}) == nil)
    // Suspension stops the listeners; Try it starts them on its own.
    always.suspend()
    precondition(!input.active)
    always.monitoringChanged(false)
    always.guideObserving(true)
    precondition(!input.active,"not while locked")
    always.monitoringChanged(true,watching:true)
    precondition(input.active,"Try it listens while the watch alone would not")
    always.guideObserving(false)
    precondition(!input.active)

    // REV-05: a capture the snapshot could read counts even when another process could
    // not be read and nothing is readable now (a meeting app on a non-default microphone).
    always.monitoringChanged(true)
    input.simulate([InputActivity.Entry(object:8,pid:999_996,bundle:"us.zoom.xos",capturing:true)],failures:1)
    precondition(input.state?.complete == false && input.state?.entries.count == 1,"complete and entries come from one snapshot")
    precondition(!always.automaticAllowed() && always.micBlockerBundle == "us.zoom.xos","a known capture in a partial snapshot blocks")
    input.simulate([InputActivity.Entry(object:8,pid:999_996,bundle:"us.zoom.xos",capturing:false)],failures:1)
    precondition(always.automaticAllowed(),"nothing known")
    // An empty bundle identifier never matches the allowed list or the call list (Neon P1a-5).
    precondition(CallApps.app(for:"") == nil && !settings.micAllows(bundle:"",team:{nil}))
    // The call list: calls, meetings and browsers pause; Skydive, ChatGPT, Apple's speech
    // services, Siri, recorders, streamers and dictation apps never do.
    for call in ["us.zoom.xos","com.apple.FaceTime","com.apple.avconferenced","com.apple.mobilephone","com.microsoft.teams2",
                 "com.google.Chrome.helper","com.google.Chrome","com.apple.WebKit.GPU","com.tinyspeck.slackmacgap.helper",
                 "com.hnc.Discord","net.whatsapp.WhatsApp","org.whispersystems.signal-desktop","US.ZOOM.XOS"] {
        precondition(CallApps.app(for:call) != nil,call)
    }
    for other in ["com.openai.sky.dive","com.openai.sky.dive.agent","com.openai.chat","com.openai.codex","com.apple.corespeechd",
                  "com.apple.SpeechRecognitionCore.speechrecognitiond","com.apple.Siri","com.apple.assistantd","com.apple.DictationIM",
                  "com.obsproject.obs-studio","com.superduper.superwhisper","com.example.dictation","com.electron.wispr-flow",
                  "com.apple.screencaptureui","us.zoom.xosx","com.google.Chromium"] {
        precondition(CallApps.app(for:other) == nil,other)
    }
    precondition(Set(CallApps.all.flatMap(\.ids).map {$0.lowercased()}).count == CallApps.all.flatMap(\.ids).count,"each identifier listed once")
    _ = MicGuard.anyInputRunning() // the install gate's device fallback (U52) reads this Mac's devices

    // Neon P1a-4: stopping on purpose (watch only, off, guard switched off and on while not
    // live) never shows a microphone pause, even with a call the fresh read names.
    always.micReadNow = {[InputActivity.Entry(object:6,pid:999_988,bundle:"us.zoom.xos",capturing:true)]}
    input.simulate([],failures:1)
    input.changed()
    precondition(always.micBlocker == "Zoom","live: the fresh read names the call")
    always.monitoringChanged(true,watching:true)
    input.changed() // a late report after the teardown
    precondition(always.micBlocker == nil && !input.active,"the watch alone shows no pause")
    always.monitoringChanged(false)
    input.changed()
    settings.pauseForMic = false
    settings.pauseForMic = true
    precondition(always.micBlocker == nil && !input.active,"Settings changes while not live show no pause")
    // Neon round 3: monitoring that stops while automatic audio is still marked as queued
    // stops the listeners and the fallback check too.
    always.monitoringChanged(true)
    input.simulate([],failures:1)
    always.micReadNow = {nil}
    always.playback(.queued(Utterance(id:40,text:"Answer.",uuid:nil,automatic:true)))
    precondition(input.active && always.fallbackRunning,"an incomplete snapshot during automatic audio: the fallback check runs")
    always.monitoringChanged(false)
    precondition(!input.active && !always.fallbackRunning && !always.automaticAudio,"stopping monitoring stops listening")
    always.playback(.ended(Utterance(id:40,text:"Answer.",uuid:nil,automatic:true),audible:false))
    always.watcher.stop()
    print("PASS call guard: listeners only while live, in Try it or during automatic audio, Settings changes apply at once, known captures count in partial snapshots, nothing unnamed pauses, identity-pinned exemption, no blocker while stopped")
}

/// Core Audio's process objects as the call guard sees them, with failures on demand.
/// Accessed from InputActivity's queue and the test, so every field is behind a lock.
final class FakeProcesses:@unchecked Sendable {
    private let lock = NSLock()
    private var _listAddFailures = 0, _listAdds = 0
    private var _objects:[AudioObjectID]? = []
    private var _inputAddFails = Set<AudioObjectID>()
    private var _capturing:[AudioObjectID:Bool] = [:]
    private var _pids:[AudioObjectID:pid_t] = [:]
    private var _bundle = "com.example.recorder"
    /// The bundle identifier every process reports (a recorder, not a call app, unless set).
    var bundleID:String {get {lock.withLock {_bundle}} set {lock.withLock {_bundle = newValue}}}
    private var listBlock:AudioObjectPropertyListenerBlock?
    private var inputBlocks:[AudioObjectID:AudioObjectPropertyListenerBlock] = [:]
    private var queue:DispatchQueue?
    var listAddFailures:Int {get {lock.withLock {_listAddFailures}} set {lock.withLock {_listAddFailures = newValue}}}
    var listAdds:Int {lock.withLock {_listAdds}}
    var objects:[AudioObjectID]? {get {lock.withLock {_objects}} set {lock.withLock {_objects = newValue}}}
    var inputAddFails:Set<AudioObjectID> {get {lock.withLock {_inputAddFails}} set {lock.withLock {_inputAddFails = newValue}}}
    func process(_ object:AudioObjectID,pid:pid_t,capturing:Bool) {lock.withLock {_pids[object] = pid;_capturing[object] = capturing}}
    func capture(_ object:AudioObjectID,_ on:Bool) {lock.withLock {_capturing[object] = on}}
    /// The process's input state can no longer be read (a Core Audio error).
    func captureUnreadable(_ object:AudioObjectID) {lock.withLock {_capturing[object] = nil}}
    var listInstalled:Bool {lock.withLock {listBlock != nil}}
    /// Core Audio reporting a list change or a process's input change, on the guard's queue.
    func listChanged() {
        if let block = lock.withLock({listBlock}) {fire(block)}
    }
    func inputChanged(_ object:AudioObjectID) {
        if let block = lock.withLock({inputBlocks[object]}) {fire(block)}
    }
    private func fire(_ block:@escaping AudioObjectPropertyListenerBlock) {
        let queue = lock.withLock {self.queue}
        var address = AudioObjectPropertyAddress()
        queue?.async {block(0,&address)}
    }
    var api:InputActivity.ProcessAPI {
        InputActivity.ProcessAPI(
            addListListener: { [self] queue,block in
                lock.withLock {
                    _listAdds += 1
                    if _listAddFailures > 0 {_listAddFailures -= 1;return false}
                    listBlock = block;self.queue = queue;return true
                }
            },
            removeListListener: { [self] _,_ in lock.withLock {listBlock = nil}},
            processes: { [self] in lock.withLock {_objects}},
            addInputListener: { [self] object,queue,block in
                lock.withLock {
                    if _inputAddFails.contains(object) {return false}
                    inputBlocks[object] = block;self.queue = queue;return true
                }
            },
            removeInputListener: { [self] object,_,_ in lock.withLock {inputBlocks[object] = nil}},
            capturing: { [self] object in lock.withLock {_capturing[object]}},
            pid: { [self] object in lock.withLock {_pids[object]}},
            bundle: { [self] _ in lock.withLock {_bundle}})
    }
}

// INS-03, INS-04: the real InputActivity against Core Audio calls that fail. A process-list
// listener that could not be installed is tried again; a process whose listener failed but
// whose capture flag was readable leaves the snapshot when it leaves the list, and a late
// callback for a process that already left is ignored. The conservative device fallback
// counts what it cannot read unless the device verifiably went away. Opus round 3: only
// Skydive's own process is exempt.
@MainActor
func callGuardFailureTests() {
    func settle(_ input:InputActivity,_ seconds:Double = 0.05) {input.flush();spin(seconds);input.flush()}
    // The list listener fails twice, then installs on a retry by itself.
    let fake = FakeProcesses()
    fake.listAddFailures = 2
    fake.objects = [10]
    fake.process(10,pid:9010,capturing:false)
    var changes = 0
    let input = InputActivity(api:fake.api,retryDelays:[0.05,0.05,0.05])
    input.changed = {changes += 1}
    input.start()
    settle(input,0.02)
    precondition(fake.listAdds >= 1 && (input.state == nil || fake.listAdds == 3),"not installed yet")
    var waited = 0.0
    while input.state == nil && waited < 2 {settle(input);waited += 0.05}
    precondition(fake.listAdds == 3 && fake.listInstalled && input.state?.complete == true,"installed on the second retry")
    precondition(changes > 0,"the guard hears that it is listening now")
    // Now a call starts in that process: the per-process listener reports it.
    fake.capture(10,true)
    fake.inputChanged(10)
    settle(input)
    precondition(input.state?.entries.first?.capturing == true)
    input.stop()
    settle(input)
    precondition(!fake.listInstalled && input.state == nil)

    // Neon audio 6: without a list listener no list change can ever restart the attempts, so
    // after the growing delays it keeps trying at a slow pace while the guard listens, and
    // installs once Core Audio lets it. Stopping ends the attempts.
    let stubborn = FakeProcesses()
    stubborn.listAddFailures = 100
    let quiet = InputActivity(api:stubborn.api,retryDelays:[0.02,0.02],keepTrying:0.1)
    quiet.start()
    settle(quiet,0.08)
    precondition(stubborn.listAdds == 3 && quiet.state == nil,"one install and two retries, then the slow pace: \(stubborn.listAdds)")
    settle(quiet,0.35)
    precondition(stubborn.listAdds >= 5 && quiet.state == nil,"still trying: \(stubborn.listAdds)")
    stubborn.listAddFailures = 0
    waited = 0
    while quiet.state == nil && waited < 2 {settle(quiet);waited += 0.05}
    precondition(quiet.state?.complete == true,"installed on a later attempt")
    quiet.stop()
    settle(quiet)
    let adds = stubborn.listAdds
    settle(quiet,0.3)
    precondition(stubborn.listAdds == adds && !stubborn.listInstalled,"stopping ends the attempts")
    // A change queued before stop() is never delivered as a fresh blocker.
    var late = 0
    let ending = FakeProcesses()
    ending.objects = [14]
    ending.process(14,pid:9014,capturing:false)
    let endingInput = InputActivity(api:ending.api,retryDelays:[60])
    endingInput.start()
    settle(endingInput)
    endingInput.changed = {late += 1}
    ending.capture(14,true)
    ending.inputChanged(14)
    endingInput.flush()
    endingInput.stop()
    spin(0.1)
    precondition(late == 0,"no change after stop: \(late)")

    // INS-04: process 11's listener cannot be installed, but its capture flag can be read:
    // it counts (incomplete snapshot). When it leaves the list it leaves the snapshot, even
    // though no listener of its own ever existed. Process 12 leaves too, and a late callback
    // from its old listener changes nothing.
    let departing = FakeProcesses()
    departing.objects = [11,12]
    departing.inputAddFails = [11]
    departing.process(11,pid:9011,capturing:true)
    departing.process(12,pid:9012,capturing:false)
    let guardInput = InputActivity(api:departing.api,retryDelays:[60])
    guardInput.start()
    settle(guardInput)
    guard let first = guardInput.state else {preconditionFailure("installed")}
    precondition(!first.complete && first.entries.contains {$0.object == 11 && $0.capturing},"a readable capture counts in an incomplete snapshot")
    departing.objects = []
    departing.listChanged()
    settle(guardInput)
    precondition(guardInput.state?.complete == true && guardInput.state?.entries.isEmpty == true,"both left: nothing stays behind")
    departing.capture(12,true)
    departing.inputChanged(12)
    settle(guardInput)
    precondition(guardInput.state?.entries.isEmpty == true,"a late callback for a process that left is ignored")
    guardInput.stop()
    settle(guardInput)

    // A process's listener failed once and works on the retry: the snapshot heals by itself.
    let healing = FakeProcesses()
    healing.objects = [13]
    healing.inputAddFails = [13]
    healing.process(13,pid:9013,capturing:false)
    let healed = InputActivity(api:healing.api,retryDelays:[0.05,0.05])
    healed.start()
    settle(healed)
    precondition(healed.state?.complete == false)
    healing.inputAddFails = []
    waited = 0
    while healed.state?.complete != true && waited < 2 {settle(healed);waited += 0.05}
    precondition(healed.state?.complete == true,"healed on a retry")
    healed.stop()
    settle(healed)

    // The fallback reads every device and counts what it cannot read (INS-03).
    var listed:[AudioDeviceID]? = [1,2]
    var streams:[AudioDeviceID:Int?] = [1:0,2:1]
    var running:[AudioDeviceID:Bool?] = [2:false]
    let reader = MicGuard.DeviceReader(devices:{listed},inputStreams:{streams[$0] ?? nil},running:{running[$0] ?? nil})
    precondition(!MicGuard.anyInputRunning(reader),"an output-only device and an idle microphone")
    running[2] = true
    precondition(MicGuard.anyInputRunning(reader),"a running microphone")
    running[2] = .some(nil)
    precondition(MicGuard.anyInputRunning(reader),"a running state that cannot be read counts")
    running[2] = false
    streams[2] = .some(nil)
    precondition(MicGuard.anyInputRunning(reader),"input streams that cannot be read count while the device is still listed")
    var reads = 0
    let leaving = MicGuard.DeviceReader(devices:{reads += 1;return reads == 1 ? [1,2] : [1]},inputStreams:{streams[$0] ?? nil},running:{running[$0] ?? nil})
    precondition(!MicGuard.anyInputRunning(leaving),"a device that verifiably went away does not count")
    listed = nil
    precondition(MicGuard.anyInputRunning(reader),"an unreadable device list counts")

    // Neon core 9: a headset or dock with a microphone reports running while Skydive Voice only
    // plays on it. That device counts only while one of its input streams is active.
    var active:Bool? = false
    let duplex = MicGuard.DeviceReader(devices:{[5]},inputStreams:{_ in 1},running:{_ in true},inputActive:{_ in active})
    precondition(!MicGuard.anyInputRunning(duplex,own:5),"Skydive Voice's own output on a headset")
    precondition(MicGuard.anyInputRunning(duplex,own:0) && MicGuard.anyInputRunning(duplex,own:6),"another device, or none of ours")
    active = true
    precondition(MicGuard.anyInputRunning(duplex,own:5),"the headset's microphone in use")
    active = nil
    precondition(MicGuard.anyInputRunning(duplex,own:5),"an input state that cannot be read counts")
    print("PASS call guard failures: listener installs retried and bounded, departed processes leave the snapshot, late callbacks ignored, unreadable devices count, own output on a headset ignored")
}

// SV-13, Neon A8: a warm automatic worker unloads five minutes after the overlay goes
// away, also when standby (metadata probe only) took over after ten seconds; a positive
// probe resets the absence. Opus L1: back from standby, a new answer in the first two
// frames is spoken and an old one is not.
@MainActor
func standbyLifetimeTests() {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let always = AlwaysOn(settings:settings,archive:HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults))
    var clock = 0.0, overlay = true, left = 0
    always.watcher.find = {SkydiveProcess(pid:4242,started:77)}
    always.locked = {false}
    always.clock = {clock}
    always.overlayVisible = {_ in overlay}
    always.host = AlwaysOn.Host(monitoring:{(true,true)})
    always.watcher.refresh()
    func run(probeBackAt back:Double?)->Double? {
        var lifetime = WorkerLifetime()
        always.absenceVerified = {lifetime.noWindow(at:$0,within:AlwaysOn.probeContinuity)}
        always.leftStandby = {left += 1}
        always.monitoringChanged(true)
        clock = 0
        precondition(lifetime.overlay(at:0,auto:true) == .warm)
        _ = lifetime.update(at:0,automatic:true,loaded:true,inUse:false)
        // The overlay closes: scans report it missing for the ten-second grace.
        overlay = false
        var t = 0.4
        while always.scanning {
            clock = t
            lifetime.noWindow(at:t)
            always.overlayAbsent()
            t += 0.4
        }
        // Standby: only the probe runs, every 1.5 s, while the worker idles.
        while t < 700 {
            clock = t
            if let back, abs(t - back) < 0.75 {
                overlay = true
                always.probeTick()
                precondition(always.scanning)
                _ = lifetime.overlay(at:t,auto:true)   // the capture path verifies a frame
                overlay = false
                while always.scanning {t += 0.4;clock = t;lifetime.noWindow(at:t);always.overlayAbsent()}
            }
            always.probeTick()
            if lifetime.update(at:t,automatic:true,loaded:true,inUse:false) == .unload {return t}
            t += 1.5
        }
        return nil
    }
    let unloaded = run(probeBackAt:nil)!
    precondition(unloaded > 299 && unloaded < 310,"unloaded \(unloaded) s after the overlay closed, not at the ten-minute fallback")
    let later = run(probeBackAt:150)!
    precondition(left >= 1 && later > 449 && later < 470,"a positive probe resets the absence: \(later)")
    always.monitoringChanged(false)
    always.watcher.stop()

    var g = ReplyGate()
    let old = Frame(ids:[1],replies:["Old note."],origins:["Old note.":[1]])
    let fresh = Frame(ids:[1],replies:["New note."],origins:["New note.":[1]])
    _ = g.read(Frame(ids:[1]),at:0)
    _ = g.read(old,at:0.2)
    precondition(g.read(old,at:0.4) == "Old note.")
    for t in stride(from:0.8,to:11,by:0.4) {g.overlayGone(at:t)}   // grace, then standby
    var without = g
    g.resumeFromStandby(at:40)
    _ = g.read(fresh,at:40.1)
    precondition(g.read(fresh,at:40.3) == "New note.","a new answer complete in the first frames is spoken")
    var restored = ReplyGate()
    _ = restored.read(Frame(ids:[1]),at:0)
    _ = restored.read(old,at:0.2)
    _ = restored.read(old,at:0.4)
    for t in stride(from:0.8,to:11,by:0.4) {restored.overlayGone(at:t)}
    restored.resumeFromStandby(at:40)
    _ = restored.read(old,at:40.1)
    precondition(restored.read(old,at:40.3) == nil,"an old note shown again stays silent")
    _ = without.read(fresh,at:40.1)
    precondition(without.read(fresh,at:40.3) == nil,"control: without resumeFromStandby the scan gap swallowed it")
    print("PASS standby: worker unloads five minutes after the overlay closes, probe resets absence, new note spoken after standby")
}

@MainActor
func alwaysOnTests() throws {
    policyTests()
    try controllerTests()
    approvalTests()
    callGuardTests()
    callGuardFailureTests()
    micAllowListTests()
    micGuardSpeechTests()
    try lastNoteTests()
    try troubleshootingRemovalTests()
    try audioRepairTests()
    staleNoteTests()
    standbyLifetimeTests()
    try topicTests()
    observerTests()
}
