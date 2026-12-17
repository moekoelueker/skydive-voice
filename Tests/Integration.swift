import AppKit
import ScreenCaptureKit

// Cross-branch integration (R52): the Setup Guide, release and engine side against
// always on, history and the call guard, through the same seams the app uses.

/// A SetupObserver that reads a script of frames instead of the screen. nil throws the
/// error ScreenCaptureKit gives when Screen Recording stopped working.
@MainActor
func scriptedObserver(_ frames:[Frame?],skydive:pid_t? = 4242)->SetupObserver {
    var index = 0
    return SetupObserver(scan:{ _,_,_ in
        let next = frames[min(index,frames.count-1)]
        index += 1
        guard let next else {throw NSError(domain:SCStreamErrorDomain,code:-3801)}
        return next
    },skydive:{skydive})
}
func blankFrame()->Frame {Frame(ids:[1])}
func noteFrame(_ text:String)->Frame {Frame(ids:[1],replies:[text],regionCount:1)}

// Try it through the live observer: found answers, timeouts, a lost permission and
// cancel map onto the guide's callbacks.
@MainActor
func setupAdapterTests() {
    var answers:[String] = [], problems:[TryItProblem?] = []
    func run(_ adapter:SetupObserverAdapter,for seconds:Double) {
        answers = []; problems = []
        adapter.start(onAnswer:{answers.append($0)},onTimeout:{problems.append($0)})
        spin(seconds)
    }
    run(SetupObserverAdapter(observer:scriptedObserver([blankFrame(),blankFrame(),noteFrame("Four."),noteFrame("Four.")]),timeout:5),for:1.6)
    precondition(answers == ["Four."] && problems.isEmpty,"found -> onAnswer")
    run(SetupObserverAdapter(observer:scriptedObserver([blankFrame()]),timeout:0.5),for:1.2)
    precondition(answers.isEmpty && problems.count == 1 && problems[0] == nil,"timedOut -> onTimeout, the guide diagnoses")
    run(SetupObserverAdapter(observer:scriptedObserver([blankFrame(),nil]),timeout:5),for:1.0)
    precondition(answers.isEmpty && problems == [.permission],"unavailable -> the permission branch")
    let cancelled = SetupObserverAdapter(observer:scriptedObserver([blankFrame()]),timeout:5)
    answers = []; problems = []
    cancelled.start(onAnswer:{answers.append($0)},onTimeout:{problems.append($0)})
    spin(0.3)
    cancelled.cancel()
    spin(0.5)
    precondition(answers.isEmpty && problems.isEmpty && !cancelled.observer.running,"cancelled reports nothing")
    print("PASS Try it adapter: found, timeout, lost permission, cancel")
}

/// The always-on controller with its real settings, history archive and login logic,
/// and fakes only where the app talks to macOS (Skydive, overlay, output, login item).
@MainActor
final class Rig {
    let defaults:UserDefaults
    private let cleanup:()->Void
    let folder = scratchFolder()
    let login = FakeLogin()
    let settings:GeneralSettings
    let archive:HistoryArchive
    let always:AlwaysOn
    let host = HostLog()
    var running:SkydiveProcess? = SkydiveProcess(pid:4242,started:77)
    var overlay = false
    var output:OutputInfo? = OutputInfo(uid:"HEADPHONES-UID",name:"Headphones",kind:.headphones)
    var replays:[(String,UUID)] = []
    var replay:(String,UUID)->Void = {_,_ in}
    /// The outputs as the playback controller reads them (OutputRoute): `output` is the default
    /// output, one device known by its UID, as AlwaysOn.output reads it.
    var route:OutputRoute {
        OutputRoute(defaultDevice:{ [unowned self] in self.output == nil ? 0 : 1},uid:{ [unowned self] _ in self.output?.uid})
    }

    init(moving:Bool = false,input custom:InputActivity? = nil) {
        (defaults,cleanup) = scratchDefaults()
        settings = GeneralSettings(defaults:defaults,login:login,needsMove:{moving})
        archive = HistoryArchive(location:folder.appendingPathComponent("Skydive Voice/History",isDirectory:true),
                                 prepare:{ url in
                                     try AppSupport.ensurePrivateDirectory(url.deletingLastPathComponent())
                                     return try AppSupport.ensurePrivateDirectory(url)
                                 },defaults:defaults)
        // Offline call guard: tests drive its snapshot with simulate(), and nothing here
        // listens to this Mac's real Core Audio processes.
        let input = custom ?? InputActivity()
        if custom == nil {input.offline = true}
        always = AlwaysOn(settings:settings,archive:archive,input:input)
        always.watcher.find = { [unowned self] in self.running}
        always.locked = {false}
        always.output = { [unowned self] in self.output}
        always.overlayVisible = { [unowned self] _ in self.overlay}
        always.micEntries = {[]}
        let host = host
        always.host = AlwaysOn.Host(
            monitoring:{(host.enabled,host.automatic)},
            watch:{ [unowned self] in host.enabled = true;host.automatic = false;host.log.append("watch");self.always.monitoringChanged(true,watching:true)},
            start:{ [unowned self] in host.enabled = true;host.automatic = $0;host.log.append("start \($0)");self.always.monitoringChanged(true)},
            stop:{ [unowned self] in host.enabled = false;host.automatic = false;host.log.append("stop");self.always.monitoringChanged(false)},
            setAutomatic:{host.automatic = $0;host.log.append("auto \($0)")},
            stopAutomaticSpeech:{host.log.append("hush")})
    }
    /// What the app does at launch (CompanionAlwaysOn.installAlwaysOn).
    func launch() {
        always.install()
        settings.registerOnFirstLaunch()
    }
    func guide(moving:Bool = false) -> SetupGuideModel {
        let model = SetupGuideModel(defaults:defaults,needsMove:moving,general:settings)
        model.output = { [unowned self] in self.output}
        model.close = {}
        // As AppRelease.guideModel: the call guard decides whether an answer plays by itself,
        // and every recognized answer is noted for monitoring's record of it (FINAL-04).
        model.mayAutoPlay = { [unowned self] in self.always.guidePlaybackAllowed(automatic:true)}
        model.found = { [unowned self] in self.always.tryItFound($0)}
        return model
    }
    /// As Companion.guideSpeak and Companion.speak: AlwaysOn.tryItSpeak decides. An answer
    /// that plays without a click is an automatic request whose every chunk rechecks
    /// automaticAllowed(), shared with monitoring's playback of the same note (INS-08). A
    /// click plays only on the output it named, bound to it for every chunk (FINAL-02). A
    /// playback already heard is reported to `guide` as heard.
    func guideSpeak(_ speech:Speech,guide:SetupGuideModel? = nil,spoken:@escaping (String)->Void = {_ in}) -> (String,Bool,String?)->Int? {
        { [unowned self, weak guide] text,automatic,confirmed in
            let started = self.always.tryItSpeak(text,automatic:automatic,on:confirmed) {
                // Companion.guideSpeak: a click follows the same note already playing on that output.
                if !automatic, let playing = speech.ticket(playing:text), let bound = speech.output,
                   bound.uid == confirmed, speech.route.current(bound) {return playing}
                return self.speak(speech,text,automatic:automatic,on:confirmed,spoken:spoken)
            }
            guard let started else {return nil}
            if started.heard {
                let heard = Utterance(id:started.ticket,text:text,uuid:nil,automatic:automatic)
                DispatchQueue.main.async {guide?.playback(.audible(heard))}
            }
            return started.ticket
        }
    }
    /// As Companion.speak: the request is bound to the output that is the default now (with a
    /// click, only to the output the click named), checked again for every chunk (VERIFY-01); an
    /// automatic request for the note already playing follows that playback (VERIFY-02).
    func speak(_ speech:Speech,_ text:String,automatic:Bool,record:UUID? = nil,on required:String? = nil,
               spoken:(String)->Void) -> Int? {
        let device = speech.route.defaultDevice()
        let target = speech.route.target(device,required:required)
        if required != nil && target == nil {return nil}
        if automatic, let playing = speech.ticket(playing:text) {return playing}
        guard let target else {return nil}
        spoken(text)
        return speech.start(text,uuid:record,automatic:automatic,on:target) { [unowned self] _ in
            !automatic || self.always.automaticAllowed()
        }
    }
    /// As Companion.startScan's automatic reply: Try it may already be playing this note.
    @discardableResult
    func monitorSpeak(_ speech:Speech,_ text:String,record:UUID?,spoken:@escaping (String)->Void = {_ in}) -> Int? {
        always.speakShared(text,record:record,from:.monitoring) {
            self.speak(speech,text,automatic:true,record:record,spoken:spoken)
        }?.ticket
    }
    func done(stopMonitoring:Bool = true) {
        always.watcher.stop()
        if stopMonitoring {always.monitoringChanged(false)}
        archive.flush()
        try? FileManager.default.removeItem(at:folder)
        cleanup()
    }
}

