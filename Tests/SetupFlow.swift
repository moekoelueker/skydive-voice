import AppKit
import CoreAudio
import CryptoKit
import Darwin

// The Setup Guide's state machine, the Try it step against a fake observer, the
// compatibility notice matrix, diagnostics hygiene, data removal and folder modes.

@MainActor
final class FakeObserver:SetupObserving {
    var answer:((String)->Void)?
    var timeout:((TryItProblem?)->Void)?
    var starts = 0, cancels = 0
    func start(onAnswer:@escaping (String)->Void,onTimeout:@escaping (TryItProblem?)->Void) {starts += 1;answer = onAnswer;timeout = onTimeout}
    func cancel() {cancels += 1}
}

/// GuidePlay with readable arguments for the checks below.
enum GuidePlayCheck {
    @MainActor static func play(_ ticket:Int,_ uid:String?,approves:Bool,tryIt:Bool)->SetupGuideModel.GuidePlay {
        SetupGuideModel.GuidePlay(ticket:ticket,uid:uid,approves:approves,tryIt:tryIt)
    }
}

@MainActor
private final class Harness {
    let suite = "skydive-voice-setup-\(UUID().uuidString)"
    let defaults:UserDefaults
    var voice = false, permission = false
    var output:OutputInfo? = OutputInfo(uid:"HP",name:"Headphones",kind:.headphones)
    var spoken:[String] = [], closes = 0, completions = 0, dismissals = 0, tickets = 0, autoPlay = true
    var automatic:[Bool] = []
    var confirmed:[String?] = []
    var problem = TryItProblem.noMarker
    let observer = FakeObserver()
    let login = FakeLogin()
    init(_ seed:[String:Any] = [:]) {
        defaults = UserDefaults(suiteName:suite)!
        for (key,value) in seed {defaults.set(value,forKey:key)}
    }
    func model(needsMove:Bool = false) -> SetupGuideModel {
        let general = GeneralSettings(defaults:defaults,login:login,needsMove:{needsMove})
        let model = SetupGuideModel(defaults:defaults,needsMove:needsMove,general:general)
        model.voiceReady = {self.voice}
        model.checkPermission = {self.permission}
        model.askPermission = {self.permission}
        model.output = {self.output}
        model.speak = { text,automatic,output in
            self.spoken.append(text)
            self.automatic.append(automatic)
            self.confirmed.append(output)
            self.tickets += 1
            return self.tickets
        }
        model.test = {self.tickets += 1;return self.tickets}
        model.mayAutoPlay = {self.autoPlay}
        model.diagnose = {self.problem}
        model.close = {self.closes += 1}
        model.didComplete = {self.completions += 1}
        model.didDismiss = {self.dismissals += 1}
        model.observer = observer
        return model
    }
    var completed:Bool {defaults.bool(forKey:SetupState.completedKey)}
    func done() {defaults.removePersistentDomain(forName:suite)}
}

