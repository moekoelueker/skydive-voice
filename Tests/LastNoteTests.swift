import AppKit
import SwiftUI

// Fix round 2: skipped answers are visible (LastNote, Opus F1, the owner's field test), a held
// answer plays after the output's OK (Opus F3), and the echo guard pauses for a minute only (F4).

@MainActor
func lastNoteTests() throws {
    // What a note that did not parse is. Only the kind leaves the reader.
    precondition(BubbleReader.classify("Voice reply: Two plus") == .partial)
    precondition(BubbleReader.classify("Topic: Math\nVoice reply: Two plus") == .partial)
    precondition(BubbleReader.classify("Voice reply: Your code is 123456 789. End reply.") == .filtered)
    precondition(BubbleReader.classify("[[See https://example.com]]") == .filtered)
    precondition(BubbleReader.classify("The capital of France is Paris.") == .unmarked)
    precondition(BubbleReader.classify("Topic: Travel\nThe capital of France is Paris.") == .unmarked)
    for other in ["", "Done", "Working on it now please", "Opening Safari for you now", "Ask anything", "Listening to you now..."] {
        precondition(BubbleReader.classify(other) == .other, other)
    }

    // The gate counts each unparsed note once, after two reads in a row, and never one that was
    // already on screen when monitoring started (the silent baseline).
    var gate = ReplyGate()
    gate.arm()
    var old = Frame(ids:[1])
    old.unmarked = ["An old answer that was already there."]
    _ = gate.read(old,at:0)
    _ = gate.read(old,at:0.2)
    precondition(gate.skipped.isEmpty,"already on screen: known, not counted")
    var fresh = Frame(ids:[1])
    fresh.unmarked = ["The capital of France is Paris."]
    _ = gate.read(fresh,at:0.4)
    precondition(gate.skipped.isEmpty,"one read is not enough")
    _ = gate.read(fresh,at:0.6)
    precondition(gate.skipped == [.unmarked],"two reads in a row: counted")
    _ = gate.read(fresh,at:0.8)
    precondition(gate.skipped.isEmpty,"counted once")
    var refused = Frame(ids:[1])
    refused.filtered = ["Voice reply: Your code is 123456 789. End reply."]
    _ = gate.read(refused,at:1.0)
    _ = gate.read(refused,at:1.2)
    precondition(gate.skipped == [.filtered])
    gate.arm()
    _ = gate.read(fresh,at:5)
    _ = gate.read(fresh,at:5.2)
    precondition(gate.skipped.isEmpty,"a note seen before a suspension is not new")
    // A baseline answer is accepted silently, and the gate says so.
    var silent = ReplyGate()
    silent.arm()
    let marked = Frame(ids:[1],replies:["It is blue."])
    _ = silent.read(marked,at:0)
    precondition(silent.read(marked,at:0.2) == nil && silent.silenced && silent.accepted == ["It is blue."])

    // Opus F2 / Neon core 2: an answer still arriving when monitoring armed is new when it
    // completes, and an overlay that newly appeared arms without the silent baseline. An answer
    // complete on screen at a manual start or unlock stays silent.
    var streamed = ReplyGate()
    streamed.arm()
    var arriving = Frame(ids:[1])
    arriving.partial = true
    arriving.occupied = true
    arriving.fingerprint = 1
    // More of it has arrived: different pixels (round 4: identical partial frames do not count).
    var more = arriving
    more.fingerprint = 2
    _ = streamed.read(arriving,at:0)
    _ = streamed.read(more,at:0.2)
    let done = Frame(ids:[1],replies:["Two plus two is four."])
    _ = streamed.read(done,at:0.4)
    precondition(streamed.read(done,at:0.6) == "Two plus two is four.","the streamed first answer is spoken")
    var restored = ReplyGate()
    restored.arm()
    _ = restored.read(done,at:0)
    precondition(restored.read(done,at:0.2) == nil && restored.silenced,"complete at arm: silent baseline")
    var newOverlay = ReplyGate()
    newOverlay.armFresh(at:0)
    _ = newOverlay.read(done,at:0)
    precondition(newOverlay.read(done,at:0.2) == "Two plus two is four.","newly appeared overlay: spoken")
    // Neon core 1: Skydive recreates its overlay window (a new window ID): the old note's window
    // no longer exists, so the same answer later is new. On a display that is only off (the
    // window still exists), it stays known.
    var recreated = ReplyGate()
    recreated.arm()
    var empty = Frame(ids:[1])
    empty.existing = [1]
    _ = recreated.read(empty,at:0)
    _ = recreated.read(empty,at:0.2)
    var yes = Frame(ids:[1],replies:["Yes."])
    yes.existing = [1]
    _ = recreated.read(yes,at:0.4)
    precondition(recreated.read(yes,at:0.6) == "Yes.")
    var replaced = Frame(ids:[2])
    replaced.existing = [2]
    for i in 0..<8 {_ = recreated.read(replaced,at:0.8+Double(i)*0.2)}
    var again = Frame(ids:[2],replies:["Yes."])
    again.existing = [2]
    _ = recreated.read(again,at:2.6)
    precondition(recreated.read(again,at:2.8) == "Yes.","the same answer in a recreated overlay is new")
    var offDisplay = ReplyGate()
    offDisplay.arm()
    _ = offDisplay.read(empty,at:0)
    _ = offDisplay.read(empty,at:0.2)
    _ = offDisplay.read(yes,at:0.4)
    precondition(offDisplay.read(yes,at:0.6) == "Yes.")
    var otherScreen = Frame(ids:[2])
    otherScreen.existing = [1,2]
    for i in 0..<8 {_ = offDisplay.read(otherScreen,at:0.8+Double(i)*0.2)}
    var back = Frame(ids:[1,2],replies:["Yes."])
    back.existing = [1,2]
    back.origins = ["Yes.":[1]]
    _ = offDisplay.read(back,at:2.6)
    precondition(offDisplay.read(back,at:2.8) == nil,"a window that still exists keeps its note known")
    // The log: a reason and a time only; the one-time unmarked note after two in a row.
    let log = NoteLog()
    var clock = Date(timeIntervalSince1970:1_800_000_000)
    log.now = {clock}
    let record = UUID()
    precondition(!log.skipped(.unmarked) && log.last?.reason == .unmarked)
    log.marked()
    precondition(!log.skipped(.unmarked),"a marked answer in between starts the count over")
    precondition(log.skipped(.unmarked),"the second in a row")
    precondition(!log.skipped(.unmarked),"only once per session")
    log.sessionEnded()
    precondition(!log.skipped(.unmarked) && log.skipped(.unmarked),"a new Skydive session may say it again")
    precondition(!log.skipped(.call,record:record) && log.reason(for:record) == .call)
    clock = clock.addingTimeInterval(60)
    log.spoken(record:nil)
    precondition(log.last == LastNote(at:clock,outcome:.spoken) && log.reason(for:record) == .call)
    precondition(log.historyLabel(spoken:false,record:record) == "Not spoken, during a call" && log.historyLabel(spoken:true,record:record) == "Spoken")
    log.forget(record)
    precondition(log.reason(for:record) == nil && log.historyLabel(spoken:false,record:record) == "Not spoken")
    let help = TroubleshootingModel.answerRow(LastNote(at:clock,outcome:.skipped(.call)))
    precondition(!help.ok && help.detail.contains("not spoken") && help.detail.contains("call"),"never green while answers are skipped")
    precondition(TroubleshootingModel.answerRow(LastNote(at:clock,outcome:.spoken)).ok && TroubleshootingModel.answerRow(nil).ok)
    var d = Diagnostics()
    d.lastNote = LastNote(at:clock,outcome:.skipped(.heldForOutput))
    d.outputName = "Private Headphones Name"
    d.outputApproved = false
    precondition(d.text.contains("last answer: not spoken (heldForOutput)") && !d.text.contains("Private Headphones Name"),"reason only")
    for reason in SkipReason.allCases {
        precondition(!reason.explanation.contains("—") && !reason.short.isEmpty)
    }

    // The controller: why each answer was not spoken, on the pill, with one action.
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let always = AlwaysOn(settings:settings,archive:HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults))
    always.skips = NoteLog()
    var time = 100.0
    always.clock = {time}
    let speakers = OutputInfo(uid:"SPK",name:"Desk Speakers",kind:.speaker)
    always.output = {speakers}
    always.micEntries = {[]}
    var shown:[PillNote?] = []
    var played:[Double] = []
    var automatic = false
    always.host = AlwaysOn.Host(monitoring:{(true,automatic)},setAutomatic:{automatic = $0},
                                note:{shown.append($0)},playRecent:{played.append($0)})
    // Not approved yet: the answer waits, the pill offers to speak on this output.
    precondition(always.automaticBlock() == .heldForOutput && !always.automaticAllowed())
    always.offerPrompt()
    always.skipped(.heldForOutput,record:record,recent:42)
    guard case let .speak(uid,name)?? = shown.last?.map(\.action) else {preconditionFailure("speak action")}
    precondition(uid == "SPK" && name == "Desk Speakers" && shown.last??.actionTitle == "Speak on Desk Speakers")
    precondition(shown.last??.message.contains("People nearby will hear answers.") == true)
    precondition(PillNote(id:9,message:"",action:.speak(uid:"X",name:"MacBook Pro Speakers")).actionTitle == "Speak here","a long name is not cut off")
    // Opus F3: the OK within 30 seconds plays the held answer.
    time += 12
    always.approvePrompt(uid:"SPK")
    precondition(played == [42] && automatic && settings.isApproved("SPK"),"the held answer plays after the OK")
    // A held answer older than 30 seconds does not.
    settings.remove("SPK")
    always.offerPrompt()
    always.skipped(.heldForOutput,recent:43)
    time += 31
    always.approvePrompt(uid:"SPK")
    precondition(played == [42],"too old to play")
    // A call: the answer is in Recent answers; Replay is offered.
    always.micEntries = {[InputActivity.Entry(object:1,pid:999_123,bundle:"us.zoom.xos",capturing:true)]}
    precondition(always.automaticBlock() == .call)
    always.skipped(.call,recent:50)
    precondition(shown.last??.action == .replay(50) && shown.last??.actionTitle == "Replay")
    always.micEntries = {[]}
    precondition(always.automaticBlock() == nil && always.automaticAllowed())
    // The echo guard: Resume. A refused answer: no action. One unmarked note: no pill.
    always.skipped(.echo,recent:51)
    precondition(shown.last??.action == .resume)
    always.skipped(.filtered)
    precondition(shown.last??.action == nil && shown.last??.message.contains("code, password or link") == true)
    let count = shown.count
    always.skipped(.unmarked)
    precondition(shown.count == count,"one unmarked note shows nothing")
    always.skipped(.unmarked)
    precondition(shown.last??.action == .copyInstruction && shown.last??.message.hasPrefix("Skydive isn’t marking its answers.") == true)
    // Something plays: the note gives way.
    always.playback(.queued(Utterance(id:7,text:"Answer.",uuid:record,automatic:true)))
    precondition(shown.last! == nil)
    always.playback(.audible(Utterance(id:7,text:"Answer.",uuid:record,automatic:true)))
    precondition(always.skips.last?.outcome == .spoken)
    // Baseline answers in automatic mode say so, with Replay.
    var baseline = ReplyGate()
    baseline.arm()
    _ = baseline.read(marked,at:0)
    _ = baseline.read(marked,at:0.2)
    always.noteRead(baseline,record:nil,automatic:true)
    precondition(shown.last??.message.contains("already on screen") == true && always.skips.last?.reason == .baseline)
    always.noteRead(baseline,record:nil,automatic:false)
    // History deletion forgets the reason.
    always.skipped(.call,record:record,recent:60)
    always.forget(record)
    precondition(always.skips.reason(for:record) == nil)
    // Astra 2: a deleted answer leaves Recent answers and open menus, and stops if it plays;
    // Clear all drops every Recent answer. The gate keeps its digests.
    var forgotten:[(Set<Double>?,Bool)] = []
    always.host.forgotten = {forgotten.append(($0,$1))}
    defaults.set(true,forKey:SetupState.completedKey)
    let secret = always.record("A secret answer.",topic:nil,recentTime:70)!
    let other = always.record("Another answer.",topic:nil,recentTime:71)!
    always.forget(secret)
    precondition(forgotten.count == 1 && forgotten[0].0 == [70] && !forgotten[0].1)
    precondition(always.entry(forRecent:70) == nil && always.entry(forRecent:71) == other)
    always.playback(.queued(Utterance(id:8,text:"Another answer.",uuid:other,automatic:false)))
    always.forget(other)
    precondition(forgotten.count == 2 && forgotten[1].0 == [71] && forgotten[1].1,"stops while it plays")
    always.clearHistory()
    precondition(forgotten.count == 3 && forgotten[2].0 == nil)
    var recentGate = ReplyGate()
    recentGate.arm()
    let none = Frame(ids:[1])
    _ = recentGate.read(none,at:0)
    _ = recentGate.read(none,at:0.2)
    let first = Frame(ids:[1],replies:["First answer."])
    _ = recentGate.read(first,at:0.4)
    precondition(recentGate.read(first,at:0.6) == "First answer.")
    let second = Frame(ids:[1],replies:["Second answer."])
    _ = recentGate.read(second,at:0.8)
    precondition(recentGate.read(second,at:1.0) == "Second answer.")
    recentGate.forgetRecent([0.6])
    precondition(recentGate.recent.map(\.0) == ["Second answer."])
    _ = recentGate.read(first,at:1.2)
    precondition(recentGate.read(first,at:1.4) == nil,"a deleted note still on screen is not new")
    recentGate.forgetRecent(nil)
    precondition(recentGate.recent.isEmpty)
    // Neon core 3: a failed Open at login switch stays explained after the refresh.
    let login = FakeLogin()
    let loginSettings = GeneralSettings(defaults:defaults,login:login,needsMove:{false})
    login.refuses = true
    loginSettings.setOpenAtLogin(true)
    precondition(loginSettings.loginProblem.hasPrefix("Could not turn this on") && loginSettings.openAtLogin == .off)
    loginSettings.refreshLogin()
    precondition(!loginSettings.loginProblem.isEmpty,"a refresh keeps the problem")
    login.refuses = false
    loginSettings.setOpenAtLogin(true)
    precondition(loginSettings.loginProblem.isEmpty && loginSettings.openAtLogin == .on)
    login.stuck = true
    loginSettings.setOpenAtLogin(false)
    precondition(loginSettings.loginProblem.hasPrefix("Could not turn this off"),"an unregister error is shown too")
    login.stuck = false
    login.status = .notRegistered
    loginSettings.refreshLogin()
    precondition(loginSettings.loginProblem.isEmpty,"cleared once macOS shows it off")
    // Neon core 5: only a visible, non-empty window at the overlay layer counts as the overlay.
    func row(_ layer:Int,alpha:Double = 1,width:Double = 300,height:Double = 80,pid:Int32 = 77)->[String:Any] {
        [kCGWindowOwnerPID as String:pid,kCGWindowLayer as String:layer,kCGWindowAlpha as String:alpha,
         kCGWindowBounds as String:CGRect(x:0,y:0,width:width,height:height).dictionaryRepresentation as NSDictionary]
    }
    precondition(Identity.overlayWindow(row(102),pid:77))
    precondition(!Identity.overlayWindow(row(102),pid:78) && !Identity.overlayWindow(row(101),pid:77))
    precondition(!Identity.overlayWindow(row(102,alpha:0),pid:77) && !Identity.overlayWindow(row(102,width:0,height:0),pid:77))
    // Neon core 4: ChatGPT installed for one user is a known place too.
    precondition(Identity.knownPaths.contains {$0.hasSuffix("/Applications/ChatGPT.app/Contents/Resources/Skydive.app/Contents/MacOS/Skydive") && $0.hasPrefix(NSHomeDirectory())})
    // Neon core 9: Settings follows update switches Sparkle changed itself.
    let updateDefaults = UserDefaults(suiteName:"skydivevoice.tests.\(UUID().uuidString)")!
    let updatePrefs = UpdatePreferences(defaults:updateDefaults,info:[:])
    let synced = GeneralSettings(defaults:defaults,login:FakeLogin(),needsMove:{false},updates:updatePrefs)
    let revision = synced.updatesRevision
    let flipped = !synced.checkDaily
    updateDefaults.set(flipped,forKey:UpdateStore.checksKey)
    synced.reload()
    precondition(synced.checkDaily == flipped && synced.updatesRevision == revision + 1)
    // Neon UI 4: a long answer never pushes the pill's controls off screen; progress stays in its track.
    precondition(VoicePill.clamped(.nan) == 0 && VoicePill.clamped(-1) == 0 && VoicePill.clamped(3) == 1 && VoicePill.clamped(0.4) == 0.4)
    let pillPrefs = Preferences(defaults:defaults)
    let pillDisplay = Display()
    func height(_ text:String)->CGFloat {
        pillDisplay.text = text
        let host = NSHostingView(rootView:VoicePill(prefs:pillPrefs,display:pillDisplay))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }
    let short = height("Two plus two is four.")
    let long = height(String(repeating:"A long answer that keeps going well past what fits. ",count:60))
    precondition(long < short + 6*24 && long < 320,"at most six caption lines: \(short) \(long)")
    print("PASS skipped answers: unparsed notes classified and counted once, reasons for Help, diagnostics and History, one pill each with its action, held answer plays after the OK within 30 s (Opus F1, F3)")
}