// (a) Before setup completes nothing arms, no login item is registered and nothing
// asks for Screen Recording. From a disk image or translocated copy the same holds
// even after setup completed elsewhere.
@MainActor
func beforeSetupTests() {
    for moving in [false,true] {
        let rig = Rig(moving:moving)
        defer {rig.done()}
        rig.overlay = true
        rig.settings.approve(rig.output!) // an output approved earlier changes nothing
        if moving {rig.defaults.set(true,forKey:SetupState.completedKey)}
        rig.launch()
        var asks = 0
        let guide = rig.guide(moving:moving)
        guide.voiceReady = {true}
        guide.checkPermission = {false}
        guide.askPermission = {asks += 1;return false}
        guide.begin()
        precondition(guide.step == (moving ? .move : .welcome))
        for _ in 0..<5 {guide.next()}
        guide.startWatching()
        guide.show(.done)
        guide.doneAction(choicesShown:guide.requirementsMet)()
        rig.always.probeTick()
        rig.always.defaultsChanged()
        rig.running = SkydiveProcess(pid:4243,started:88) // Skydive relaunches
        rig.always.watcher.refresh()
        precondition(rig.host.log.isEmpty && !rig.host.enabled && !rig.always.probeRunning && !rig.always.isWatching,"nothing arms")
        precondition(rig.login.registers == 0,"no login item")
        precondition(asks == 0,"no Screen Recording request without a click")
        precondition(rig.always.overlayVerified() == false && rig.host.log.isEmpty)
        if moving {
            // Setup was completed by the copy in Applications; this copy must still move.
            precondition(guide.step == .move && rig.settings.openAtLogin == .unavailable)
            rig.settings.setOpenAtLogin(true)
            rig.settings.applySetupChoice(openAtLogin:true)
            rig.settings.registerOnFirstLaunch()
            precondition(rig.login.registers == 0 && !rig.defaults.bool(forKey:GeneralSettings.loginOfferedKey),"never from a copy that must move")
            precondition(!SetupGuideModel.startsUpdates(rig.defaults,needsMove:true) && SetupGuideModel.opensAtLaunch(rig.defaults,needsMove:true))
        } else {
            // Try it reported the permission; Finish later dismissed the guide, which clears it (REV-11).
            precondition(!rig.defaults.bool(forKey:SetupState.completedKey) && guide.tryIt == .idle)
            // Positive control: completing setup arms the watch and registers once.
            rig.defaults.set(true,forKey:SetupState.completedKey)
            rig.always.defaultsChanged()
            precondition(rig.login.registers == 1 && rig.host.log == ["watch"])
        }
    }
    print("PASS before setup and from a disk image: nothing arms, no login item, no Screen Recording request")
}

// (b) Completing the guide sets setup.completed, approves the tested output and
// applies the three Done switches through the same settings the app uses.
// (e) The history opt-out chosen there is honored by the writer, queued writes included.
@MainActor
func guideCompletionTests() {
    for (history,openAtLogin,autoSpeak) in [(true,true,true),(false,false,false),(true,false,true)] {
        let rig = Rig()
        defer {rig.done()}
        rig.launch()
        var spoken:[String] = []
        let guide = rig.guide()
        // The guide plays through the real playback controller (silent player), so
        // approval follows that request's own audio-start event.
        let (speech,_) = silentSpeech(rig,guide:guide)
        guide.voiceReady = {true}
        guide.checkPermission = {true}
        guide.test = {speech.start("The sky is blue.") {_ in true}}
        guide.speak = rig.guideSpeak(speech) {spoken.append($0)}
        guide.observer = SetupObserverAdapter(observer:scriptedObserver([blankFrame(),blankFrame(),noteFrame("Four."),noteFrame("Four.")]),timeout:5)
        guide.begin()
        precondition(guide.openAtLogin && guide.autoSpeak && guide.history,"the Done switches start on")
        // Test: hearing the sample approves this output by UID, with its name, and not before.
        guide.show(.test)
        guide.playSample()
        precondition(!rig.settings.isApproved("HEADPHONES-UID") && guide.pendingPlay != nil,"not approved before audio")
        spin(0.15)
        precondition(rig.settings.isApproved("HEADPHONES-UID") && rig.settings.approved.map(\.name) == ["Headphones"])
        precondition(rig.host.log.isEmpty && rig.login.registers == 0,"approval alone arms nothing")
        speech.stop()
        // Try it on the approved output speaks the answer once, marked spoken once heard.
        guide.show(.tryIt)
        guide.startWatching()
        spin(1.6)
        precondition(guide.tryIt == .heard("Four.",spoken:true) && spoken == ["Four."])
        speech.stop()
        // A write still queued when the opt-out lands is dropped too.
        rig.archive.suspendQueue()
        rig.archive.record("Queued before Done.",topic:nil,skydive:rig.running)
        guide.show(.done)
        guide.history = history
        guide.openAtLogin = openAtLogin
        guide.autoSpeak = autoSpeak
        guide.finish()
        rig.archive.resumeQueue()
        precondition(rig.defaults.bool(forKey:SetupState.completedKey) && rig.settings.setupDone)
        // In effect as chosen; a switch left at the value already in effect writes nothing (INS-05).
        precondition((rig.defaults.object(forKey:SetupState.historyEnabledKey) as? Bool ?? true) == history && rig.settings.saveHistory == history)
        precondition((rig.defaults.object(forKey:GeneralSettings.autoStartKey) as? Bool ?? true) == autoSpeak && rig.settings.autoStart == autoSpeak)
        precondition(rig.login.registers == (openAtLogin ? 1 : 0) && rig.settings.openAtLogin == (openAtLogin ? .on : .off))
        precondition(rig.defaults.bool(forKey:GeneralSettings.loginOfferedKey),"the choice counts as the first offer")
        // The app's defaults observer runs next: it never overrides the login choice,
        // and automatic start follows the switch.
        rig.always.defaultsChanged()
        rig.settings.registerOnFirstLaunch()
        precondition(rig.login.registers == (openAtLogin ? 1 : 0))
        precondition(rig.host.log == (autoSpeak ? ["watch"] : []))
        if autoSpeak {
            rig.overlay = true
            rig.always.probeTick()
            precondition(rig.always.overlayVerified() && rig.host.log == ["watch","start true"],"automatic on the tested output")
        }
        // (e) the writer honors the switch.
        rig.always.record("Recorded after Done.",topic:nil,recentTime:nil)
        rig.archive.flush()
        let saved = rig.archive.sessions(since:nil).flatMap(\.answers).map(\.text)
        precondition(saved == (history ? ["Queued before Done.","Recorded after Done."] : []),"history \(history): \(saved)")
        precondition(history || !rig.archive.fileExists,"an opt-out never creates the file")
    }

    // Built-in speakers: the Test sample never approves them silently. Try it waits for
    // the click on the button that names the output and warns who will hear it, and the
    // output is approved only once that answer is heard there.
    let rig = Rig()
    defer {rig.done()}
    rig.output = OutputInfo(uid:"BuiltInSpeakerDevice",name:"MacBook Pro Speakers",kind:.speaker)
    var spoken:[String] = []
    let guide = rig.guide()
    let (speech,_) = silentSpeech(rig,guide:guide)
    guide.voiceReady = {true}
    guide.checkPermission = {true}
    guide.test = {speech.start("The sky is blue.") {_ in true}}
    guide.speak = rig.guideSpeak(speech) {spoken.append($0)}
    guide.show(.test)
    guide.playSample()
    spin(0.15)
    precondition(rig.settings.approved.isEmpty && guide.pendingPlay == nil,"the sample on speakers approves nothing")
    speech.stop()
    guide.observer = SetupObserverAdapter(observer:scriptedObserver([blankFrame(),noteFrame("Eight."),noteFrame("Eight.")]),timeout:5)
    guide.show(.tryIt)
    guide.startWatching()
    spin(1.4)
    precondition(guide.tryIt == .heard("Eight.",spoken:false) && spoken.isEmpty && rig.settings.approved.isEmpty)
    precondition(guide.shownOutput?.promptTitle == "Always speak on MacBook Pro Speakers?" && guide.shownOutput?.promptDetail == "People nearby will hear answers.")
    guide.playHeard(on:"BuiltInSpeakerDevice")
    precondition(spoken == ["Eight."] && !rig.settings.isApproved("BuiltInSpeakerDevice"),"not before the answer is heard")
    spin(0.15)
    precondition(rig.settings.isApproved("BuiltInSpeakerDevice") && guide.tryIt == .heard("Eight.",spoken:true))
    speech.stop()

    // Login items waiting for approval in System Settings count as on and are not
    // registered twice; turning the switch off later unregisters.
    rig.login.approval = true
    guide.show(.done)
    guide.finish()
    precondition(rig.login.registers == 1 && rig.settings.openAtLogin == .needsApproval)
    guide.begin(fromMenu:true)
    precondition(guide.openAtLogin,"waiting for approval shows as on")
    guide.show(.done)
    guide.finish()
    precondition(rig.login.registers == 1 && rig.login.unregisters == 0)
    guide.begin(fromMenu:true)
    guide.show(.done)
    guide.openAtLogin = false
    guide.finish()
    precondition(rig.login.unregisters == 1 && rig.settings.openAtLogin == .off)
    guide.begin(fromMenu:true)
    precondition(!guide.openAtLogin,"after it was offered, the switch shows what macOS has")
    print("PASS guide completion: setup.completed, tested output approved, Done switches applied, history opt-out honored by the writer")
}