func setupFlowTests() throws {
    MainActor.assumeIsolated {
        // A fresh install: the step survives the Screen Recording relaunch, nothing
        // arms before Done, and Done completes only with the voice and the permission.
        let fresh = Harness()
        precondition(!SetupGuideModel.upgrading(fresh.defaults))
        fresh.defaults.set(true,forKey:"welcomed") // written later by the 1.0 menu; must not flip the answer
        precondition(!SetupGuideModel.upgrading(fresh.defaults))
        precondition(SetupGuideModel.opensAtLaunch(fresh.defaults,needsMove:false))
        precondition(!SetupGuideModel.startsUpdates(fresh.defaults,needsMove:false),"no update prompt during setup")
        var model = fresh.model()
        model.begin()
        precondition(model.step == .welcome && !model.upgrading)
        model.next()
        precondition(model.step == .voice && fresh.defaults.integer(forKey:SetupState.stepKey) == SetupGuideModel.Step.voice.rawValue)
        fresh.voice = true
        model.next()
        model.requestPermission()
        precondition(model.step == .permission && model.askedPermission && !model.permission)
        fresh.permission = true // granted in System Settings; macOS relaunches the app
        precondition(SetupGuideModel.opensAtLaunch(fresh.defaults,needsMove:false) && !fresh.completed)
        model = fresh.model()
        model.begin()
        precondition(model.step == .permission && model.permission,"resumes at the permission step")
        model.next()
        precondition(model.step == .instructions && !fresh.completed)
        model.next(); model.next(); model.next()
        precondition(model.step == .done && !fresh.completed && fresh.completions == 0)
        model.history = false
        model.finish()
        precondition(fresh.completed && fresh.completions == 1 && fresh.closes == 1)
        precondition(fresh.defaults.object(forKey:SetupState.historyEnabledKey) as? Bool == false)
        // Untouched switches keep the value in effect (automatic start on by default) and
        // write nothing (INS-05); the flipped history switch is written.
        precondition(fresh.login.registers == 1 && fresh.login.status == .enabled && model.general.autoStart
                     && fresh.defaults.object(forKey:GeneralSettings.autoStartKey) == nil)
        precondition(!fresh.defaults.bool(forKey:SetupState.migratedFrom04Key))
        precondition(!SetupGuideModel.opensAtLaunch(fresh.defaults,needsMove:false) && SetupGuideModel.startsUpdates(fresh.defaults,needsMove:false))
        model.begin(fromMenu:true)
        precondition(model.step == .welcome,"reopening after completion starts the tour")
        fresh.done()

        // Skip remembers the dismissal, never completes, and reopening resumes the step.
        let skip = Harness()
        model = skip.model()
        model.begin(); model.next(); model.next()
        model.dismiss()
        precondition(!skip.completed && skip.defaults.bool(forKey:SetupGuideModel.dismissedKey) && skip.closes == 1)
        precondition(skip.dismissals == 1,"Skip starts updates (Check for Updates works without a relaunch)")
        precondition(!SetupGuideModel.opensAtLaunch(skip.defaults,needsMove:false))
        precondition(SetupGuideModel.startsUpdates(skip.defaults,needsMove:false))
        model = skip.model()
        model.begin(fromMenu:true)
        precondition(model.step == .permission,"Finish Setup resumes where it stopped")
        // REV-12: reopened from the menu, the guide is being continued: the Screen Recording
        // request's relaunch opens it again at the permission step.
        model.requestPermission()
        precondition(SetupGuideModel.opensAtLaunch(skip.defaults,needsMove:false),"the relaunch reopens the guide")
        let relaunched = skip.model()
        relaunched.begin()
        precondition(relaunched.step == .permission,"at the permission step")
        model.show(.done)
        model.doneAction(choicesShown:model.requirementsMet)() // nothing installed yet: Finish later
        precondition(!skip.completed && skip.closes == 2 && skip.completions == 0)
        skip.voice = true; skip.permission = true
        model.show(.done); model.doneAction(choicesShown:model.requirementsMet)()
        precondition(skip.completed && !skip.defaults.bool(forKey:SetupGuideModel.dismissedKey))
        skip.done()

        // A 0.4 upgrade is recognized once. The relaunch after Screen Recording resumes
        // the guide at its step even though the voice and permission now work (Neon D2):
        // it completes only from Done, which records the migration.
        let upgrade = Harness(["speed":1.25,"welcomed":true])
        precondition(SetupGuideModel.upgrading(upgrade.defaults))
        model = upgrade.model()
        model.begin()
        model.show(.permission)
        upgrade.voice = true; upgrade.permission = true // granted; macOS relaunches the app
        precondition(SetupGuideModel.opensAtLaunch(upgrade.defaults,needsMove:false) && !upgrade.completed)
        model = upgrade.model()
        precondition(model.upgrading)
        model.begin()
        precondition(model.step == .permission && !upgrade.completed,"resumes, never completes by itself")
        model.show(.done)
        model.finish()
        precondition(upgrade.completed && upgrade.defaults.bool(forKey:SetupState.migratedFrom04Key))
        upgrade.done()
        let shortcutsOnly = Harness(["shortcuts":Data()])
        precondition(SetupGuideModel.upgrading(shortcutsOnly.defaults))
        shortcutsOnly.done()

        // The move gate: only that step, nothing completes, no updates, always shown.
        let moving = Harness([SetupState.completedKey:true])
        model = moving.model(needsMove:true)
        model.begin()
        precondition(model.step == .move)
        model.show(.voice)
        precondition(model.step == .move)
        moving.voice = true; moving.permission = true
        model.finish()
        precondition(SetupGuideModel.opensAtLaunch(moving.defaults,needsMove:true) && !SetupGuideModel.startsUpdates(moving.defaults,needsMove:true))
        precondition(moving.defaults.object(forKey:SetupState.stepKey) == nil,"the move gate is never saved as a step")
        moving.done()

        // Test: the sample approves a private output once that sample is heard there,
        // never speakers, and nothing else (another request, a route change, leaving the
        // step, a sample that never played) approves anything.
        func heard(_ ticket:Int)->PlaybackEvent {.audible(Utterance(id:ticket,text:"x",uuid:nil,automatic:false))}
        func failed(_ ticket:Int)->PlaybackEvent {.ended(Utterance(id:ticket,text:"x",uuid:nil,automatic:false),audible:false)}
        let sample = Harness()
        sample.voice = true; sample.permission = true
        model = sample.model()
        model.show(.test)
        model.playSample()
        precondition(model.pendingPlay == GuidePlayCheck.play(1,"HP",approves:true,tryIt:false) && !model.general.isApproved("HP"))
        model.playback(heard(77))
        precondition(!model.general.isApproved("HP"),"unrelated playback (History replay) never approves")
        model.playback(heard(1))
        precondition(model.general.isApproved("HP") && model.general.approved.map(\.name) == ["Headphones"] && model.pendingPlay == nil)
        sample.output = OutputInfo(uid:"SPK",name:"MacBook Pro Speakers",kind:.speaker)
        model.playSample()
        model.playback(heard(2))
        precondition(!model.general.isApproved("SPK"),"speakers are never approved silently from Test")
        sample.output = OutputInfo(uid:"HP2",name:"Studio Headphones",kind:.headphones)
        model.playSample()
        model.playback(failed(3))
        model.playback(heard(3))
        precondition(!model.general.isApproved("HP2"),"a sample that never played approves nothing")
        model.playSample()
        sample.output = OutputInfo(uid:"HP3",name:"Other",kind:.headphones)
        model.playback(heard(4))
        precondition(!model.general.isApproved("HP2") && !model.general.isApproved("HP3"),"route changed before audio")
        sample.output = OutputInfo(uid:"HP2",name:"Studio Headphones",kind:.headphones)
        model.playSample()
        model.show(.tryIt)
        model.playback(heard(5))
        precondition(!model.general.isApproved("HP2"),"leaving the step drops the pending approval")
        // INS-01: who can hear an output is classified positively. Only outputs Core Audio
        // identifies as headphones are private and approved by the Test sample; a Bluetooth
        // conference speaker, a USB speakerphone, any other transport and anything that
        // cannot be read take the question that warns people nearby may hear answers.
        typealias Read = (transport:UInt32?,source:UInt32?,uid:String?)
        let outputs:[(String,Read,OutputKind)] = [
            ("wired headphones",(kAudioDeviceTransportTypeBuiltIn,OutputIdentity.headphoneSource,"BuiltInHeadphoneOutputDevice"),.headphones),
            ("headphone jack, source unreadable",(kAudioDeviceTransportTypeBuiltIn,nil,"BuiltInHeadphoneOutputDevice"),.headphones),
            ("built-in speakers",(kAudioDeviceTransportTypeBuiltIn,OutputIdentity.internalSpeakerSource,"BuiltInSpeakerDevice"),.speaker),
            ("built-in speakers, source unreadable",(kAudioDeviceTransportTypeBuiltIn,nil,"BuiltInSpeakerDevice"),.speaker),
            ("built-in, another source",(kAudioDeviceTransportTypeBuiltIn,0x6c696e65,"BuiltInLineOutputDevice"),.unknown),
            ("built-in, nothing readable",(kAudioDeviceTransportTypeBuiltIn,nil,nil),.unknown),
            ("HDMI display",(kAudioDeviceTransportTypeHDMI,nil,"HDMI-1"),.speaker),
            ("DisplayPort display",(kAudioDeviceTransportTypeDisplayPort,nil,"DP-1"),.speaker),
            ("AirPlay",(kAudioDeviceTransportTypeAirPlay,nil,"AirPlay-1"),.speaker),
            ("Bluetooth conference speaker",(kAudioDeviceTransportTypeBluetooth,nil,"00-11-22-33-44-55:output"),.unknown),
            ("Bluetooth LE earbuds",(kAudioDeviceTransportTypeBluetoothLE,nil,"66-77-88-99-AA-BB:output"),.unknown),
            ("USB speakerphone",(kAudioDeviceTransportTypeUSB,nil,"AppleUSBAudioEngine:Speakerphone:1"),.unknown),
            ("USB headphones named so",(kAudioDeviceTransportTypeUSB,nil,"AppleUSBAudioEngine:Headphones:1"),.unknown),
            ("virtual device",(kAudioDeviceTransportTypeVirtual,nil,"VirtualCable"),.unknown),
            ("aggregate device",(kAudioDeviceTransportTypeAggregate,nil,"Aggregate"),.unknown),
            ("transport unreadable",(nil,nil,"BuiltInHeadphoneOutputDevice"),.unknown),
        ]
        model.show(.test)
        for (label,read,expected) in outputs {
            let kind = OutputIdentity.kind(transport:read.transport,dataSource:read.source,uid:read.uid)
            precondition(kind == expected,"\(label): \(kind)")
            let uid = "OUT-\(label)"
            sample.output = OutputInfo(uid:uid,name:label,kind:kind)
            model.playSample()
            guard let ticket = model.pendingPlay?.ticket else {preconditionFailure("\(label): no sample")}
            model.playback(heard(ticket))
            precondition(model.general.isApproved(uid) == (expected == .headphones),"\(label): approved silently from Test")
        }
        let speakerphone = OutputInfo(uid:"USB-SPK",name:"Speakerphone",kind:.unknown)
        precondition(speakerphone.promptTitle == "Speak on Speakerphone?" && speakerphone.promptDetail == "If this is a speaker, people nearby will hear answers.")
        sample.done()

        // Try it: success speaks once on an approved output (marked spoken once heard),
        // an unapproved output waits for the button that names it, a timeout explains,
        // and leaving or closing cancels the watch.
        let trial = Harness()
        trial.voice = true; trial.permission = true
        model = trial.model()
        model.general.approve(trial.output!)
        model.show(.tryIt)
        model.startWatching()
        precondition(model.tryIt == .watching && trial.observer.starts == 1)
        trial.observer.answer?("Four.")
        precondition(model.tryIt == .heard("Four.",spoken:false) && trial.spoken == ["Four."] && model.pendingPlay?.ticket == 1)
        model.playback(heard(1))
        precondition(model.tryIt == .heard("Four.",spoken:true) && model.pendingPlay == nil)
        trial.observer.answer?("Four.")
        precondition(trial.spoken == ["Four."],"spoken once")
        // Synthesis fails: never reported as spoken; the button comes back.
        model.startWatching()
        trial.observer.answer?("Six.")
        model.playback(failed(2))
        precondition(model.tryIt == .heard("Six.",spoken:false) && model.pendingPlay == nil)
        // The call guard holds an approved output's answer for a click.
        trial.autoPlay = false
        model.startWatching()
        trial.observer.answer?("Seven.")
        precondition(model.tryIt == .heard("Seven.",spoken:false) && trial.spoken == ["Four.","Six."])
        trial.autoPlay = true
        // Unapproved speakers: the button names them and warns, and approves only once heard.
        trial.output = OutputInfo(uid:"SPK",name:"MacBook Pro Speakers",kind:.speaker)
        model.startWatching()
        trial.observer.answer?("Eight.")
        precondition(model.tryIt == .heard("Eight.",spoken:false) && trial.spoken == ["Four.","Six."])
        precondition(model.shownOutput?.promptTitle == "Always speak on MacBook Pro Speakers?" && model.shownOutput?.promptDetail == "People nearby will hear answers.")
        model.playHeard(on:"HP")
        precondition(trial.spoken == ["Four.","Six."] && model.shownOutput?.uid == "SPK","the output changed under the button: nothing plays")
        model.playHeard(on:"SPK")
        precondition(trial.spoken == ["Four.","Six.","Eight."] && !model.general.isApproved("SPK"),"not before it is heard")
        model.playback(heard(99))
        precondition(!model.general.isApproved("SPK"))
        model.playback(heard(3))
        precondition(model.general.isApproved("SPK") && model.tryIt == .heard("Eight.",spoken:true))
        // INS-01: an unidentified output (a USB speakerphone) is not approved either: the
        // answer waits for the button that says people nearby may hear it.
        trial.output = OutputInfo(uid:"USB-SPK",name:"Speakerphone",kind:.unknown)
        model.startWatching()
        trial.observer.answer?("Nine.")
        precondition(model.tryIt == .heard("Nine.",spoken:false) && !trial.spoken.contains("Nine.") && !model.general.isApproved("USB-SPK"))
        precondition(model.shownOutput?.promptDetail == "If this is a speaker, people nearby will hear answers.")
        model.playHeard(on:"USB-SPK")
        precondition(trial.spoken.last == "Nine." && !model.general.isApproved("USB-SPK"),"not before it is heard")
        model.playback(heard(trial.tickets))
        precondition(model.general.isApproved("USB-SPK") && model.tryIt == .heard("Nine.",spoken:true))
        // REV-04: answers that played by themselves went out as automatic requests; the
        // clicks on the buttons that name the output are the person's own choice, and carry
        // the output they named (FINAL-02).
        precondition(trial.automatic == [true,true,false,false],"automatic only without a click: \(trial.automatic)")
        precondition(trial.confirmed == [nil,nil,"SPK","USB-SPK"],"\(trial.confirmed)")
        // FINAL-02: the click validated output A, every later read says B. The request carries
        // A, and A's audio approves nothing while B is the output: B was never confirmed.
        trial.output = OutputInfo(uid:"USB-A",name:"Headset",kind:.unknown)
        model.startWatching()
        trial.observer.answer?("Ten.")
        var reads = 0
        let b = OutputInfo(uid:"USB-B",name:"Conference Speaker",kind:.unknown)
        model.output = { reads += 1;return reads == 1 ? trial.output : b }
        model.playHeard(on:"USB-A")
        precondition(trial.confirmed.last == "USB-A" && model.pendingPlay?.uid == "USB-A","the confirmed output travels with the request")
        model.playback(heard(trial.tickets))
        precondition(!model.general.isApproved("USB-B") && !model.general.isApproved("USB-A"),"neither B nor A")
        model.output = {trial.output}
        model.startWatching()
        trial.observer.timeout?(nil)
        precondition(model.tryIt == .problem(.noMarker))
        model.startWatching()
        trial.observer.timeout?(.permission)
        precondition(model.tryIt == .problem(.permission),"a reason from the observer wins over the diagnosis")
        // REV-11: Try again from a heard answer; the answer never comes back after leaving,
        // a lock, removal or closing, and an answer that played by itself stops with them.
        var stopped:[Int] = []
        model.cancelPlay = {stopped.append($0)}
        trial.output = OutputInfo(uid:"HP",name:"Headphones",kind:.headphones)
        model.startWatching()
        trial.observer.answer?("SENTINEL ANSWER.")
        precondition(model.tryIt == .heard("SENTINEL ANSWER.",spoken:false) && model.automaticTicket != nil)
        let starts = trial.observer.starts
        model.startWatching()
        precondition(model.tryIt == .watching && trial.observer.starts == starts + 1 && model.pendingPlay == nil,"Try again")
        trial.observer.answer?("SENTINEL ANSWER.")
        model.show(.done)
        precondition(model.tryIt == .idle,"leaving drops the answer")
        model.show(.tryIt)
        precondition(model.tryIt == .idle,"coming back starts clean")
        for (name,end) in [("lock",{model.suspend()}),("removal",{model.forgetForRemoval()}),("close",{model.dismiss()})] as [(String,()->Void)] {
            model.show(.tryIt)
            model.startWatching()
            trial.observer.answer?("SENTINEL ANSWER.")
            let ticket = model.automaticTicket
            precondition(ticket != nil && model.tryIt == .heard("SENTINEL ANSWER.",spoken:false))
            end()
            precondition(model.tryIt == .idle && model.pendingPlay == nil && model.automaticTicket == nil,"\(name) drops the answer")
            precondition(stopped.last == ticket,"\(name) stops the answer that played by itself")
            model.begin(fromMenu:true)
            model.show(.tryIt)
            precondition(model.tryIt == .idle,"reopened after \(name): no earlier answer")
        }
        // The answer ended by itself: nothing left to stop.
        model.show(.tryIt)
        model.startWatching()
        trial.observer.answer?("Ended.")
        let ended = model.automaticTicket!
        model.playback(.ended(Utterance(id:ended,text:"Ended.",uuid:nil,automatic:true),audible:true))
        let count = stopped.count
        model.dismiss()
        precondition(stopped.count == count && model.automaticTicket == nil)
        model.show(.tryIt)
        model.startWatching()
        let cancels = trial.observer.cancels
        model.show(.done)
        precondition(model.tryIt == .idle && trial.observer.cancels > cancels)
        trial.observer.answer?("Late.")
        precondition(model.tryIt == .idle && !trial.spoken.contains("Late."),"a late answer after cancel is ignored")
        model.show(.tryIt)
        model.startWatching()
        model.dismiss()
        precondition(model.tryIt == .idle,"closing the guide stops the watch")
        trial.permission = false
        let startsBefore = trial.observer.starts
        model.startWatching()
        precondition(model.tryIt == .problem(.permission) && trial.observer.starts == startsBefore)
        // Voice files missing: Try it says so and offers the Voice step (Neon D5).
        trial.permission = true
        trial.voice = false
        model.startWatching()
        precondition(model.tryIt == .problem(.noVoice) && trial.observer.starts == startsBefore)
        trial.done()

        // The guide's once-a-second refresh runs only while its window is on screen
        // (Opus L2, Neon D1), and hiding it ends Try it's watch (SV-06).
        let windowed = Harness()
        windowed.voice = true; windowed.permission = true
        let guide = windowed.model()
        let window = SetupGuideWindow(model:guide,installer:VoiceInstaller(root:FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-none")),
                                      display:Display(),coldStart:{false})
        precondition(!window.ticking,"no timer for a guide that is not on screen")
        window.visibilityChanged(true)
        precondition(window.ticking)
        guide.show(.tryIt)
        guide.startWatching()
        precondition(guide.tryIt == .watching)
        window.windowWillMiniaturize(Notification(name:NSWindow.willMiniaturizeNotification))
        precondition(!window.ticking && guide.tryIt == .idle,"minimized: no timer, no watch")
        // Opus R1, Neon P1b-3: Command-H stops the refresh, coming back restarts it while
        // the guide is on screen, and never for a guide that is not.
        window.visibilityChanged(true)
        window.onScreen = {true}
        NotificationCenter.default.post(name:NSApplication.didHideNotification,object:nil)
        spin(0.05)
        precondition(!window.ticking,"hidden: no timer")
        NotificationCenter.default.post(name:NSApplication.didUnhideNotification,object:nil)
        spin(0.05)
        precondition(window.ticking,"unhidden: ticking again")
        window.hide()
        precondition(!window.ticking,"closed: no timer")
        window.onScreen = {false}
        NotificationCenter.default.post(name:NSApplication.didUnhideNotification,object:nil)
        spin(0.05)
        precondition(!window.ticking,"a closed guide stays without a timer after unhide")
        windowed.done()
        let help = TroubleshootingWindow(model:TroubleshootingModel())
        precondition(!help.ticking)
        help.visibilityChanged(true)
        precondition(help.ticking)
        help.onScreen = {true}
        NotificationCenter.default.post(name:NSApplication.didHideNotification,object:nil)
        spin(0.05)
        precondition(!help.ticking,"Help stops while the app is hidden")
        NotificationCenter.default.post(name:NSApplication.didUnhideNotification,object:nil)
        spin(0.05)
        precondition(help.ticking,"and refreshes again once back")
        help.windowWillClose(Notification(name:NSWindow.willCloseNotification))
        help.onScreen = {false}
        precondition(!help.ticking,"Help stops refreshing once closed")

        // Copy: the permission step promises only what holds with history on (Opus M2).
        precondition(SetupGuideView.permissionPrivacy == "No images are saved or uploaded. Recognition happens on this Mac.")
        precondition(!SetupGuideView.permissionPrivacy.contains("Nothing is saved"))
    }

    // Remove data deletes the folder and resets setup.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-remove-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at:folder.appendingPathComponent("Models"),withIntermediateDirectories:true)
    try Data("x".utf8).write(to:folder.appendingPathComponent("history.sqlite"))
    let suite = "skydive-voice-remove-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName:suite)!
    defaults.set(true,forKey:SetupState.completedKey)
    defaults.set(["uid"],forKey:SetupState.approvedOutputsKey)
    var unregistered = 0
    defaults.set(1.4,forKey:"speed")
    defaults.set(["us.zoom.xos"],forKey:"autoStart.micAllowedApps")
    let removed = MainActor.assumeIsolated {DataRemoval.run(defaults:defaults,domain:suite,folder:folder,removeLoginItem:{unregistered += 1;return true})}
    precondition(removed == .removed && unregistered == 1 && !FileManager.default.fileExists(atPath:folder.path))
    // REV-13: a folder whose state cannot be read is not reported as gone, and a login
    // item macOS still lists is reported, not ignored.
    let locked = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-locked-\(UUID().uuidString)")
    let inside = locked.appendingPathComponent("Skydive Voice")
    try FileManager.default.createDirectory(at:inside.appendingPathComponent("Models"),withIntermediateDirectories:true)
    precondition(chmod(locked.path,0) == 0)
    let unreadable = MainActor.assumeIsolated {DataRemoval.run(defaults:defaults,domain:nil,folder:inside,removeLoginItem:{true})}
    precondition(chmod(locked.path,0o700) == 0)
    precondition(unreadable == .filesStayed && FileManager.default.fileExists(atPath:inside.path),"an unreadable folder is not reported gone")
    try FileManager.default.removeItem(at:locked)
    let stuck = MainActor.assumeIsolated {DataRemoval.run(defaults:defaults,domain:nil,folder:folder,removeLoginItem:{false})}
    precondition(stuck == .loginItemStayed,"a login item that stayed is reported")
    MainActor.assumeIsolated {
        let login = FakeLogin()
        login.stuck = true
        let general = GeneralSettings(defaults:defaults,login:login,needsMove:{false})
        _ = try? login.register()
        precondition(!general.removeLoginItem(),"removeLoginItem says when macOS still lists the item")
        login.stuck = false
        precondition(general.removeLoginItem())
    }
    precondition(!defaults.bool(forKey:SetupState.completedKey) && defaults.object(forKey:SetupState.approvedOutputsKey) == nil)
    // Opus L5: the app's preferences go too (speed, allowed mic apps).
    precondition(defaults.object(forKey:"speed") == nil && defaults.object(forKey:"autoStart.micAllowedApps") == nil)
    defaults.removePersistentDomain(forName:suite)
}

// Neon B9: copies started together agree on one; a quitting copy never makes the new
// one quit. Neon D7: a failed move to Applications leaves the existing app alone.
func locationTests() throws {
    let t = Date(timeIntervalSince1970:1_000)
    let me = SingleInstance.Copy(pid:200,launched:t,terminated:false)
    let older = SingleInstance.Copy(pid:300,launched:t.addingTimeInterval(-5),terminated:false)
    let newer = SingleInstance.Copy(pid:100,launched:t.addingTimeInterval(5),terminated:false)
    let twin = SingleInstance.Copy(pid:150,launched:t,terminated:false)
    let quitting = SingleInstance.Copy(pid:90,launched:t.addingTimeInterval(-60),terminated:true)
    precondition(SingleInstance.copyToYieldTo(me:me,others:[me,older]) == older,"an older copy wins")
    precondition(SingleInstance.copyToYieldTo(me:me,others:[me,newer]) == nil,"a newer copy yields to this one")
    precondition(SingleInstance.copyToYieldTo(me:me,others:[me,twin]) == twin && SingleInstance.copyToYieldTo(me:twin,others:[twin,me]) == nil,
                 "a simultaneous launch keeps exactly one")
    precondition(SingleInstance.copyToYieldTo(me:me,others:[quitting]) == nil,"a copy on its way out never wins")

    // Neon P1b-5: launch dates not known yet tie, and the pid decides, never both.
    let unknownA = SingleInstance.Copy(pid:400,launched:.distantFuture,terminated:false)
    let unknownB = SingleInstance.Copy(pid:401,launched:.distantFuture,terminated:false)
    precondition(SingleInstance.copyToYieldTo(me:unknownB,others:[unknownA,unknownB]) == unknownA
                 && SingleInstance.copyToYieldTo(me:unknownA,others:[unknownA,unknownB]) == nil,"two unknown dates keep exactly one")
    precondition(SingleInstance.copyToYieldTo(me:unknownA,others:[me]) == me && SingleInstance.copyToYieldTo(me:me,others:[unknownA]) == nil,
                 "a known launch date wins over an unknown one")
    let first = SingleInstance.Copy(pid:20,launched:t.addingTimeInterval(-9),terminated:false)
    let second = SingleInstance.Copy(pid:10,launched:t.addingTimeInterval(-9),terminated:false)
    precondition(SingleInstance.copyToYieldTo(me:me,others:[first,second,me]) == second,"three copies: the earliest, then the lowest pid")

    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("skydive-voice-move-\(UUID().uuidString)",isDirectory:true)
    let applications = root.appendingPathComponent("Applications",isDirectory:true), bin = root.appendingPathComponent("Trash",isDirectory:true)
    defer {try? manager.removeItem(at:root)}
    func app(_ url:URL,id:String = "com.zenalabs.SkydiveVoice",build:String,marker:String) throws {
        try manager.createDirectory(at:url.appendingPathComponent("Contents"),withIntermediateDirectories:true)
        let plist = try PropertyListSerialization.data(fromPropertyList:["CFBundleIdentifier":id,"CFBundleVersion":build],format:.xml,options:0)
        try plist.write(to:url.appendingPathComponent("Contents/Info.plist"))
        try Data(marker.utf8).write(to:url.appendingPathComponent("Contents/marker"))
    }
    func marker(_ url:URL)->String? {try? String(contentsOf:url.appendingPathComponent("Contents/marker"),encoding:.utf8)}
    func listing(_ url:URL)->[String] {(try? manager.contentsOfDirectory(atPath:url.path)) ?? ["unreadable"]}
    let installedApp = applications.appendingPathComponent("Skydive Voice.app",isDirectory:true)
    try app(installedApp,build:"4",marker:"old")
    try manager.createDirectory(at:bin,withIntermediateDirectories:true)
    let trash:(URL) throws -> URL? = { url in
        let target = bin.appendingPathComponent(UUID().uuidString)
        try manager.moveItem(at:url,to:target)
        return target
    }
    func move(_ source:URL,verified:Bool = true) -> AppLocation.MoveError? {
        do {_ = try AppLocation.moveToApplications(from:source,into:applications,verify:{_ in verified},trash:trash);return nil}
        catch {return error as? AppLocation.MoveError ?? .failed}
    }
    // A source that cannot be copied: the installed app is untouched, nothing left behind.
    precondition(move(root.appendingPathComponent("Volumes/Skydive Voice.app")) == .failed && marker(installedApp) == "old")
    precondition(listing(applications) == ["Skydive Voice.app"] && listing(bin).isEmpty)
    // REV-15: a renamed download still installs as Skydive Voice.app; the older copy goes to the Trash.
    let source = root.appendingPathComponent("Volumes/Skydive Voice (2).app",isDirectory:true)
    try app(source,build:"5",marker:"new")
    // A copy whose signature does not check out is never installed.
    precondition(move(source,verified:false) == .notVerified && marker(installedApp) == "old")
    precondition(listing(applications) == ["Skydive Voice.app"])
    precondition(move(source) == nil && marker(installedApp) == "new")
    precondition(listing(applications) == ["Skydive Voice.app"] && listing(bin).count == 1)
    // A newer installed version is kept: an older disk image never replaces it.
    try manager.removeItem(at:installedApp)
    try app(installedApp,build:"9",marker:"newer")
    precondition(move(source) == .newerInstalled && marker(installedApp) == "newer")
    // Another app with that name, or a link, is never trashed.
    try manager.removeItem(at:installedApp)
    try app(installedApp,id:"com.example.Other",build:"1",marker:"other")
    precondition(move(source) == .occupied && marker(installedApp) == "other")
    try manager.removeItem(at:installedApp)
    try manager.createSymbolicLink(at:installedApp,withDestinationURL:bin)
    precondition(move(source) == .occupied && (try? manager.destinationOfSymbolicLink(atPath:installedApp.path)) != nil)
    precondition(listing(bin).count == 1,"nothing else went to the Trash")
    precondition(!AppLocation.sameSignedApp(source),"an unsigned folder is not this app")
    // Opus round 3: a move interrupted between the copy and the swap left a hidden staged
    // copy. The next move removes this app's own leftovers only: the staging name with a
    // UUID, a real folder of this user's, with this app's bundle identifier.
    try manager.removeItem(at:installedApp)
    let leftover = applications.appendingPathComponent(AppLocation.stagedPrefix + UUID().uuidString + ".app",isDirectory:true)
    try app(leftover,build:"5",marker:"crashed move")
    let foreign = applications.appendingPathComponent(AppLocation.stagedPrefix + UUID().uuidString + ".app",isDirectory:true)
    try app(foreign,id:"com.example.Other",build:"1",marker:"someone else's")
    let notOurs = applications.appendingPathComponent(AppLocation.stagedPrefix + "keep-me.app",isDirectory:true)
    try app(notOurs,build:"5",marker:"other name")
    let linked = applications.appendingPathComponent(AppLocation.stagedPrefix + UUID().uuidString + ".app")
    try manager.createSymbolicLink(at:linked,withDestinationURL:source)
    precondition(move(source) == nil && marker(installedApp) == "new")
    let left = Set(listing(applications))
    precondition(!left.contains(leftover.lastPathComponent),"this app's leftover staged copy is gone")
    precondition(left == [installedApp.lastPathComponent,foreign.lastPathComponent,notOurs.lastPathComponent,linked.lastPathComponent],
                 "another app's copy, another name and a link stay: \(left)")
    precondition(marker(source) == "new","the link's target is untouched")
    print("PASS single instance tie-break and a move to Applications that never loses the installed copy, and cleans up only its own interrupted copies")
}

func compatibilityTests() throws {
    let tested = SkydiveCompatibility.testedVersion, newer = "26.1220.1003000"
    func run(_ checks:[(String?,Int,Bool)],dismissed:String? = nil) -> [Bool] {
        var watch = CompatibilityWatch()
        return checks.map {watch.observe(version:$0.0,visible:$0.1,failing:$0.2,dismissed:dismissed)}
    }
    precondition(run(Array(repeating:(tested,2,true),count:6)).allSatisfy {!$0},"the tested version never warns")
    precondition(run(Array(repeating:(newer,0,true),count:6)).allSatisfy {!$0},"a hidden Skydive never warns")
    precondition(run(Array(repeating:(newer,2,false),count:6)).allSatisfy {!$0},"working overlays never warn")
    precondition(run(Array(repeating:(nil,2,true),count:6)).allSatisfy {!$0})
    precondition(run(Array(repeating:(newer,1,true),count:3)) == [false,false,true],"several failing checks warn")
    precondition(run([(newer,1,true),(newer,1,true),(newer,1,false),(newer,1,true),(newer,1,true)]).allSatisfy {!$0},"a pass resets")
    precondition(run([(newer,1,true),(newer,0,true),(newer,1,true),(newer,1,true)]) == [false,false,false,false],"hiding resets")
    precondition(run(Array(repeating:(newer,1,true),count:4),dismissed:newer).allSatisfy {!$0},"dismissed for this version")
    precondition(run(Array(repeating:("26.1230.1",1,true),count:3),dismissed:newer).last == true,"a later version warns again")
    // Help shows versions as facts; it never raises the notice by itself (SV-19).
    var working = Diagnostics()
    working.skydiveVersion = newer; working.skydiveInstalled = true; working.skydiveRunning = true; working.skydiveVerified = true
    let detail = MainActor.assumeIsolated {TroubleshootingView.skydiveDetail(working)}
    precondition(detail == "Running, version \(newer), tested with \(tested)")
    working.skydiveVerified = false
    precondition(MainActor.assumeIsolated {TroubleshootingView.skydiveDetail(working)}.contains("code signature could not be verified"))
    // The installed version is read from disk each time, so an in-place Skydive update
    // is noticed without restarting the app (Neon A9).
    let fake = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-\(UUID().uuidString)/Fake.app")
    try FileManager.default.createDirectory(at:fake.appendingPathComponent("Contents"),withIntermediateDirectories:true)
    for version in ["1.0","2.0"] {
        let plist = try PropertyListSerialization.data(fromPropertyList:["CFBundleShortVersionString":version],format:.xml,options:0)
        try plist.write(to:fake.appendingPathComponent("Contents/Info.plist"))
        precondition(SkydiveCompatibility.version(of:fake) == version)
    }
    try? FileManager.default.removeItem(at:fake.deletingLastPathComponent())

    var d = Diagnostics()
    d.skydiveVersion = newer
    d.captureStatus = "Waiting for a marked reply"
    d.voiceStatus = "Kokoro ready"
    d.voiceFiles = 49
    let text = d.text
    precondition(text.contains("tested with \(tested)") && text.contains("Skydive \(newer)") && text.contains("49 of 49"))
    precondition(!text.contains(NSHomeDirectory()) && !text.contains("/Users/") && !text.contains(NSUserName()),"no paths or names")
}

/// A child run of this harness: its output, status, and a snapshot of a folder tree
/// (every path with its type, mode, size, modification time and SHA-256) before and after.
func runChild(_ arguments:[String],home:URL) -> Int32 {
    let child = Process()
    child.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
    child.arguments = arguments
    child.environment = ["CFFIXED_USER_HOME":home.path,"HOME":home.path,"PATH":"/usr/bin:/bin"]
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try! child.run()
    child.waitUntilExit()
    return child.terminationStatus
}
func treeSnapshot(_ root:URL) -> [String:String] {
    var result:[String:String] = [:]
    let manager = FileManager.default
    for path in [""] + ((try? manager.subpathsOfDirectory(atPath:root.path)) ?? []) {
        let url = path.isEmpty ? root : root.appendingPathComponent(path)
        var info = stat()
        guard lstat(url.path,&info) == 0 else {continue}
        var line = "\(info.st_mode):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        if (info.st_mode & S_IFMT) == S_IFREG, let data = manager.contents(atPath:url.path) {line += ":" + VoiceFiles.hex(SHA256.hash(data:data))}
        result[path] = line
    }
    return result
}
/// A scratch home for a child run: under the temporary folder, canonical (no link in its
/// path), with the isolation marker the child checks before it writes anything.
func scratchHome(_ name:String,marked:Bool) throws -> (URL,String) {
    let made = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at:made,withIntermediateDirectories:true)
    let home = URL(fileURLWithPath:TestIsolation.canonical(made.path)!,isDirectory:true)
    let token = UUID().uuidString
    if marked {try Data(token.utf8).write(to:home.appendingPathComponent(TestIsolation.markerPrefix + token))}
    return (home,token)
}