@MainActor
func notePillSnapshots(save:(AnyView,String,Bool) throws -> Void) throws {
    let defaults = UserDefaults(suiteName:"skydivevoice.tests.\(UUID().uuidString)")!
    let prefs = Preferences(defaults:defaults)
    let display = Display()
    let notes = [
        PillNote(id:1,message:"Skydive isn’t marking its answers. A ChatGPT update may have reset its custom instructions.",action:.copyInstruction),
        PillNote(id:2,message:"An answer is waiting for your OK to play on MacBook Pro Speakers. People nearby will hear answers.",
                 action:.speak(uid:"SPK",name:"MacBook Pro Speakers")),
        PillNote(id:3,message:"Skipped an answer that looked like a code, password or link.",action:nil),
    ]
    for dark in [false,true] {
        for (i,note) in notes.enumerated() {
            display.note = note
            display.showsNote = true
            try save(AnyView(PanelContent(prefs:prefs,display:display)),"\(dark ? "dark" : "light")-pill-note-\(i+1)",dark)
        }
        display.note = nil
        display.showsNote = false
        display.text = String(repeating:"A long answer that keeps going well past what fits. ",count:12)
        display.progress = .nan
        try save(AnyView(PanelContent(prefs:prefs,display:display)),"\(dark ? "dark" : "light")-pill-long",dark)
        display.text = ""
        display.progress = 0
    }
}