// INS-05: the Done screen never overwrites a newer change made in Settings (or in macOS
// for Open at login). Untouched switches show what is in effect and Done leaves them alone;
// a switch flipped in the guide is applied unless that choice changed again afterwards.
// Neon round 3: completing setup from Done registers the first login item and arms by
// itself, without waiting for the defaults observer.
@MainActor
func guideChoiceTests() {
    func ready(_ rig:Rig)->SetupGuideModel {
        let guide = rig.guide()
        guide.voiceReady = {true}
        guide.checkPermission = {true}
        return guide
    }
    // A reopened, completed setup: Settings turns everything off while Done is open.
    var rig = Rig()
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.launch()
    precondition(rig.login.registers == 1 && rig.settings.openAtLogin == .on)
    var guide = ready(rig)
    guide.begin(fromMenu:true)
    guide.show(.done)
    precondition(guide.history && guide.autoSpeak && guide.openAtLogin)
    rig.settings.saveHistory = false
    rig.settings.autoStart = false
    rig.settings.setOpenAtLogin(false)
    precondition(!guide.history && !guide.autoSpeak && !guide.openAtLogin,"the Done screen shows Settings' changes")
    guide.finish()
    precondition(!rig.settings.saveHistory && !rig.settings.autoStart && rig.settings.openAtLogin == .off,"untouched switches leave newer changes alone")
    precondition(rig.login.registers == 1 && rig.login.unregisters == 1,"the login item Settings removed is not registered again")
    // Flipped in the guide, then changed again in Settings: the newer Settings change wins.
    guide.begin(fromMenu:true)
    guide.show(.done)
    guide.history = true
    guide.openAtLogin = true
    rig.settings.saveHistory = true
    rig.settings.saveHistory = false
    rig.settings.setOpenAtLogin(true)
    rig.settings.setOpenAtLogin(false)
    precondition(!guide.history && !guide.openAtLogin,"the newer change shows")
    let registers = rig.login.registers
    guide.finish()
    precondition(!rig.settings.saveHistory && rig.settings.openAtLogin == .off && rig.login.registers == registers)
    // Changed in Settings first, then flipped in the guide: the guide's switch is newer and wins.
    guide.begin(fromMenu:true)
    guide.show(.done)
    rig.settings.autoStart = true
    rig.settings.autoStart = false
    guide.autoSpeak = true
    guide.finish()
    precondition(rig.settings.autoStart,"flipped after the Settings change: applied")
    // Open at login removed in System Settings while Done was open with its switch untouched
    // (showing on): Done reads macOS's state again and does not register it back.
    rig.settings.setOpenAtLogin(true)
    guide.begin(fromMenu:true)
    guide.show(.done)
    precondition(guide.openAtLogin && rig.settings.openAtLogin == .on)
    let before = rig.login.registers
    rig.login.status = .notRegistered // the person removed it in System Settings
    guide.finish()
    precondition(rig.settings.openAtLogin == .off && rig.login.registers == before,"a login item removed in macOS stays removed")
    rig.done()

    // First run, Done untouched: the default the screen showed (Open at login on) registers
    // once, and automatic start arms on the Done path itself.
    rig = Rig()
    rig.launch()
    guide = ready(rig)
    guide.begin()
    guide.show(.done)
    precondition(guide.openAtLogin && rig.login.registers == 0)
    guide.finish()
    precondition(rig.login.registers == 1 && rig.settings.openAtLogin == .on && rig.host.log == ["watch"],"registered and armed from Done")
    rig.always.defaultsChanged()
    rig.settings.registerOnFirstLaunch()
    precondition(rig.login.registers == 1 && rig.host.log == ["watch"],"the defaults observer adds nothing")
    rig.done()
    // First run, Open at login turned off in Settings while the guide was open: not registered.
    rig = Rig()
    rig.launch()
    guide = ready(rig)
    guide.begin()
    guide.show(.done)
    rig.settings.setOpenAtLogin(false)
    precondition(!guide.openAtLogin)
    guide.finish()
    rig.always.defaultsChanged()
    precondition(rig.login.registers == 0 && rig.settings.openAtLogin == .off,"turned off before Done: stays off")
    rig.done()
    print("PASS Done screen: untouched switches follow Settings, newer changes win either way, macOS read again, first login item and arming from Done (INS-05)")
}

// INS-06: someone who skipped setup and started monitoring from the menu has no answers
// saved before the history choice was shown on the Done screen; afterwards they are.
@MainActor
func historyDisclosureTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.launch()
    let guide = rig.guide()
    guide.begin()
    guide.dismiss()
    precondition(rig.defaults.bool(forKey:SetupGuideModel.dismissedKey) && !rig.settings.setupDone,"skipped")
    // Start in manual mode from the menu (Companion.manual): monitoring runs.
    rig.always.userChoseManual()
    rig.host.enabled = true
    rig.always.monitoringChanged(true)
    // The capture path accepts a note, as in Companion.startScan.
    var gate = ReplyGate()
    gate.arm()
    _ = gate.read(blankFrame(),at:0)
    let note = noteFrame("Not saved before setup.")
    var spoken:String?
    for t in [0.2,0.4] {
        let last = gate.recent.first?.1
        let text = gate.read(note,at:t)
        if let text {spoken = text}
        precondition(rig.always.recordAccepted(gate,topics:note.topics,newRecent:gate.recent.first?.1 != last,spoken:text) == nil)
    }
    precondition(spoken == "Not saved before setup." && gate.recent.count == 1,"recognized, and in Recent answers")
    precondition(rows(rig.archive).isEmpty && !rig.archive.fileExists,"nothing saved before the history choice was shown")
    // Settings and the History window say why.
    let model = rig.always.makeHistoryModel(voiceCheck:{true})
    model.reload()
    precondition(!model.hasHistory && !rig.settings.setupComplete && rig.settings.saveHistory)
    // Done, where Save history is shown: saved from then on.
    guide.voiceReady = {true}
    guide.checkPermission = {true}
    guide.begin(fromMenu:true)
    guide.show(.done)
    precondition(guide.history)
    guide.finish()
    precondition(rig.settings.setupComplete)
    precondition(rig.always.record("Saved after setup.",topic:nil,recentTime:nil) != nil)
    precondition(rows(rig.archive).map(\.text) == ["Saved after setup."])
    print("PASS no history before the history choice was shown: skip, start from the menu, nothing saved; saved after Done (INS-06)")
}

/// Paths of this process's open files inside a folder.
func openFiles(under folder:URL)->[String] {
    guard let real = realpath(folder.path,nil) else {return []}
    let prefix = String(cString:real) + "/"
    free(real)
    var found:[String] = []
    var buffer = [CChar](repeating:0,count:Int(MAXPATHLEN))
    for fd in 0..<getdtablesize() where fcntl(fd,F_GETPATH,&buffer) != -1 {
        let path = String(cString:buffer)
        if path.hasPrefix(prefix) {found.append(path)}
    }
    return found
}
func mode(_ url:URL)->mode_t? {var info = stat();return lstat(url.path,&info) == 0 ? info.st_mode & 0o777 : nil}

// (f) Remove Skydive Voice data closes the history database before the folder goes,
// deletes the history files with the voice files, turns off Open at login and resets
// setup. The next saved answer starts a fresh private database.
@MainActor
func dataRemovalTests() throws {
    let rig = Rig()
    defer {rig.done()}
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.launch()
    precondition(rig.login.registers == 1 && rig.settings.openAtLogin == .on)
    rig.settings.approve(rig.output!)
    let support = rig.folder.appendingPathComponent("Skydive Voice",isDirectory:true)
    let history = support.appendingPathComponent("History",isDirectory:true)
    rig.always.record("Saved before removal.",topic:nil,recentTime:nil)
    rig.archive.flush()
    try FileManager.default.createDirectory(at:support.appendingPathComponent("Models/kokoro-82m-coreml"),withIntermediateDirectories:true)
    precondition(rig.archive.fileExists && !openFiles(under:history).isEmpty,"history is open")
    precondition(rig.archive.withStore {$0 != nil})
    var reloaded = 0
    rig.archive.changed = {reloaded += 1}

    // Queued before the removal: written, then deleted with everything else.
    rig.archive.record("Queued before removal.",topic:nil,skydive:nil)
    rig.defaults.set(true,forKey:SetupState.migratedFrom04Key)
    let removed = DataRemoval.run(defaults:rig.defaults,domain:nil,folder:support,removeLoginItem:{rig.settings.removeLoginItem()})
    precondition(removed == .removed && !FileManager.default.fileExists(atPath:support.path),"voice files and history are gone")
    precondition(rig.archive.withStore {$0 == nil} && openFiles(under:rig.folder).isEmpty,"no connection survives")
    precondition(rig.login.unregisters == 1 && rig.settings.openAtLogin == .off && !rig.defaults.bool(forKey:GeneralSettings.loginOfferedKey))
    precondition(!rig.defaults.bool(forKey:SetupState.completedKey) && rig.defaults.object(forKey:SetupState.approvedOutputsKey) == nil)
    precondition(rig.defaults.object(forKey:GeneralSettings.outputNamesKey) == nil && rig.defaults.object(forKey:SetupState.migratedFrom04Key) == nil)
    precondition(rig.archive.sessions(since:nil).isEmpty && !rig.archive.fileExists,"reading never recreates it")
    spin(0.05)
    precondition(reloaded >= 1,"the History window reloads")
    // Setup is reset: the always-on side stands down until it completes again.
    rig.always.defaultsChanged()
    precondition(!rig.settings.ready && !rig.always.isWatching)

    // Neon B8: until setup completes again, nothing recreates the deleted folder.
    rig.always.record("Recognized before setup again.",topic:nil,recentTime:nil)
    rig.archive.flush()
    precondition(!FileManager.default.fileExists(atPath:support.path) && rig.archive.removed,"no folder comes back by itself")
    // Setup completes again through the real guide (REV-10): Done writes setup.completed,
    // then automatic start, whose callback reevaluates before the app's defaults observer
    // runs. A later answer still creates a private folder and database from scratch.
    let guide = rig.guide()
    guide.voiceReady = {true}
    guide.checkPermission = {true}
    guide.begin()
    guide.show(.done)
    guide.finish()
    rig.always.defaultsChanged()
    precondition(!rig.archive.removed,"history resumes after setup completes again")
    rig.always.record("Saved after removal.",topic:nil,recentTime:nil)
    rig.archive.flush()
    precondition(rig.archive.sessions(since:nil).flatMap(\.answers).map(\.text) == ["Saved after removal."])
    precondition(mode(support) == 0o700 && mode(history) == 0o700 && mode(history.appendingPathComponent(HistoryStore.fileName)) == 0o600)
    print("PASS data removal: history closed first, files deleted with the voice, login item off, setup reset, fresh private database after")
}