/// Runs the folder checks in a child process whose home is a fresh temporary folder
/// and whose umask lets everything through, once per order. The child refuses to touch
/// anything unless the parent's scratch home and token check out (REV-07): proved here
/// with a real-looking home full of sentinel files that must come out byte-identical.
func folderOrderTests() throws {
    for order in ["history-first","models-first"] {
        let (home,token) = try scratchHome("home",marked:true)
        precondition(runChild(["folders",order,home.path,token],home:home) == 0,"folder modes, \(order)")
        try? FileManager.default.removeItem(at:home)
    }
    // A home that looks like a real one, with history and voice files in it.
    let (real,token) = try scratchHome("realhome",marked:false)
    defer {try? FileManager.default.removeItem(at:real)}
    let support = real.appendingPathComponent("Library/Application Support/Skydive Voice",isDirectory:true)
    let historyFile = support.appendingPathComponent("History/\(HistoryStore.fileName)")
    let model = support.appendingPathComponent("Models/kokoro-82m-coreml/ANE/sentinel.bin")
    for (url,text) in [(historyFile,"SENTINEL HISTORY"),(model,"SENTINEL MODEL")] {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(text.utf8).write(to:url)
    }
    let before = treeSnapshot(real)
    // No isolation arguments at all (a direct `.build/check folders history-first`).
    precondition(runChild(["folders","history-first"],home:real) != 0,"refused without isolation")
    // The right shape but no marker in that home, a wrong token, or another home.
    precondition(runChild(["folders","models-first",real.path,token],home:real) != 0,"refused without the marker")
    let (other,otherToken) = try scratchHome("other",marked:true)
    defer {try? FileManager.default.removeItem(at:other)}
    precondition(runChild(["folders","history-first",other.path,"wrong"],home:other) != 0,"refused with a wrong token")
    precondition(runChild(["folders","history-first",other.path,otherToken],home:real) != 0,"refused when the process runs with another home")
    precondition(treeSnapshot(real) == before,"the real-looking home is untouched")
    precondition(treeSnapshot(other).count == 2,"the unused scratch home holds only its marker")
    print("PASS folders stay 0700 and files 0600 with history first and with models first; without verified isolation the child touches nothing")
}

