import AppKit
import AVFoundation
import CoreAudio
import SwiftUI
import Carbon
import CryptoKit

func transportTests() throws {
    let player = Player()
    try player.offline()
    let seconds = (0..<240000).map { Float(sin(440.0 * Double($0) * Double.pi / 12000) * 0.08) }
    var done = 0
    try player.enqueue(seconds,last:false) {_ in fatalError("premature end")}
    let peak = try player.render(24)
    let position = player.position
    print("Initial render",peak,position)
    precondition(peak > 0.01 && (20000...30000).contains(position),"offline playback")
    player.pause(true)
    try player.enqueue(seconds,last:true) {_ in done += 1}
    _ = try player.render(8)
    precondition(player.position == position,"paused while buffering tail")
    player.rate = 1.5
    try player.seek(3)
    precondition(player.position == position+108000,"forward")
    try player.seek(-5)
    precondition(player.position == 0,"rewind")
    player.pause(false)
    let resumed = try player.render(24)
    print("Resumed",resumed,player.position)
    precondition(resumed > 0.01 && (31000...44000).contains(player.position),"speed and resume")
    try player.seek(15)
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.1))
    precondition(done == 1 && player.count == 0,"seek end")
    let domain = UUID().uuidString
    let defaults = UserDefaults(suiteName:domain)!
    defer { defaults.removePersistentDomain(forName:domain) }
    let prefs = Preferences(defaults:defaults)
    prefs.adjust(0.25)
    prefs.skip = 3
    prefs.placement = .right
    prefs.captions = false
    let again = Preferences(defaults:defaults)
    precondition(again.speed == 1.25 && again.skip == 3 && again.placement == .right && !again.captions)

    let legacy = UserDefaults(suiteName:domain+".v2")!
    defer {legacy.removePersistentDomain(forName:domain+".v2")}
    legacy.set(1.65,forKey:"speed")
    legacy.set(10,forKey:"skip")
    legacy.set("Top center",forKey:"placement")
    legacy.set(false,forKey:"pill")
    legacy.set(false,forKey:"captions")
    let oldKeys = Dictionary(uniqueKeysWithValues:(1...8).map { ($0,Chord(code:UInt32($0),modifiers:6144,name:"Key \($0)")) })
    let oldData = try JSONEncoder().encode(oldKeys)
    legacy.set(oldData,forKey:"shortcuts")
    let upgrade = Preferences(defaults:legacy)
    precondition(upgrade.appearance == .light && !upgrade.captions && !upgrade.pill && upgrade.placement == .top)
    precondition(upgrade.speed == 1.65 && upgrade.skip == 10 && !Controls().enabled)
    for theme in VoiceAppearance.allCases {
        upgrade.appearance = theme
        let next = Preferences(defaults:legacy)
        precondition(next.appearance == theme && next.speed == 1.65 && !next.captions && !next.pill && next.skip == 10 && next.placement == .top)
        precondition(legacy.data(forKey:"shortcuts") == oldData && Shortcuts.saved(in:legacy) == oldKeys)
    }
    let hash = SHA256.hash(data:Data(instructionText(compact:false).utf8)).map{String(format:"%02x",$0)}.joined()
    precondition(hash == "12ed29b10ddbdc4b9a0404cf7a42dd57404393d522762d7bedc113cc28fffecb")
    print("PASS exact v2 instruction, legacy settings and eight saved shortcuts")

    let frame = CGRect(x:-1920,y:35,width:1920,height:1000)
    let size = CGSize(width:326,height:90)
    for p in Placement.allCases {precondition(frame.contains(CGRect(origin:p.origin(size:size,in:frame),size:size)))}
    print("PASS offline PCM transport, settings persistence and display placement")
    try outputBindingTests()
    try hardwareOutputTests()
}