/// The playback controller with a voice and a player that never touch audio hardware.
private final class SilentVoice:VoiceBackend {
    var loaded = true
    func close() {}
    func load() throws {}
    func synthesize(_ text:String) throws -> [Float] {
        Thread.sleep(forTimeInterval:text.hasPrefix("Slow") ? 0.3 : 0.03)
        return [0.5]
    }
}
private final class SilentPlayer:PCMPlayer {
    var rate:Float = 1
    var position = 0
    var output:OutputTarget?
    var count:Int {received.count}
    var received:[Float] = []
    func pause(_ value:Bool) {}
    func seek(_ seconds:Int) throws {}
    func stop() {received = []}
    func enqueue(_ samples:[Float],last:Bool,finished:@escaping (Bool)->Void) throws {received += samples}
}
/// Speech wired to the controller (and the guide) the way Companion.setupUI does, reading the
/// rig's outputs.
@MainActor
private func silentSpeech(_ rig:Rig,guide:SetupGuideModel? = nil)->(Speech,SilentPlayer) {
    let player = SilentPlayer(), always = rig.always
    let speech = Speech(player:player,makeWorker:{SilentVoice()},route:rig.route)
    speech.events = { [weak guide] event in
        always.playback(event)
        guide?.playback(event)
    }
    return (speech,player)
}
func rows(_ archive:HistoryArchive)->[HistoryEntry] {
    archive.flush()
    return archive.sessions(since:nil).flatMap(\.answers).sorted {$0.created < $1.created}
}

// (c) A recognized note becomes one history row that is not spoken; the
// playback-start callback then marks exactly that record spoken, by UUID. Speech
// that never reaches the speaker leaves its record unspoken.
@MainActor
func recordToSpokenTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.settings.approve(rig.output!)
    rig.launch()
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.always.defaultsChanged()
    rig.overlay = true
    rig.always.probeTick()
    precondition(rig.always.overlayVerified() && rig.host.automatic,"automatic on the approved output")
    let (speech,player) = silentSpeech(rig)

    // The capture side, as in Companion.startScan: a silent baseline, then two reads.
    var gate = ReplyGate()
    gate.arm()
    _ = gate.read(blankFrame(),at:0)
    var note = noteFrame("Paris is the capital of France.")
    note.topics = ["Paris is the capital of France.":"Capitals"]
    var recordedID:UUID?
    for t in [0.2,0.4] {
        let last = gate.recent.first?.1
        let text = gate.read(note,at:t)
        let id = rig.always.recordAccepted(gate,topics:note.topics,newRecent:gate.recent.first?.1 != last,spoken:text)
        if let text {
            precondition(text == "Paris is the capital of France." && id != nil)
            recordedID = id
        }
    }
    guard let id = recordedID else {preconditionFailure("the note was not accepted")}
    var saved = rows(rig.archive)
    precondition(saved.count == 1 && saved[0].uuid == id && !saved[0].spoken && saved[0].topic == "Capitals","one row, not spoken yet")
    precondition(rig.always.entry(forRecent:gate.recent.first?.1) == id,"Replay last answer points at the same record")

    // As Companion.speak: the gate, then playback with the record's UUID.
    precondition(rig.always.automaticAllowed())
    speech.start("Paris is the capital of France.",uuid:id,automatic:true) {_ in rig.always.automaticAllowed()}
    precondition(!rows(rig.archive)[0].spoken,"not spoken before audio starts")
    spin(0.3)
    saved = rows(rig.archive)
    precondition(!player.received.isEmpty && saved.count == 1 && saved[0].spoken && rig.always.nowPlaying == id,"spoken once playback started")

    // A second answer whose speech is stopped before any audio stays unspoken,
    // and the first record keeps its mark.
    let other = rig.always.record("Slow answer about Rome.",topic:nil,recentTime:nil)!
    speech.start("Slow answer about Rome.",uuid:other,automatic:true) {_ in true}
    spin(0.05)
    speech.stop()
    spin(0.4)
    saved = rows(rig.archive)
    precondition(saved.map(\.spoken) == [true,false] && saved[1].uuid == other,"cancelled speech is not marked")
    precondition(rig.always.nowPlaying == nil)

    // SV-10: paused before its first audio, then stopped: never heard, never marked.
    let paused = rig.always.record("Slow answer paused then stopped.",topic:nil,recentTime:nil)!
    speech.start("Slow answer paused then stopped.",uuid:paused,automatic:false) {_ in true}
    speech.togglePause()
    spin(0.45)
    precondition(speech.buffered && speech.paused && !rows(rig.archive)[2].spoken,"buffered while paused is not heard")
    speech.stop()
    spin(0.05)
    precondition(!rows(rig.archive)[2].spoken,"stopped before resuming stays unspoken")
    // Paused before its first audio, then resumed: marked when it resumes.
    let resumed = rig.always.record("Slow answer paused then resumed.",topic:nil,recentTime:nil)!
    speech.start("Slow answer paused then resumed.",uuid:resumed,automatic:false) {_ in true}
    speech.togglePause()
    spin(0.45)
    precondition(!rows(rig.archive)[3].spoken)
    speech.togglePause()
    precondition(rows(rig.archive)[3].spoken,"heard once it resumed")
    speech.stop()
    print("PASS recognized note -> history row (not spoken) -> playback start marks that UUID spoken; paused audio counts only when heard")
}

// SV-01: an automatic answer that replaces one already playing keeps its own identity.
// The end of the first request must not clear the second: the second is marked spoken
// when its audio starts, and a call that begins while it is buffered stops it.
@MainActor
func replacementTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.settings.approve(rig.output!)
    rig.launch()
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.always.defaultsChanged()
    rig.overlay = true
    rig.always.probeTick()
    precondition(rig.always.overlayVerified() && rig.host.automatic)
    let (speech,_) = silentSpeech(rig)
    var mic:[InputActivity.Entry] = []
    rig.always.micEntries = {mic}
    rig.always.host.stopAutomaticSpeech = {rig.host.log.append("hush");speech.stop()}
    let first = rig.always.record("Answer A.",topic:nil,recentTime:nil)!
    let second = rig.always.record("Answer B.",topic:nil,recentTime:nil)!
    speech.start("Answer A.",uuid:first,automatic:true) {_ in rig.always.automaticAllowed()}
    spin(0.15)
    precondition(rows(rig.archive).map(\.spoken) == [true,false] && rig.always.nowPlaying == first)
    // B interrupts A while A's audio is still buffered.
    speech.start("Answer B.",uuid:second,automatic:true) {_ in rig.always.automaticAllowed()}
    precondition(rig.always.nowPlaying == second && rig.always.automaticAudio,"A's end did not clear B")
    spin(0.15)
    precondition(rows(rig.archive).map(\.spoken) == [true,true],"B is marked spoken once heard")
    // A call starts while B is buffered: B stops at once.
    mic = [InputActivity.Entry(object:3,pid:999_999,bundle:"us.zoom.xos",capturing:true)]
    rig.always.input.changed()
    precondition(rig.host.log.last == "hush" && !speech.playing && rig.always.nowPlaying == nil,"the call stops B")
    print("PASS replacement: B keeps its identity after interrupting A, is marked spoken, and a call stops it")
}