/// The child half of folderOrderTests: `folders <order> <scratch home> <token>`. Nothing
/// is written before TestIsolation accepts the scratch home; every default location
/// (AppSupport, VoiceFiles.root) then resolves inside it.
func folderOrder(_ arguments:[String]) throws {
    guard arguments.count == 3 else {print("REFUSED: folders needs <order> <scratch home> <token>");exit(3)}
    do {try TestIsolation.install(home:URL(fileURLWithPath:arguments[1],isDirectory:true),token:arguments[2])}
    catch {print("REFUSED: no verified scratch home (\(error))");exit(3)}
    let order = arguments[0]
    umask(0)
    let home = arguments[1]
    precondition(VoiceFiles.root.path.hasPrefix(home + "/"),"the scratch home is in use")
    let manager = FileManager.default
    func history() throws {
        let folder = try AppSupport.subdirectory("History")
        let file = folder.appendingPathComponent(HistoryStore.fileName)
        try AppSupport.checkOpenable(file)
        precondition(manager.createFile(atPath:file.path,contents:Data("x".utf8)))
        try AppSupport.makePrivate(file)
    }
    func models() throws {
        var files:[VoiceFile] = [], served:[String:Data] = [:]
        for (name,size) in [("kokoro-82m-coreml/ANE/a/weights/w.bin",40_000),("worker-home/.cache/k/l.json",900)] {
            let data = Data((0..<size).map {UInt8(truncatingIfNeeded:$0 &* 7)})
            files.append(VoiceFile(path:name,remote:name,size:Int64(size),sha256:VoiceFiles.hex(SHA256.hash(data:data))))
            served["/repo/"+name] = data
        }
        StubProtocol.reset()
        StubProtocol.files = served
        let transfer = VoiceTransfer(files:files,root:VoiceFiles.root,session:StubProtocol.session(),delays:[0.01],
                                     remote:{URL(string:"https://stub.test/repo/\($0.remote)")!})
        try blocking {try await transfer.run {_ in}}
        precondition(VoiceFiles.installed(at:VoiceFiles.root,files:files))
    }
    if order == "history-first" {try history();try models()} else {try models();try history()}
    func mode(_ url:URL) -> mode_t {var info = stat();precondition(lstat(url.path,&info) == 0);return info.st_mode & 0o777}
    let support = VoiceFiles.root.deletingLastPathComponent()
    precondition(mode(support) == 0o700 && mode(VoiceFiles.root) == 0o700)
    for path in try manager.subpathsOfDirectory(atPath:support.path) {
        let url = support.appendingPathComponent(path)
        var info = stat()
        precondition(lstat(url.path,&info) == 0 && (info.st_mode & S_IFMT) != S_IFLNK)
        let expected:mode_t = (info.st_mode & S_IFMT) == S_IFDIR ? 0o700 : 0o600
        precondition(info.st_mode & 0o777 == expected,"\(path) is \(String(info.st_mode & 0o777,radix:8))")
    }
    precondition((try? VoiceFiles.root.resourceValues(forKeys:[.isExcludedFromBackupKey]))?.isExcludedFromBackup == true)
    precondition(!manager.fileExists(atPath:support.appendingPathComponent(".Models.download").path))
    // A symlinked Models folder is refused, never followed.
    try manager.removeItem(at:VoiceFiles.root)
    try manager.createSymbolicLink(at:VoiceFiles.root,withDestinationURL:URL(fileURLWithPath:NSTemporaryDirectory()))
    do {try blocking {try await VoiceTransfer(files:[],root:VoiceFiles.root).run {_ in}};fatalError("followed a symlink")}
    catch VoiceInstallError.files {}
}