/// Core Audio's part for an offline Player (VERIFY-01): outputs known by stable UIDs, a default
/// output a test can move right after any read of it, and an engine output that follows the
/// default output until it is bound to a device, as AVAudioEngine's output does.
final class FakeOutputs {
    var defaultDevice:AudioDeviceID = 10
    var uids:[AudioDeviceID:String] = [10:"HEADSET-A",20:"SPEAKERS-B"]
    var refuseBind = false
    /// Runs after each read of the default output, with that read's number.
    var afterRead:(Int)->Void = {_ in}
    private(set) var reads = 0
    private(set) var binds:[AudioDeviceID] = []
    // Engines are kept, so a new engine never reuses an old one's identity.
    private var pinned:[(AVAudioEngine,AudioDeviceID)] = []
    var route:OutputRoute {
        OutputRoute(defaultDevice:{ [unowned self] in
            let device = self.defaultDevice, read = self.reads
            self.reads += 1
            self.afterRead(read)
            return device
        },uid:{ [unowned self] in self.uids[$0]})
    }
    var unit:OutputUnit {
        OutputUnit(device:{ [unowned self] engine in self.pinned.last {$0.0 === engine}?.1 ?? self.defaultDevice},
                   bind:{ [unowned self] engine,device in
            guard !self.refuseBind, self.uids[device] != nil else {return false}
            self.pinned.append((engine,device))
            self.binds.append(device)
            return true
        })
    }
    /// Every bound engine's output moved to `device` by itself.
    func moveBound(to device:AudioDeviceID) {pinned = pinned.map {($0.0,device)}}
}

/// A voice that returns a tone at once: ten seconds per chunk, a slower second chunk.
private final class Tone:VoiceBackend {
    var loaded = true
    func close() {}
    func load() throws {}
    func synthesize(_ text:String) throws -> [Float] {
        Thread.sleep(forTimeInterval:text.hasPrefix("And") ? 0.4 : 0.02)
        return (0..<240000).map {Float(sin(440.0 * Double($0) * Double.pi / 12000) * 0.08)}
    }
}