// (d) History Replay works with Skydive closed and shows the voice-missing state
// when the voice files are absent.
@MainActor
func historyReplayTests() throws {
    let rig = Rig()
    defer {rig.done()}
    rig.running = nil
    rig.defaults.set(true,forKey:SetupState.completedKey)
    rig.launch()
    precondition(rig.always.process == nil && !rig.host.enabled,"Skydive is not running and nothing monitors")
    let id = rig.always.record("Bring a light jacket on Sunday.",topic:nil,recentTime:nil)!
    rig.archive.flush()
    let (speech,player) = silentSpeech(rig)
    rig.always.host.replay = { text,uuid in
        rig.replays.append((text,uuid))
        speech.start(text,uuid:uuid) {_ in true}
    }
    let env = ProcessInfo.processInfo.environment
    let app = URL(fileURLWithPath:env["SKYDIVE_VOICE_APP"] ?? ".build/Skydive Voice.app")
    let worker = app.appendingPathComponent("Contents/Helpers/SkydiveVoiceWorker")
    let team = WorkerIdentity.team(at:app)
    let models = rig.folder.appendingPathComponent("Models",isDirectory:true)
    let model = rig.always.makeHistoryModel(voiceCheck:{VoiceReadiness.ready(root:models,worker:worker,team:team)})

    // No voice files: the notice shows and Replay does nothing.
    model.reload()
    precondition(model.hasHistory && !model.voiceReady,"voice-missing state")
    model.play(model.selected!.answers[0])
    precondition(rig.replays.isEmpty && player.received.isEmpty)

    // Voice files in place and the embedded worker signed by this build's team: Replay
    // plays through the normal path. Sparse placeholders of the pinned sizes are refused
    // until stamped as checked (SV-12); this test stamps them to stand in for real files.
    for file in VoiceFiles.files {
        let url = models.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        precondition(FileManager.default.createFile(atPath:url.path,contents:nil))
        let handle = try FileHandle(forWritingTo:url)
        try handle.truncate(atOffset:UInt64(file.size))
        try handle.close()
    }
    precondition(!VoiceFiles.installed(at:models) && !VoiceReadiness.ready(root:models,worker:worker,team:team),"placeholders are not voice files")
    try VoiceFiles.writeStamp(models)
    precondition(VoiceFiles.installed(at:models))
    precondition(!VoiceReadiness.ready(root:models,worker:worker,team:"ABCDE12345"),"another team's worker is refused")
    precondition(!VoiceReadiness.ready(root:models,worker:models.appendingPathComponent("missing-worker"),team:team))
    guard FileManager.default.isExecutableFile(atPath:worker.path) else {
        print("SKIP history replay with a real worker: no built app at \(app.path)")
        return
    }
    model.reload()
    precondition(model.voiceReady,"voice ready once files and worker verify")
    model.play(model.selected!.answers[0])
    spin(0.2)
    precondition(rig.replays.count == 1 && rig.replays[0].1 == id && !player.received.isEmpty,"replayed by identity")
    precondition(rows(rig.archive)[0].spoken,"a replay that played marks the record spoken")
    // Locked or asleep: Replay waits.
    speech.stop()
    rig.always.suspend()
    model.play(model.selected!.answers[0])
    precondition(rig.replays.count == 1)
    print("PASS history replay without Skydive, voice-missing state, worker and team check")
}

// REV-04, Neon P1b-1: a Try it answer that plays without a click is an automatic request.
// The adapter reports the watch's end only after the guide handled the answer, so the
// call guard is listening when the guide decides, and it keeps listening while that answer
// plays. A call that starts after recognition but before the first audio, a call during
// playback, and removing the output's approval all stop it.
@MainActor
func guideCallGuardTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.settings.approve(rig.output!)
    rig.launch()
    let input = rig.always.input
    rig.always.micSnapshot = {input.state}
    let (speech,player) = silentSpeech(rig)
    rig.always.host.stopAutomaticSpeech = {rig.host.log.append("hush");speech.stop()}
    func guide(_ answer:String) -> (SetupGuideModel,SetupObserverAdapter,[Bool]) {
        let model = rig.guide()
        speech.events = { [weak model] event in rig.always.playback(event);model?.playback(event)}
        model.voiceReady = {true}
        model.checkPermission = {true}
        model.speak = rig.guideSpeak(speech)
        let adapter = SetupObserverAdapter(observer:scriptedObserver([blankFrame(),noteFrame(answer),noteFrame(answer)]),timeout:5)
        adapter.activityChanged = {rig.always.guideObserving($0)}
        model.observer = adapter
        return (model,adapter,[])
    }
    let call = InputActivity.Entry(object:5,pid:999_990,bundle:"us.zoom.xos",capturing:true)

    // The adapter's order: the guide sees the answer while the watch still counts as active.
    var order:[String] = []
    let probe = SetupObserverAdapter(observer:scriptedObserver([blankFrame(),noteFrame("Four."),noteFrame("Four.")]),timeout:5)
    probe.activityChanged = {order.append($0 ? "on" : "off")}
    probe.start(onAnswer:{_ in order.append("answer")},onTimeout:{_ in})
    spin(1.4)
    precondition(order == ["on","answer","off"],"activity ends after the answer: \(order)")
    // Starting again while a watch runs: the earlier watch's end lands first.
    order = []
    let restarted = SetupObserverAdapter(observer:scriptedObserver([blankFrame()]),timeout:5)
    restarted.activityChanged = {order.append($0 ? "on" : "off")}
    restarted.start(onAnswer:{_ in},onTimeout:{_ in})
    restarted.start(onAnswer:{_ in},onTimeout:{_ in})
    precondition(order == ["on","off","on"],"the new watch stays guarded: \(order)")
    restarted.cancel()

    // No call: the answer plays by itself, as an automatic request, and the guard keeps
    // listening after the watch ended until that request ends.
    input.simulate([])
    var (model,_,_) = guide("Four.")
    model.show(.tryIt)
    model.startWatching()
    spin(1.4)
    precondition(model.tryIt == .heard("Four.",spoken:true) && !player.received.isEmpty,"plays by itself on an approved output")
    speech.stop()
    precondition(!input.active,"the guard stops listening once the answer ended")

    // A call starts after recognition but before the first audio: the chunk is refused.
    player.received = []
    (model,_,_) = guide("Slow answer.")
    model.show(.tryIt)
    model.startWatching()
    var waited = 0.0
    while !speech.playing && waited < 3 {spin(0.05);waited += 0.05}
    precondition(speech.playing && rig.always.automaticAudio && input.active,"queued as automatic, the guard still listening")
    input.simulate([call])
    spin(0.5)
    precondition(player.received.isEmpty && !speech.playing,"a call before the first audio: nothing plays")
    precondition(model.tryIt == .heard("Slow answer.",spoken:false),"the button stays for a click")

    // A call starts during playback: the listener report stops it at once.
    input.simulate([])
    (model,_,_) = guide("Four.")
    model.show(.tryIt)
    model.startWatching()
    spin(1.4)
    precondition(model.tryIt == .heard("Four.",spoken:true) && input.active)
    speech.start("A longer answer that keeps playing.",automatic:true) {_ in rig.always.automaticAllowed()}
    spin(0.1)
    input.simulate([call])
    rig.host.log = []
    input.changed()
    precondition(rig.host.log == ["hush"] && !speech.playing,"a call during playback stops it")

    // The output's approval is removed while the answer is being prepared: it never plays.
    input.simulate([])
    player.received = []
    (model,_,_) = guide("Slow answer.")
    model.show(.tryIt)
    model.startWatching()
    waited = 0
    while !speech.playing && waited < 3 {spin(0.05);waited += 0.05}
    rig.settings.remove(rig.output!.uid)
    spin(0.5)
    precondition(player.received.isEmpty && !speech.playing,"approval removed: nothing plays")
    // Without an approval the answer waits for the click, which is the person's choice.
    precondition(!rig.always.guidePlaybackAllowed(automatic:true) && rig.always.guidePlaybackAllowed(automatic:false))
    print("PASS Try it call guard: activity ends after the answer, the found answer plays as an automatic request, a call before audio or during playback and a removed approval stop it")
}

/// Monitoring live and automatic, a guide on Try it and Speech wired to both, as the app has
/// them, for the shared-note tests. `watch` starts a Try it watch (the adapter's activity
/// starts with it), `answer` is that watch recognizing an answer.
@MainActor
private final class SharedRig {
    let rig = Rig()
    let guide:SetupGuideModel
    let speech:Speech
    let observer = FakeObserver()
    var starts:[String] = []
    var time = 1_000.0
    init() {
        rig.settings.approve(rig.output!)
        rig.launch()
        rig.defaults.set(true,forKey:SetupState.completedKey)
        rig.always.defaultsChanged()
        rig.overlay = true
        rig.always.probeTick()
        precondition(rig.always.overlayVerified() && rig.host.automatic,"monitoring speaks automatically")
        guide = rig.guide()
        speech = silentSpeech(rig,guide:guide).0
        guide.voiceReady = {true}
        guide.checkPermission = {true}
        guide.observer = observer
        guide.show(.tryIt)
        guide.speak = rig.guideSpeak(speech,guide:guide) { [unowned self] in self.starts.append($0)}
        // Shared notes are timed on this clock from here on.
        rig.always.clock = { [unowned self] in self.time}
    }
    func watch() {
        guide.startWatching()
        rig.always.guideObserving(true)
    }
    func answer(_ text:String) {
        observer.answer?(text)
        rig.always.guideObserving(false)
    }
    func tryIt(_ text:String) {watch();answer(text)}
    func spoken(_ id:UUID)->Bool {rows(rig.archive).first {$0.uuid == id}?.spoken ?? false}
    func record(_ text:String)->UUID {rig.always.record(text,topic:nil,recentTime:nil)!}
    @discardableResult
    func monitor(_ text:String,_ id:UUID)->Int? {rig.monitorSpeak(speech,text,record:id) { [unowned self] in self.starts.append($0)}}
    func done() {speech.stop();rig.done()}
}