/// Neon UI 6 and 12: Help resets Screen Recording itself (no Terminal command), Quit goes
/// through the app's own Quit, "Copied" goes back after a moment, and the data folder is
/// deleted off the main thread but before Help reports the outcome.
@MainActor
func troubleshootingRemovalTests() throws {
    func spin(until done:()->Bool) {
        let limit = Date().addingTimeInterval(5)
        while !done() && Date() < limit {RunLoop.main.run(until:Date().addingTimeInterval(0.02))}
        precondition(done(),"timed out")
    }
    let model = TroubleshootingModel()
    var resets = 0
    model.resetAccess = { done in resets += 1;done(false) }
    model.resetScreenRecording()
    precondition(resets == 1 && model.accessReset == false,"a failed reset is shown")
    model.resetAccess = { done in resets += 1;done(true) }
    model.resetScreenRecording()
    precondition(resets == 2 && model.accessReset == true)
    var quits = 0
    model.quit = {quits += 1}
    model.quit()
    precondition(quits == 1)
    model.snapshot = {Diagnostics()}
    model.lastNote = {nil}
    model.output = {nil}
    model.copy()
    precondition(model.copied)
    spin {!model.copied}
    // The folder moves aside at once; Help reports only after the background deletion ended.
    let folder = scratchFolder().appendingPathComponent("Skydive Voice")
    try FileManager.default.createDirectory(at:folder.appendingPathComponent("Models"),withIntermediateDirectories:true)
    try Data(count:1_000_000).write(to:folder.appendingPathComponent("Models/voice.bin"))
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    model.removeData = {DataRemoval.run(defaults:defaults,domain:nil,folder:folder,removeLoginItem:{true})}
    model.remove()
    spin {model.removed != nil}
    precondition(model.removed == .removed && !model.removing && !FileManager.default.fileExists(atPath:folder.path))
    print("PASS Help removal: Screen Recording reset in the app, Quit through the app, Copied resets, data deleted off the main thread before the outcome shows (Neon UI 6, 12)")
}