// VERIFY-01: the real playback controller and player (offline rendering, Core Audio played by
// FakeOutputs). A request is bound to the output that was the default when it started; a default
// that moves after the request's last check and before the engine starts plays nothing anywhere,
// in particular nothing on the new default. Manual playback still follows the current default at
// start; pause, resume, skip, 3x speed and an engine reconfiguration still work on a bound player.
func outputBindingTests() throws {
    let fake = FakeOutputs()
    let a = OutputTarget(device:10,uid:"HEADSET-A"), b = OutputTarget(device:20,uid:"SPEAKERS-B")
    let player = Player(unit:fake.unit,route:fake.route)
    try player.offline()
    let speech = Speech(player:player,makeWorker:{Tone()},route:fake.route)
    var events:[PlaybackEvent] = []
    speech.events = {events.append($0)}
    func heard(_ id:Int)->Bool {events.contains {if case let .audible(u) = $0 {return u.id == id};return false}}
    func endedUnheard(_ id:Int)->Bool {events.contains {if case let .ended(u,audible) = $0 {return u.id == id && !audible};return false}}
    func settle(_ seconds:Double = 0.15) {RunLoop.current.run(until:Date(timeIntervalSinceNow:seconds))}
    // As Companion.speak: bound to the default output now (to the clicked one with `required`).
    func speak(_ text:String,required:String? = nil)->Int? {
        guard let target = fake.route.target(fake.route.defaultDevice(),required:required) else {return nil}
        return speech.start(text,on:target) {_ in true}
    }
    // The default moves to B right after the request's own check of the first chunk (its second
    // read of the default output), before the engine starts.
    func moveAfterValidation() {
        let check = fake.reads + 1
        fake.afterRead = { read in if read == check {fake.defaultDevice = 20}}
    }

    // A fresh engine (its output follows the default): the request validated A, the default then
    // moved to B. Nothing is scheduled at all, never on B, nothing is bound, nothing is heard.
    moveAfterValidation()
    let raced = speak("Four.")!
    settle()
    precondition(player.scheduledOn.isEmpty && fake.binds.isEmpty,"nothing scheduled to the replacement output")
    // The request's own check passed (A); the player refused ("Check your audio output", where a
    // failed check would only have stopped it).
    precondition(fake.reads >= 2 && endedUnheard(raced) && !heard(raced) && !speech.playing && speech.status == "Check your audio output")
    // Positive control: the default stays A. Bound to A, played on A, rendered.
    fake.afterRead = {_ in}
    fake.defaultDevice = 10
    let one = speak("Four.")!
    settle()
    precondition(heard(one) && speech.output == a && fake.binds == [10] && player.scheduledOn == [10])
    let peak = try player.render(4)
    precondition(peak > 0.01,"audio on the bound output")
    speech.stop()
    // The same race with the engine already bound to A: the default check still fails closed.
    moveAfterValidation()
    let again = speak("Five.")!
    settle()
    precondition(endedUnheard(again) && player.scheduledOn == [10] && fake.binds == [10],"bound engine: nothing plays either")

    // Manual playback follows the current default at start: on B now. The engine left on A is
    // replaced (never re-pointed), the new one is bound to B; the speed carries over.
    fake.afterRead = {_ in}
    speech.rate = 3
    let earlier = player.scheduledOn.count
    let onB = speak("Six.")!
    settle()
    precondition(heard(onB) && speech.output == b && fake.binds == [10,20] && player.scheduledOn == [10,20])
    _ = try player.render(24)
    precondition((60000...85000).contains(player.position),"3x speed on the new engine")
    // Pause, skip back, resume, skip to the end: all on the bound output.
    speech.togglePause()
    let paused = player.position
    _ = try player.render(8)
    precondition(speech.paused && player.position == paused,"paused")
    speech.skip(-5)
    precondition(player.position == 0 && speech.playing,"rewind")
    speech.togglePause()
    let resumed = try player.render(8)
    precondition(resumed > 0.01 && (20000...30000).contains(player.position),"resumed at 3x")
    precondition(player.scheduledOn.dropFirst(earlier).allSatisfy {$0 == 20},"every buffer on B")
    speech.skip(80)
    settle(0.1)
    precondition(!speech.playing && events.last == .ended(Utterance(id:onB,text:"Six.",uuid:nil,automatic:false),audible:true))
    speech.rate = 1

    // The output's ID names another device by the time the player checks it (a reused
    // AudioDeviceID): refused. Reads: the target, the chunk's check, then the player's.
    let before = player.scheduledOn.count
    fake.defaultDevice = 10
    let check = fake.reads + 2
    fake.afterRead = { read in if read == check {fake.uids[10] = "OTHER"}}
    let reused = speak("Seven.")!
    settle()
    precondition(endedUnheard(reused) && player.scheduledOn.count == before && speech.status == "Check your audio output")
    fake.afterRead = {_ in}
    fake.uids[10] = a.uid
    // Core Audio refuses the binding: refused.
    fake.refuseBind = true
    let refused = speak("Eight.")!
    settle()
    precondition(endedUnheard(refused) && player.scheduledOn.count == before)
    fake.refuseBind = false

    // During playback the bound engine's output moves by itself: the next chunk is not scheduled.
    let moving = speak("Nine is the answer. And here is the rest of it.")!
    settle()
    precondition(heard(moving) && speech.playing && player.scheduledOn.last == 10)
    let scheduled = player.scheduledOn.count
    fake.moveBound(to:20)
    settle(0.5)
    precondition(!speech.playing && player.scheduledOn.count == scheduled && speech.status == "Check your audio output","the next chunk is refused")
    // The default output changes during playback: the next chunk's check stops it.
    fake.defaultDevice = 10
    let routed = speak("Ten is the answer. And here is the rest of it.")!
    settle()
    precondition(heard(routed) && player.scheduledOn.last == 10)
    let count = player.scheduledOn.count
    fake.defaultDevice = 20
    settle(0.5)
    precondition(!speech.playing && player.scheduledOn.count == count,"nothing more after the route change")
    fake.defaultDevice = 10

    // The engine reconfigures under a bound request: the request ends; the next one binds again and plays.
    let first = speak("Eleven.")!
    settle()
    precondition(heard(first) && speech.playing)
    player.simulateConfigurationChange()
    settle(0.1)
    precondition(!speech.playing && player.count == 0,"an interrupted engine ends playback")
    let next = speak("Twelve.")!
    settle()
    precondition(heard(next) && player.scheduledOn.last == 10)
    let recovered = try player.render(4)
    precondition(recovered > 0.01,"plays again after the reconfiguration")
    speech.stop()
    print("PASS playback bound to the request's output: a default that moves before the engine starts plays nothing, never on the new output; Replay follows the current default; pause, skip, 3x and a reconfiguration still work (VERIFY-01)")
}