// INS-08: Try it and monitoring both recognize the same visible note. Whichever recognizes
// it first plays it once; the other joins: history's record is marked spoken and Try it
// shows it as heard, whether the first playback is still going or already ended. A
// playback that ended unheard is not started again by the other.
@MainActor
func sharedNoteTests() {
    let t = SharedRig()
    defer {t.done()}
    let guide = t.guide, speech = t.speech
    func heard(_ wait:Double = 0.25) {spin(wait)}

    // Try it first, still playing: monitoring's record joins it and is marked spoken.
    t.tryIt("Four.")
    heard()
    precondition(t.starts == ["Four."] && guide.tryIt == .heard("Four.",spoken:true))
    let four = t.record("Four.")
    precondition(t.monitor("Four.",four) != nil)
    precondition(t.starts == ["Four."] && t.spoken(four),"one playback, the record marked spoken")
    speech.stop()

    // Try it first, and its short playback already ended before monitoring confirmed the note.
    t.tryIt("Six.")
    heard()
    speech.stop()
    let six = t.record("Six.")
    precondition(t.monitor("Six.",six) != nil)
    precondition(t.starts == ["Four.","Six."] && t.spoken(six) && !speech.playing,"not played again; marked spoken")

    // Monitoring first, still playing: Try it, watching since before the note, follows it.
    t.watch()
    let eight = t.record("Eight.")
    t.monitor("Eight.",eight)
    heard()
    t.answer("Eight.")
    heard(0.1)
    precondition(t.starts == ["Four.","Six.","Eight."] && guide.tryIt == .heard("Eight.",spoken:true) && t.spoken(eight))
    speech.stop()

    // Monitoring first, already ended: Try it does not play it again, and shows it as heard.
    t.watch()
    let nine = t.record("Nine.")
    t.monitor("Nine.",nine)
    heard()
    speech.stop()
    t.answer("Nine.")
    heard(0.1)
    precondition(t.starts == ["Four.","Six.","Eight.","Nine."] && guide.tryIt == .heard("Nine.",spoken:true) && !speech.playing)

    // Try it's playback was stopped before any audio: monitoring does not play that note a
    // second time, and its record stays unspoken.
    t.tryIt("Ten.")
    speech.stop()
    let ten = t.record("Ten.")
    precondition(t.monitor("Ten.",ten) == nil)
    precondition(t.starts.last == "Ten." && t.starts.count == 5 && !t.spoken(ten))

    // A later identical answer is a new note: it plays normally.
    let again = t.record("Four.")
    t.monitor("Four.",again)
    heard()
    precondition(t.starts.count == 6 && t.spoken(again))
    speech.stop()
    print("PASS one note seen by Try it and monitoring plays once, in either order, and its record is marked spoken (INS-08)")
}

// FINAL-03: a note is shared only while it is provably the same note. After a verified gap
// (no overlay window, or confirmed reads without it), a Skydive process change, monitoring
// restarting or a new Try it watch, the same words are a new note: they play, and their
// record is marked spoken only once that playback is heard. Reads that began before the
// note was noted, reads that prove nothing, and a gap shorter than ReplyGate's do not end it.
@MainActor
func sharedNoteBoundaryTests() {
    let t = SharedRig()
    defer {t.done()}
    let always = t.rig.always, speech = t.speech
    // Try it plays "Four." and it is heard; monitoring has not confirmed that note.
    func played(_ text:String) {
        t.tryIt(text)
        spin(0.25)
        precondition(t.guide.tryIt == .heard(text,spoken:true) && always.sharedNotes > 0)
        speech.stop()
    }
    // Monitoring then accepts the same words: a new note plays, marked spoken only once heard.
    func playsAsNew(_ text:String,_ why:String) {
        let count = t.starts.count
        let id = t.record(text)
        precondition(t.monitor(text,id) != nil && t.starts.count == count + 1,"\(why): played again")
        precondition(!t.spoken(id),"\(why): not spoken before its own audio")
        spin(0.25)
        precondition(t.spoken(id),"\(why): spoken once heard")
        speech.stop()
    }
    func joins(_ text:String,_ why:String) {
        let count = t.starts.count
        let id = t.record(text)
        precondition(t.monitor(text,id) != nil && t.starts.count == count && t.spoken(id),"\(why): the same note")
    }

    // Consecutive identical answers, no overlay window in between for ReplyGate's gap.
    played("Four.")
    t.time += 1
    always.overlayObserved([],at:t.time)
    always.overlayObserved([],at:t.time + AlwaysOn.goneAfter)
    precondition(always.sharedNotes == 0,"a verified gap ends it and keeps nothing")
    playsAsNew("Four.","after the overlay was gone")
    // The overlay stayed, with no marked answer in confirmed reads: also a verified gap.
    played("Five.")
    t.time += 1
    always.overlayObserved([],at:t.time)
    always.overlayObserved([],at:t.time + 0.6)
    always.overlayObserved([],at:t.time + 1.3)
    playsAsNew("Five.","after confirmed reads without it")

    // Not a gap: reads that began before Try it noted it, reads that prove nothing, a read
    // that still shows it, and a gap shorter than ReplyGate's.
    played("Six.")
    always.overlayObserved([],at:t.time - 0.5)
    always.overlayObserved([],at:t.time)
    t.time += 0.1
    always.overlayObserved(nil,at:t.time)
    always.overlayObserved([],at:t.time + 0.2)
    always.overlayObserved(["Six."],at:t.time + 0.8)
    always.overlayObserved([],at:t.time + 1.4)
    always.overlayObserved([],at:t.time + 1.9)
    joins("Six.","reads before it, unproven reads, a read showing it and a short gap")

    // An identical answer after Skydive was replaced by a new process.
    played("Seven.")
    t.rig.running = SkydiveProcess(pid:4343,started:99)
    always.watcher.refresh()
    always.probeTick()
    precondition(always.overlayVerified() && t.rig.host.automatic && always.sharedNotes == 0)
    playsAsNew("Seven.","after Skydive was replaced")

    // An identical answer after monitoring stopped and started again.
    played("Eight.")
    t.rig.always.host.stop()
    t.rig.always.host.start(true)
    playsAsNew("Eight.","after monitoring restarted")

    // The window still bounds it.
    played("Nine.")
    t.time += AlwaysOn.sharedWindow + 1
    playsAsNew("Nine.","after the shared window")

    // Monitoring played a note; a new Try it watch then recognizes the same words: that watch
    // ignored what was on screen when it started, so this is another note, played by Try it.
    let ten = t.record("Ten.")
    t.monitor("Ten.",ten)
    spin(0.25)
    speech.stop()
    let count = t.starts.count
    t.tryIt("Ten.")
    precondition(t.starts.count == count + 1 && t.guide.tryIt == .heard("Ten.",spoken:false),"Try it plays it itself")
    spin(0.25)
    precondition(t.guide.tryIt == .heard("Ten.",spoken:true))
    speech.stop()
    print("PASS shared notes end at a verified gap, a new Skydive, a monitoring restart, a new Try it watch and the window; nothing else ends them (FINAL-03)")
}

// FINAL-04: monitoring's record of a note Try it plays is marked spoken once that playback is
// heard, whether monitoring speaks automatically or not (manual mode records only), and for
// Try it's clicked playback on an output that still needs the question. Both orders; never
// before the audio starts, and nothing plays without the click it needs.
@MainActor
func sharedRecordTests() {
    let t = SharedRig()
    defer {t.done()}
    let always = t.rig.always, speech = t.speech
    // Manual mode: monitoring records, never speaks (Companion.startScan calls only record()).
    t.rig.host.automatic = false

    // Try it plays by itself first; monitoring records while it is being prepared, and after.
    t.tryIt("Four.")
    let four = t.record("Four.")
    precondition(t.starts == ["Four."] && !t.spoken(four),"not spoken before the audio starts")
    spin(0.25)
    precondition(t.spoken(four) && t.guide.tryIt == .heard("Four.",spoken:true),"spoken once heard")
    let late = t.record("Four.")
    precondition(!t.spoken(late),"a second acceptance of the same words is another note")
    speech.stop()
    t.tryIt("Five.")
    spin(0.25)
    let five = t.record("Five.")
    precondition(t.spoken(five),"recorded after Try it's playback was heard: spoken at once")
    speech.stop()
    // Monitoring records first, then Try it (watching since before) plays it by itself.
    t.watch()
    let six = t.record("Six.")
    precondition(!t.spoken(six))
    t.answer("Six.")
    precondition(t.starts.last == "Six." && !t.spoken(six),"not before the audio starts")
    spin(0.25)
    precondition(t.spoken(six))
    speech.stop()

    // An output that still needs the question: nothing plays without the click; the click's
    // playback marks the record once heard, in both orders.
    let desk = OutputInfo(uid:"DESK-SPEAKERS",name:"Desk Speakers",kind:.speaker)
    t.rig.output = desk
    t.watch()
    let seven = t.record("Seven.")
    t.answer("Seven.")
    var count = t.starts.count
    precondition(t.guide.tryIt == .heard("Seven.",spoken:false) && t.starts.count == count,"waits for the click")
    t.guide.playHeard(on:desk.uid)
    precondition(t.starts.count == count + 1 && !t.spoken(seven),"clicked: playing, not yet heard")
    spin(0.25)
    precondition(t.spoken(seven) && t.rig.settings.isApproved(desk.uid))
    speech.stop()
    t.rig.settings.remove(desk.uid)
    t.watch()
    t.answer("Eight.")
    count = t.starts.count
    t.guide.playHeard(on:desk.uid)
    let eight = t.record("Eight.")
    precondition(t.starts.count == count + 1 && !t.spoken(eight),"recorded during the clicked playback: not yet")
    spin(0.25)
    precondition(t.spoken(eight))
    speech.stop()
    t.rig.settings.remove(desk.uid)
    t.watch()
    t.answer("Nine.")
    t.guide.playHeard(on:desk.uid)
    spin(0.25)
    let nine = t.record("Nine.")
    precondition(t.spoken(nine),"recorded after the clicked playback was heard")
    speech.stop()
    // A clicked playback stopped before any audio leaves the record unspoken.
    t.rig.settings.remove(desk.uid)
    t.watch()
    let ten = t.record("Ten.")
    t.answer("Ten.")
    t.guide.playHeard(on:desk.uid)
    speech.stop()
    spin(0.1)
    precondition(!t.spoken(ten) && !t.rig.settings.isApproved(desk.uid))
    precondition(always.sharedNotes > 0)
    print("PASS Try it's playback, automatic or clicked, marks monitoring's record of that note spoken once heard, with monitoring in manual mode, in both orders (FINAL-04)")
}