/// A voice that returns a short quiet tone at once (offline rendering only, never audible).
private final class QuietTone:VoiceBackend {
    var loaded = true
    func close() {}
    func load() throws {}
    func synthesize(_ text:String) throws -> [Float] {[Float](repeating:0.2,count:2400)}
}

/// Neon audio 1 and 2: an engine that saw a configuration change is rebuilt for the next request
/// even on the same device, an interruption says why, and nothing speakable ends at once.
func audioRepairTests() throws {
    func settle(_ seconds:Double = 0.15) {RunLoop.current.run(until:Date(timeIntervalSinceNow:seconds))}
    let fake = FakeOutputs()
    let player = Player(unit:fake.unit,route:fake.route)
    try player.offline()
    let speech = Speech(player:player,makeWorker:{QuietTone()},route:fake.route)
    func speak(_ text:String)->Int? {
        guard let target = fake.route.target(fake.route.defaultDevice(),required:nil) else {return nil}
        return speech.start(text,on:target) {_ in true}
    }
    _ = speak("One.")
    settle()
    precondition(fake.binds == [10] && speech.playing)
    // A format or Bluetooth profile change while it plays: the request ends and says why.
    player.simulateConfigurationChange()
    settle(0.1)
    precondition(!speech.playing && player.stale && speech.status == Speech.outputChanged)
    // The next request on the same device gets a new engine instead of the stale graph.
    _ = speak("Two.")
    settle()
    precondition(fake.binds == [10,10] && !player.stale && speech.playing,"rebuilt on the same device")
    speech.stop()
    // Idle reconfiguration (sleep, a sample-rate change): the next request rebuilds too.
    player.simulateConfigurationChange()
    settle(0.1)
    _ = speak("Three.")
    settle()
    precondition(fake.binds == [10,10,10])
    speech.stop()
    // Astra 3: heard (and an output approved) only after the output really rendered some of it,
    // not when the buffer was scheduled. An interruption before the first sample is never heard.
    var events:[PlaybackEvent] = []
    speech.events = {events.append($0)}
    func heard(_ id:Int?)->Bool {events.contains {if case let .audible(u) = $0 {return u.id == id};return false}}
    player.verifiesRender = true
    let unrendered = speak("Four.")
    settle(0.3)
    precondition(speech.playing && speech.buffered && !heard(unrendered),"scheduled is not heard")
    player.simulateConfigurationChange()
    settle(0.1)
    precondition(!speech.playing && !heard(unrendered),"interrupted before the first sample: never heard")
    let rendered = speak("Five.")
    settle(0.2)
    precondition(!heard(rendered))
    _ = try player.render(2)
    settle(0.15)
    precondition(heard(rendered),"heard once the output rendered it")
    speech.stop()
    player.verifiesRender = false
    speech.events = {_ in}
    // Neon audio 2: nothing speakable ends cleanly instead of hanging as playing; a punctuation-only
    // tail joins the piece before it.
    precondition(segments("   ").isEmpty && segments("...").isEmpty && segments(") .").isEmpty)
    let tail = String(repeating:"word ",count:36) + ")"
    precondition(segments(tail).count == 1 && segments(tail)[0].count <= 180,"a tail that does not fit is dropped")
    let shortTail = String(repeating:"word ",count:30) + "(" + String(repeating:"x",count:40) + " ..."
    precondition(segments(shortTail).allSatisfy {$0.count <= 180 && $0.rangeOfCharacter(from:.alphanumerics) != nil})
    // Neon audio 11: a chunk over full scale is scaled down, not clipped; quiet ones stay as they are.
    let loud = try Kokoro.samples(WorkerMessage.audio(id:UUID(),samples:[0.5,-2,4,0.1]))
    precondition(loud == [0.125,-0.5,1,0.025],"\(loud)")
    let quiet = try Kokoro.samples(WorkerMessage.audio(id:UUID(),samples:[0.5,-0.25]))
    precondition(quiet == [0.5,-0.25])
    _ = speak("...")
    settle(0.05)
    precondition(!speech.playing && !speech.inUse && speech.status == "Nothing to read aloud")
    speech.stop(unload:true)
    print("PASS audio repair: a reconfigured engine is rebuilt on the same device, interruptions say why, nothing speakable ends at once (Neon audio 1, 2)")
}