// VERIFY-01 against Core Audio itself, never starting an engine (no audio): a new engine's output
// is on the default output and binds to it; the app's player refuses, before anything starts, an
// output whose UID does not match, an output that is not the default, and a request with none.
func hardwareOutputTests() throws {
    let system = outputDevice()
    guard system != 0, let uid = OutputIdentity.uid(system) else {
        print("SKIP hardware output binding: this Mac has no default output")
        return
    }
    let engine = AVAudioEngine()
    precondition(OutputUnit.hardware.device(engine) == system,"a new engine's output is on the default output")
    precondition(OutputUnit.hardware.bind(engine,system) && OutputUnit.hardware.device(engine) == system,"bound to it")
    let silence:[Float] = [0,0,0]
    for target in [OutputTarget(device:system,uid:uid+"-OTHER"),OutputTarget(device:0x7fff_fff0,uid:uid),nil] {
        let player = Player()
        player.output = target
        do {
            try player.enqueue(silence,last:true) {_ in}
            preconditionFailure("refused before the engine starts")
        } catch {}
        player.stop()
    }
    print("PASS the app's output unit: a new engine is on the default output and binds to it; a wrong UID, another device or no output is refused before anything starts (VERIFY-01)")
}

@MainActor
func snapshots() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let domain = UUID().uuidString
    let defaults = UserDefaults(suiteName:domain)!
    defer {defaults.removePersistentDomain(forName:domain)}
    let prefs = Preferences(defaults:defaults)
    let keys = Shortcuts(defaults:defaults)
    let display = Display()
    let icon = NSImage(contentsOfFile:"Assets/AppIcon.icns")!
    let general = GeneralSettings(defaults:defaults,login:FakeLogin())
    prefs.speed = 1.25
    display.status = "Kokoro ready"
    let folder = URL(fileURLWithPath:".build/snapshots",isDirectory:true)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    func save<V:View>(_ root:V,_ title:String, dark:Bool = false) throws {
        let host = NSHostingView(rootView:root)
        let window = NSWindow(contentRect:.zero,styleMask:.borderless,backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.layoutIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
        host.cacheDisplay(in:host.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(title+".png"))
        print(title,host.bounds)
    }
    var calls:[String] = []
    display.auto = {calls.append("change")}
    display.retry = {calls.append("retry")}
    display.permission = {calls.append("allow")}
    display.copy = {calls.append($0 ? "compact" : "standard")}
    let cases:[(ServiceState,String,NextAction,String)] = [
        (.init(),"Monitoring off",.start,"change"),
        (.init(mode:.manual,detail:"Watching Skydive"),"Manual playback",.start,"change"),
        (.init(mode:.automatic,detail:"Waiting for Skydive"),"Automatic replies on",.manual,"change"),
        (.init(failure:.permission),"Screen Recording needed",.access,"allow"),
        (.init(failure:.output),"Check your audio output",.retry,"retry"),
        (.init(mode:.automatic,failure:.voice,detail:VoiceIssue.missing.rawValue),"Voice unavailable",.retry,"retry"),
        (.init(failure:.output,failedAutomaticStart:true),"Check your audio output",.tryAuto,"change")
    ]
    for (i,(state,label,action,callback)) in cases.enumerated() {
        display.service = state
        precondition(state.label == label && state.action == action && state.canDisable == [1,2,5].contains(i))
        display.primaryAction(for:display.service)()
        precondition(calls == [callback])
        calls.removeAll()
        prefs.appearance = i % 2 == 0 ? .light : .dark
        let view = SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:0,general:general)
        try save(view.frame(width:542,height:652),"state\(i)",dark:i%2 == 1)
    }
    display.copy(false)
    precondition(calls == ["standard"])
    let demo = Chord(code:UInt32(kVK_ANSI_X),modifiers:UInt32(controlKey | optionKey | shiftKey | cmdKey),name:"⌃⌥⇧⌘X")
    defaults.set(try JSONEncoder().encode([Int:Chord]()),forKey:"shortcuts")
    keys.install()
    keys.assign(demo,to:.pause)
    for dark in [false,true] {
        prefs.appearance = dark ? .dark : .light
        let tag = dark ? "dark" : "light"
        display.service = .init()
        for (i,section) in ["playback","shortcuts","setup"].enumerated() {
            let root = SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:i,general:general).frame(width:542,height:652)
            try save(root,tag+"-"+section,dark:dark)
            if i == 0 {
                try save(root.environment(\.voiceHighContrast,true),tag+"-contrast",dark:dark)
            }
        }
        display.text = "You’ll find the download button in the upper right, next to Share."
        display.buffered = true
        display.progress = 0.44
        let pill = VoicePill(prefs:prefs,display:display)
        try save(pill,tag+"-pill",dark:dark)
        try save(VStack(spacing:0) {
            pill.padding(10).background(.white)
            pill.padding(10).background(.black)
            pill.padding(10).background(.pink)
            pill.padding(10).background {
                Canvas {ctx,size in
                    for x in stride(from:0,to:Int(size.width),by:8) {
                        ctx.fill(Path(CGRect(x:x,y:0,width:8,height:Int(size.height))),with:.color(x%16 == 0 ? .yellow : .blue))
                    }
                }
            }
            pill.environment(\.voiceSolid,true).padding(10).background(.green)
            pill.environment(\.voiceHighContrast,true).padding(10).background(.orange)
        },tag+"-matrix",dark:dark)
        display.text = ""
    }
    try notePillSnapshots(save:{try save($0,$1,dark:$2)})
    keys.problem = "This shortcut is unavailable. Choose a different shortcut."
    let short = SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:1,general:general)
    try save(short.frame(width:542,height:460),"conflict",dark:true)
    print("PASS seven states, callback selection, setup, shortcut conflict and appearance previews")
    keys.problem = ""
    try extraSnapshots(prefs:prefs,display:display,keys:keys,icon:icon)
    try updateSnapshots(prefs:prefs,display:display,keys:keys,icon:icon)
    let window = PreferencesWindow(prefs,display,keys,general:general)
    precondition(window.contentView!.frame.width >= 478 && window.contentView!.frame.height >= 580)
    let panel = VoicePanel()
    precondition(!panel.canBecomeKey && !panel.canBecomeMain && panel.styleMask.contains(.nonactivatingPanel))
    let chord = demo
    precondition(keys.keys[VoiceAction.pause.id] == chord)
    keys.assign(chord,to:.back)
    precondition(keys.keys[VoiceAction.back.id] == nil && !keys.problem.isEmpty)
    keys.assign(nil,to:.pause)
    precondition(keys.keys.isEmpty)
    print("PASS nonactivating panel, shortcut assignment, collision and clearing")
}


func offlineKokoro() throws {
    _ = verifiedBenchModels()
    try workerHomeRedirectCheck()
    let worker = testKokoro()
    defer {worker.close()}
    try worker.load()
    let audio = try worker.synthesize("This is a local test of the voice controls on this Mac.")
    let player = Player()
    try player.offline()
    player.rate = 1.25
    try player.enqueue(audio,last:true) {_ in}
    let peak = try player.render(20)
    player.pause(true)
    try player.seek(-5)
    player.rate = 1.6
    player.pause(false)
    let after = try player.render(20)
    player.stop()
    precondition(peak > 0.001 && after > 0.001)
    print("PASS real Kokoro worker through offline time pitch, pause and rewind")
}