// VERIFY-02: monitoring and Try it read one note through their own ReplyGate (their own OCR), so
// one can read "It’s four." and the other "it's four". That is one note, as ReplyGate decides
// note identity: in either order, with the first playback still going or already over, it plays
// once, history keeps one record in monitoring's words, marked spoken once that playback is heard,
// and Try it shows its own reading as heard. A new Try it watch while monitoring still plays the
// note in other words follows that playback.
@MainActor
func noteVariantTests() {
    let t = SharedRig()
    defer {t.done()}
    let always = t.rig.always, speech = t.speech
    // A gate that sees a clear overlay, then the note twice; returns what it accepted.
    func confirm(_ gate:inout ReplyGate,_ text:String)->String? {
        t.time += 0.1
        _ = gate.read(blankFrame(),at:t.time)
        t.time += 0.1
        _ = gate.read(noteFrame(text),at:t.time)
        t.time += 0.1
        return gate.read(noteFrame(text),at:t.time)
    }
    // As Companion.startScan: monitoring's gate accepts the note, its capture reports what it
    // showed, the answer is recorded, and its automatic reply goes through speakShared.
    func monitoring(_ gate:inout ReplyGate,_ text:String)->(UUID,Int?) {
        let last = gate.recent.first?.1
        let accepted = confirm(&gate,text)
        precondition(accepted == text,"monitoring's gate accepts its own reading")
        always.overlayObserved(gate.shown,at:t.time)
        let entry = always.recordAccepted(gate,topics:[:],newRecent:gate.recent.first?.1 != last,spoken:accepted)!
        return (entry,t.monitor(text,entry))
    }
    // As SetupObserver: Try it's own gate accepts the note and reports its reading.
    func tryIt(_ gate:inout ReplyGate,_ text:String) {
        let found = confirm(&gate,text)
        precondition(found == text,"Try it's gate accepts its own reading")
        t.answer(text)
    }
    // Monitoring's capture keeps showing the note in its words, longer than a gap.
    func stillShown(_ text:String) {
        for _ in 0..<4 {t.time += 0.5;always.overlayObserved([text],at:t.time)}
    }
    func row(_ id:UUID)->HistoryEntry? {rows(t.rig.archive).first {$0.uuid == id}}
    // POST-02: an accented letter can reach the two observers composed ("é") or decomposed
    // ("e" and a combining accent); both spellings are the same note.
    let variants = [("Four.","Four"),("It’s four.","it's four"),("Twenty–one, then.","twenty-one then!"),
                    ("Caf\u{E9} au lait.","cafe\u{301} au lait"),("Cre\u{300}me bru\u{302}le\u{301}e","Cr\u{E8}me br\u{FB}l\u{E9}e.")]
    for (seen,read) in variants {
        precondition(sameNote(seen,read) && seen != read)
        // Try it first, playing by itself; monitoring then accepts the same note in its words.
        var tryGate = ReplyGate(), monitorGate = ReplyGate()
        var starts = t.starts.count, saved = rows(t.rig.archive).count
        t.watch()
        tryIt(&tryGate,read)
        spin(0.25)
        precondition(t.starts.count == starts + 1 && t.starts.last == read && t.guide.tryIt == .heard(read,spoken:true))
        let (first,ticket) = monitoring(&monitorGate,seen)
        precondition(ticket != nil && t.starts.count == starts + 1,"\(seen) / \(read): Try it first, one playback")
        precondition(rows(t.rig.archive).count == saved + 1 && row(first)?.text == seen && row(first)?.spoken == true,
                     "one record, in monitoring's words, marked spoken")
        let notes = always.sharedNotes
        stillShown(seen)
        precondition(always.sharedNotes == notes,"monitoring's reading of the note keeps it")
        speech.stop()
        t.time += AlwaysOn.sharedWindow + 1

        // Monitoring first, playing; Try it (watching since before) then accepts it in its words.
        tryGate = ReplyGate(); monitorGate = ReplyGate()
        starts = t.starts.count; saved = rows(t.rig.archive).count
        t.watch()
        let (second,played) = monitoring(&monitorGate,seen)
        precondition(played != nil && t.starts.count == starts + 1 && t.starts.last == seen)
        precondition(row(second)?.spoken == false,"not before its audio")
        spin(0.25)
        precondition(row(second)?.spoken == true)
        tryIt(&tryGate,read)
        spin(0.1)
        precondition(t.starts.count == starts + 1 && t.guide.tryIt == .heard(read,spoken:true),"\(seen) / \(read): monitoring first, one playback")
        precondition(rows(t.rig.archive).count == saved + 1 && row(second)?.text == seen)

        // A new Try it watch (a new note for it) while monitoring still plays these words: it
        // follows that playback instead of starting the note again.
        precondition(speech.playing && speech.answer == seen)
        tryGate = ReplyGate()
        t.watch()
        tryIt(&tryGate,read)
        spin(0.1)
        precondition(t.starts.count == starts + 1 && speech.answer == seen && t.guide.tryIt == .heard(read,spoken:true),
                     "\(seen) / \(read): follows the playing note")
        precondition(rows(t.rig.archive).count == saved + 1)
        speech.stop()
        t.time += AlwaysOn.sharedWindow + 1

        // Try it first and its playback already over: monitoring's reading does not play it again.
        tryGate = ReplyGate(); monitorGate = ReplyGate()
        starts = t.starts.count; saved = rows(t.rig.archive).count
        t.watch()
        tryIt(&tryGate,read)
        spin(0.25)
        speech.stop()
        let (third,joined) = monitoring(&monitorGate,seen)
        precondition(joined != nil && t.starts.count == starts + 1 && !speech.playing,"\(seen) / \(read): Try it's ended playback is not repeated")
        precondition(rows(t.rig.archive).count == saved + 1 && row(third)?.text == seen && row(third)?.spoken == true)
        t.time += AlwaysOn.sharedWindow + 1

        // Monitoring first and its playback already over: Try it's reading does not play it again.
        tryGate = ReplyGate(); monitorGate = ReplyGate()
        starts = t.starts.count; saved = rows(t.rig.archive).count
        t.watch()
        let (fourth,_) = monitoring(&monitorGate,seen)
        spin(0.25)
        speech.stop()
        tryIt(&tryGate,read)
        spin(0.1)
        precondition(t.starts.count == starts + 1 && !speech.playing && t.guide.tryIt == .heard(read,spoken:true),
                     "\(seen) / \(read): monitoring's ended playback is not repeated")
        precondition(rows(t.rig.archive).count == saved + 1 && row(fourth)?.spoken == true)
        t.time += AlwaysOn.sharedWindow + 1
    }
    print("PASS one note read differently by monitoring and Try it (case, punctuation, apostrophes, dashes, composed or decomposed accents) plays once in either order, with one history record marked spoken (VERIFY-02)")
}

// POST-01: monitoring plays a note on A; the default output moves to B and the route-change
// callback has not run yet, so A's request is still the current one. Try it recognized the same
// note during that playback (B is not approved, so it did not play by itself) and its button
// names B. A click on it never follows A's ticket: the request it follows must be bound to B, so
// A's audio can never approve B. It starts a new request on B instead.
@MainActor
func tryItClickTicketTests() {
    let t = SharedRig()
    defer {t.done()}
    let rig = t.rig, guide = t.guide, speech = t.speech
    let a = rig.output!
    let b = OutputInfo(uid:"CONFERENCE-B",name:"Conference Speaker",kind:.unknown)
    t.watch()
    let id = t.record("Four.")
    precondition(t.monitor("Four.",id) != nil && t.starts == ["Four."],"monitoring plays the note on A")
    spin(0.1)
    precondition(speech.playing && speech.output?.uid == a.uid)
    let ticketA = speech.utterance!.id
    rig.output = b
    t.answer("Four.")
    precondition(guide.tryIt == .heard("Four.",spoken:false) && guide.shownOutput == b,"B is not approved: the button names B")
    precondition(speech.playing && speech.utterance?.id == ticketA,"the route-change callback has not run yet")
    guide.playHeard(on:b.uid)
    precondition(guide.pendingPlay?.ticket != ticketA,"a click that named B never follows A's ticket")
    precondition(!rig.settings.isApproved(b.uid),"nothing approves B before B's own audio")
    spin(0.25)
    precondition(t.starts == ["Four.","Four."] && speech.output?.uid == b.uid,"the click starts a request bound to B")
    precondition(guide.tryIt == .heard("Four.",spoken:true) && rig.settings.isApproved(b.uid),"B is approved by its own audio")
    print("PASS a Try it click never follows another output's playback of the same note: it plays on the output it named (POST-01)")
}

// FINAL-02: the click names output A; the route moves to B before the request reads it.
// Nothing plays and nothing is approved: neither B (never confirmed, its warning never shown)
// nor A (not where anything played). The button then names B.
@MainActor
func confirmedOutputTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.launch()
    let guide = rig.guide()
    let (speech,_) = silentSpeech(rig,guide:guide)
    var spoken:[String] = []
    guide.voiceReady = {true}
    guide.checkPermission = {true}
    guide.speak = rig.guideSpeak(speech,guide:guide) {spoken.append($0)}
    let observer = FakeObserver()
    guide.observer = observer
    let a = OutputInfo(uid:"HEADSET-A",name:"Headset",kind:.unknown)
    let b = OutputInfo(uid:"CONFERENCE-B",name:"Conference Speaker",kind:.unknown)
    rig.output = a
    guide.show(.tryIt)
    guide.startWatching()
    observer.answer?("Four.")
    precondition(guide.tryIt == .heard("Four.",spoken:false) && guide.shownOutput == a && spoken.isEmpty)
    // The click validates A; every later read says B.
    var reads = 0
    guide.output = { reads += 1;return reads == 1 ? a : b }
    rig.output = b
    guide.playHeard(on:a.uid)
    spin(0.25)
    precondition(spoken.isEmpty && !speech.playing && guide.pendingPlay == nil,"nothing plays on B")
    precondition(rig.settings.approved.isEmpty,"neither B nor A is approved")
    precondition(guide.tryIt == .heard("Four.",spoken:false) && guide.shownOutput == b,"the button now names B")
    // The request starts on A and is heard there while the guide's later reads say B: the
    // approval stays bound to A, which is not the output now, so B is never approved.
    reads = 0
    guide.output = { reads += 1;return reads == 1 ? a : b }
    rig.output = a
    guide.playHeard(on:a.uid)
    precondition(spoken == ["Four."] && guide.pendingPlay?.uid == a.uid,"bound to the output the click named")
    spin(0.25)
    precondition(guide.tryIt == .heard("Four.",spoken:true) && rig.settings.approved.isEmpty,"A's audio never approves B")
    speech.stop()
    // Positive control: heard on the output the click named, exactly that output is approved.
    guide.output = {a}
    guide.startWatching()
    observer.answer?("Five.")
    guide.playHeard(on:a.uid)
    spin(0.25)
    precondition(rig.settings.approved.map(\.uid) == [a.uid])
    speech.stop()
    print("PASS a click approves only the output it named: a route change before the request plays nothing and approves nothing (FINAL-02)")
}

// FINAL-01: the Done screen's footer action is bound to what the screen showed. "Finish
// later" never completes setup, even if the permission and a pending voice install became
// ready before the click: no login item, no monitoring, no history. "Done" whose permission
// went away before the click completes nothing and stays on Done, showing what is missing.
@MainActor
func doneScreenTests() {
    let rig = Rig()
    defer {rig.done()}
    rig.launch()
    var voice = false, permission = false, closes = 0
    let guide = rig.guide()
    guide.voiceReady = {voice}
    guide.checkPermission = {permission}
    guide.close = {closes += 1}
    var completed:Bool {rig.defaults.bool(forKey:SetupState.completedKey)}
    guide.begin()
    guide.show(.done)
    precondition(!guide.requirementsMet)
    let later = guide.doneAction(choicesShown:guide.requirementsMet)
    voice = true; permission = true // the install finished and Screen Recording was allowed
    later()
    precondition(!completed && closes == 1 && rig.defaults.bool(forKey:SetupGuideModel.dismissedKey),"Finish later only closes")
    rig.always.defaultsChanged()
    rig.settings.registerOnFirstLaunch()
    precondition(rig.login.registers == 0 && rig.host.log.isEmpty && !rig.host.enabled,"no login item, no monitoring")
    precondition(rig.always.record("After Finish later.",topic:nil,recentTime:nil) == nil && !rig.archive.fileExists,"no history")
    // Reopened: the screen now shows the three choices. Its "Done" was drawn, then the
    // permission went away before the click.
    guide.begin(fromMenu:true)
    guide.show(.done)
    precondition(guide.requirementsMet)
    let done = guide.doneAction(choicesShown:guide.requirementsMet)
    permission = false
    done()
    precondition(!completed && closes == 1 && guide.step == .done && !guide.requirementsMet,"stays on Done, incomplete")
    precondition(rig.login.registers == 0 && rig.host.log.isEmpty)
    // The once-a-second refresh on Done brings the choices back when the permission does.
    permission = true
    guide.tick()
    precondition(guide.requirementsMet)
    guide.doneAction(choicesShown:guide.requirementsMet)()
    precondition(completed && closes == 2 && rig.login.registers == 1,"Done completes")
    rig.always.defaultsChanged()
    precondition(rig.host.log == ["watch"])
    print("PASS the Done screen: Finish later only closes, whatever became ready; Done rechecks and stays when something went away (FINAL-01)")
}

// Neon round 4: a controller dropped while its fallback check runs leaves no repeating timer
// on the main run loop.
@MainActor
func timerTeardownTests() {
    weak var timer:Timer?
    weak var controller:AlwaysOn?
    autoreleasepool {
        let rig = Rig()
        rig.always.micSnapshot = {nil}
        rig.always.playback(.queued(Utterance(id:1,text:"Four.",uuid:nil,automatic:true)))
        precondition(rig.always.fallbackRunning)
        timer = rig.always.fallbackTimer
        controller = rig.always
        rig.done(stopMonitoring:false)
    }
    spin(0.1)
    precondition(controller == nil && timer == nil,"the fallback timer ends with its controller")
    print("PASS a dropped controller leaves no fallback timer running (Neon round 4)")
}

// INS-03: the call guard could not install its process-list listener, or one process's
// listener. A call that starts after a single-chunk answer is fully buffered sends no
// notice, yet the bounded fallback check stops that answer within its interval, and nothing
// polls once the answer ended or while no automatic audio plays.
@MainActor
func bufferedCallTests() {
    for brokenList in [true,false] {
        let fake = FakeProcesses()
        if brokenList {
            fake.listAddFailures = 1_000
        } else {
            fake.objects = [30]
            fake.inputAddFails = [30]
            fake.process(30,pid:9030,capturing:false)
        }
        fake.bundleID = "us.zoom.xos"
        let rig = Rig(input:InputActivity(api:fake.api,retryDelays:[60]))
        defer {rig.done()}
        let input = rig.always.input
        rig.always.micSnapshot = {input.state}
        // The fresh one-time read still works: it names the call (positive attribution only).
        rig.always.micReadNow = {fake.api.entries()}
        rig.settings.approve(rig.output!)
        rig.launch()
        rig.defaults.set(true,forKey:SetupState.completedKey)
        rig.always.defaultsChanged()
        rig.overlay = true
        rig.always.probeTick()
        precondition(rig.always.overlayVerified() && rig.host.automatic)
        input.flush()
        precondition(brokenList ? input.state == nil : input.state?.complete == false,"the snapshot cannot be trusted")
        precondition(!rig.always.fallbackRunning,"no automatic audio: no polling")
        let (speech,player) = silentSpeech(rig)
        rig.always.host.stopAutomaticSpeech = {rig.host.log.append("hush");speech.stop()}
        rig.host.log = []
        precondition(rig.always.automaticAllowed())
        speech.start("Four.",automatic:true) {_ in rig.always.automaticAllowed()}
        var waited = 0.0
        while player.received.isEmpty && waited < 2 {spin(0.02);waited += 0.02}
        precondition(speech.playing && speech.buffered && !player.received.isEmpty,"the whole answer is buffered")
        precondition(rig.always.fallbackRunning,"the fallback check runs while that audio plays")
        // The call starts: no Core Audio notice reaches the guard.
        if brokenList {
            fake.objects = [31]
            fake.process(31,pid:9031,capturing:true)
        } else {fake.capture(30,true)}
        spin(AlwaysOn.fallbackInterval + 0.25)
        precondition(rig.host.log == ["hush"] && !speech.playing,"stopped within the fallback interval")
        precondition(!rig.always.fallbackRunning,"no polling after the answer ended")
        spin(AlwaysOn.fallbackInterval * 2)
        precondition(rig.host.log == ["hush"] && !rig.always.fallbackRunning)
    }
    print("PASS a call during a fully buffered answer stops it when the call guard's listeners failed, and nothing polls afterwards (INS-03)")
}

@MainActor
func integrationTests() throws {
    setupAdapterTests()
    guideCallGuardTests()
    beforeSetupTests()
    guideCompletionTests()
    guideChoiceTests()
    historyDisclosureTests()
    try dataRemovalTests()
    recordToSpokenTests()
    replacementTests()
    sharedNoteTests()
    sharedNoteBoundaryTests()
    sharedRecordTests()
    noteVariantTests()
    tryItClickTicketTests()
    confirmedOutputTests()
    doneScreenTests()
    timerTeardownTests()
    bufferedCallTests()
    try historyReplayTests()
}
