import AppKit
import CoreAudio
import CryptoKit
import Security
import ServiceManagement

// MARK: - Skydive process identity

// pid plus kernel start time. A pid can be reused; the pair cannot.
struct SkydiveProcess:Codable,Equatable,Hashable {
    let pid:Int32
    let started:Double

    static func lookup(_ pid:pid_t)->SkydiveProcess? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib:[Int32] = [CTL_KERN,KERN_PROC,KERN_PROC_PID,pid]
        guard sysctl(&mib,4,&info,&size,nil,0) == 0, size > 0, info.kp_proc.p_pid == pid else {return nil}
        let start = info.kp_proc.p_starttime
        return SkydiveProcess(pid:pid,started:Double(start.tv_sec) + Double(start.tv_usec)/1_000_000)
    }
}

// MARK: - Auto start policy

// When automatic replies turn on by themselves. Pure state, no timers.
//
// Skydive declares SkydiveSupportsBackgroundLaunch, so its process running
// does not mean the person opened it. A verified process only starts a silent
// watch (metadata-only window checks). Automatic speech starts on the first
// overlay that the capture path verifies (code signature, bundle, path, layer).
// Every arm starts from a silent baseline in ReplyGate.
//
// Latches belong to one Skydive process (pid + start time) and are persisted:
//   .off     the person turned monitoring off: no re-arm for this process.
//   .manual  the person chose manual, turned automatic start off while live, or
//            the echo guard paused automatic: re-arms only in manual mode for this
//            process. A manual choice made before Skydive runs binds to the first
//            verified process that appears while monitoring is still on.
// A genuinely new Skydive process clears a latch only when its first overlay
// is verified, so a background relaunch (for example an update) cannot undo it.
// Automatic speech also needs the current output's UID to be approved; that
// check runs at every arm, so an output pause survives any re-arm.
//
// `intent` is what the current monitoring session wants, separate from whether
// automatic speech is playing right now. Route changes, approval changes and unlocks
// turn automatic speech back on only through it, so a deliberate manual choice is
// never undone by an output event (R5, SV-07).
struct AutoStartPolicy:Equatable {
    enum Phase:Equatable {case idle, watching, live}
    enum Latch:String,Codable {case off, manual}
    struct LatchRecord:Codable,Equatable {
        let process:SkydiveProcess
        let latch:Latch
    }
    enum Intent:Equatable {
        /// Manual playback. Only the person's click starts automatic speech.
        case manual
        /// Automatic replies: any approved output (re)starts them by itself.
        case approved
        /// The Mac came back on another output than automatic speech used before the
        /// lock: only that earlier output resumes by itself, anything else asks.
        case only(String)
        /// Automatic replies were wanted, but the output they used is unknown: only the
        /// click on the question starts them again.
        case click
    }
    struct Hold:Equatable {
        let process:SkydiveProcess
        let phase:Phase
        // The output (UID) in use when the Mac locked or slept, whether automatic
        // speech was on there, and what the session wanted. Unlock restores automatic
        // only on that same output, and never for a manual session.
        var output:String? = nil
        var automatic = false
        var intent:Intent = .manual
        // The output automatic speech last actually played on in this session, when it
        // was paused on another output at the lock (Opus round 3): that output resumes by
        // itself after the unlock, like returning to it while unlocked does.
        var lastAutomatic:String? = nil
    }
    enum Decision:Equatable {
        case nothing
        case watch
        case stop
        case start(automatic:Bool,prompt:Bool)
        // Automatic start was turned off while automatic replies were live or wanted:
        // stay on, in manual playback, and stop any automatic audio.
        case manual
    }
    var enabled = true
    var setupDone = false
    var latch:LatchRecord?
    private(set) var process:SkydiveProcess?
    private(set) var phase:Phase = .idle
    private(set) var held:Hold?
    private(set) var intent:Intent = .manual
    // A manual choice made while no verified Skydive process existed.
    private(set) var pendingManual = false

    var allowed:Bool {enabled && setupDone}
    func latched(_ kind:Latch)->Bool {process != nil && latch?.process == process && latch?.latch == kind}
    /// The earlier output that alone resumes automatic speech by itself, if any.
    var awaitingOutput:String? {if case let .only(uid) = intent {return uid};return nil}
    /// Whether automatic speech may continue by itself on `output` after a route or
    /// approval change.
    func resumes(on output:String?,approved:Bool)->Bool {
        guard approved, let output else {return false}
        switch intent {
        case .approved: return true
        case let .only(uid): return uid == output
        case .manual, .click: return false
        }
    }

    mutating func found(_ running:SkydiveProcess?,monitoring:Bool,locked:Bool)->Decision {
        guard let running else {return gone()}
        if process != running {
            process = running
            phase = .idle
            held = nil
            // Manual chosen before Skydive ran (monitoring still on): it holds for this
            // process like any manual choice, across lock, unlock and restarts.
            if pendingManual && monitoring {
                latch = LatchRecord(process:running,latch:.manual)
                intent = .manual
            }
            pendingManual = false
            // Monitoring the person started before this process appeared is bound to it
            // now (INS-07): it ends when this process quits, and the next Skydive is
            // reconciled with the preferences then, never carried over.
            if monitoring {phase = .live}
        }
        guard allowed, !locked, !monitoring, phase == .idle, !latched(.off) else {return .nothing}
        phase = .watching
        intent = .manual
        return .watch
    }
    mutating func gone()->Decision {
        let active = phase != .idle
        process = nil
        phase = .idle
        held = nil
        if active {intent = .manual}
        return active ? .stop : .nothing
    }
    mutating func overlay(approved:Bool)->Decision {
        guard phase == .watching, let process else {return .nothing}
        if let latch, latch.process != process {self.latch = nil}
        phase = .live
        intent = latched(.manual) ? .manual : .approved
        return live(approved:approved)
    }
    private func live(approved:Bool)->Decision {
        guard intent != .manual else {return .start(automatic:false,prompt:false)}
        return .start(automatic:approved,prompt:!approved)
    }
    mutating func userTurnedOff() {
        if let process {latch = LatchRecord(process:process,latch:.off)}
        phase = .idle
        held = nil
        intent = .manual
        pendingManual = false
    }
    mutating func userChoseManual() {
        intent = .manual
        guard let process else {pendingManual = true;return}
        latch = LatchRecord(process:process,latch:.manual)
        phase = .live
    }
    mutating func echoPaused() {
        intent = .manual
        if let process {latch = LatchRecord(process:process,latch:.manual)}
    }
    mutating func userStartedAutomatic() {
        latch = nil
        pendingManual = false
        intent = .approved
        if process != nil {phase = .live}
    }
    // The output automatic speech used before the lock is back (and still approved).
    mutating func outputReturned() {if case .only = intent {intent = .approved}}
    // Monitoring stopped (any path). A manual choice waiting for Skydive ends with it;
    // a suspension already saved the session in `held`.
    mutating func monitoringStopped() {
        pendingManual = false
        intent = .manual
    }
    // Lock, sleep, screensaver or a session switch. Later notices change nothing.
    // `output` is the UID in use then, `automatic` whether automatic speech was on.
    mutating func suspended(monitoring:Bool,output:String? = nil,automatic:Bool = false,lastAutomatic:String? = nil) {
        guard let process, held == nil, monitoring || phase != .idle else {return}
        let live = phase != .watching
        held = Hold(process:process,phase:live ? .live : .watching,output:live ? output : nil,
                    automatic:live && automatic,intent:live ? intent : .manual,lastAutomatic:live ? lastAutomatic : nil)
        phase = .idle
    }
    // Unlock or wake, after the debounce. Restores the earlier phase for the same
    // Skydive process only. A manual session stays manual. Automatic speech comes back
    // by itself only on the output it was playing on before the lock (R5): on another
    // output it stays manual and asks, even if that output was approved before, until
    // the earlier output returns or the person clicks. That restriction survives
    // further lock cycles, and an unknown earlier output always needs the click.
    mutating func resumed(running:SkydiveProcess?,monitoring:Bool,output:String? = nil,approved:Bool,locked:Bool)->Decision {
        guard !locked else {return .nothing}
        guard let running else {held = nil;return gone()}
        let hold = held
        held = nil
        if running != process || hold?.process != running {
            return found(running,monitoring:monitoring,locked:false)
        }
        guard allowed, !monitoring, !latched(.off), let hold else {return .nothing}
        if hold.phase == .watching {
            phase = .watching
            intent = .manual
            return .watch
        }
        phase = .live
        let ask = Decision.start(automatic:false,prompt:true)
        let resume = Decision.start(automatic:true,prompt:false)
        switch latched(.manual) ? .manual : hold.intent {
        case .manual:
            intent = .manual
            return .start(automatic:false,prompt:false)
        case .click:
            intent = .click
            return ask
        case let .only(earlier):
            intent = earlier == output && approved ? .approved : .only(earlier)
            return earlier == output && approved ? resume : ask
        case .approved:
            if let earlier = hold.output, earlier == output {
                // The same output: automatic again if it is (still) approved.
                intent = .approved
                return approved ? resume : ask
            }
            // Another output, or the earlier one is unknown. Only the output automatic
            // speech was playing on resumes by itself; otherwise only the click. Paused on
            // an unapproved output at the lock, that is the output it last played on
            // (Opus round 3): back on it, it resumes now.
            let spoke = hold.automatic ? hold.output : hold.lastAutomatic
            guard let spoke else {intent = .click;return ask}
            if spoke == output && approved {intent = .approved;return resume}
            intent = .only(spoke)
            return ask
        }
    }
    // `automatic` is whether automatic replies are live right now.
    mutating func setAllowed(enabled:Bool,setupDone:Bool,monitoring:Bool,automatic:Bool = false,locked:Bool)->Decision {
        let wasEnabled = self.enabled
        self.enabled = enabled
        self.setupDone = setupDone
        if !allowed {
            // Not allowed any more (automatic start off, or setup reset by Remove data):
            // forget the earlier phase, so the next allowed moment starts from a fresh watch.
            // A session the person runs (manual or automatic, bound to a verified process)
            // stays bound to that process and ends when it quits (INS-07).
            let was = phase
            phase = monitoring && process != nil && was != .watching ? .live : .idle
            held = nil
            if was == .watching {intent = .manual;return .stop}
            // Turning automatic start off while automatic replies are live or waiting for
            // an output OK: they stop now and stay off for this Skydive run, like a manual
            // choice, until the person starts them by hand (SV-07, REV-01).
            if wasEnabled && !enabled && monitoring && (automatic || intent != .manual) {
                intent = .manual
                if let process {latch = LatchRecord(process:process,latch:.manual)} else {pendingManual = true}
                return .manual
            }
            if !monitoring {intent = .manual}
            return .nothing
        }
        return found(process,monitoring:monitoring,locked:locked)
    }
}

// MARK: - Skydive process watcher

// Event driven: KVO on NSWorkspace.runningApplications (Apple's documented
// alternative to polling, and it includes accessory apps that skip launch
// notifications). A process counts only after Identity.sky() (bundle id, at a known path
// or signed as Skydive) and Identity.matches() (code signature) both pass.
@MainActor
final class SkydiveWatcher {
    private var observation:NSKeyValueObservation?
    private var retry:DispatchWorkItem?
    private var retries = 0
    private(set) var process:SkydiveProcess?
    var find:()->SkydiveProcess? = {
        guard let pid = Identity.sky(), Identity.matches(pid) else {return nil}
        return SkydiveProcess.lookup(pid)
    }
    var changed:(_ old:SkydiveProcess?,_ new:SkydiveProcess?)->Void = {_,_ in}

    func start() {
        guard observation == nil else {return}
        observation = NSWorkspace.shared.observe(\.runningApplications,options:[.old,.new]) { [weak self] _,change in
            let apps = (change.newValue ?? []) + (change.oldValue ?? [])
            guard apps.isEmpty || apps.contains(where:{$0.bundleIdentifier == nil || $0.bundleIdentifier == Identity.skyID}) else {return}
            DispatchQueue.main.async {self?.refresh()}
        }
        // Reconcile after the observer exists, so a launch in between is not lost.
        refresh()
    }
    func stop() {
        observation?.invalidate()
        observation = nil
        retry?.cancel()
        retry = nil
        retries = 0
    }
    func refresh() {
        let now = find()
        // A just-launched process can fail the signature check for a moment.
        // Retry a few times, then wait for the next launch or quit event.
        if now == nil, Identity.sky() != nil {
            if retry == nil && retries < 3 {
                retries += 1
                let work = DispatchWorkItem { [weak self] in self?.retry = nil;self?.refresh() }
                retry = work
                DispatchQueue.main.asyncAfter(deadline:.now()+1,execute:work)
            }
        } else {retries = 0}
        guard now != process else {return}
        let old = process
        process = now
        changed(old,now)
    }
}

// Metadata only: WindowServer's window list, filtered to Skydive's pid and the
// overlay layer. No ScreenCaptureKit, no pixels, no recording indicator.
enum OverlayProbe {
    /// Nil when the window list cannot be read. The update gate and the standby probe both
    /// count that as on screen (U10, Opus N1).
    static func visibility(_ pid:pid_t)->Bool? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else {return nil}
        return info.contains {Identity.overlayWindow($0,pid:pid)}
    }
    // The display that shows a given overlay window, for placing the pill.
    @MainActor static func screen(for windows:Set<UInt32>)->NSScreen? {
        guard let primary = NSScreen.screens.first?.frame else {return nil}
        var best:(NSScreen,CGFloat)?
        for id in windows {
            guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow],CGWindowID(id)) as? [[String:Any]])?.first,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation:raw) else {continue}
            let flipped = CGRect(x:bounds.minX,y:primary.maxY-bounds.maxY,width:bounds.width,height:bounds.height)
            for screen in NSScreen.screens {
                let overlap = screen.frame.intersection(flipped)
                let area = overlap.isNull ? 0 : overlap.width*overlap.height
                if area > (best?.1 ?? 0) {best = (screen,area)}
            }
        }
        return best?.0
    }
}

enum LockState {
    // True while the screen is locked or another user owns the console.
    static func locked()->Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String:Any] else {return true}
        if info["CGSSessionScreenIsLocked"] as? Bool == true {return true}
        return info[kCGSessionOnConsoleKey as String] as? Bool == false
    }
}

// MARK: - Output approval

/// Who can hear an output, as far as Core Audio tells (INS-01). Only outputs positively
/// known to be private count as headphones; everything else, including Bluetooth and USB
/// devices (AirPods and a conference speaker look the same) and anything that cannot be
/// read, is `.unknown` and treated like speakers: it is never approved without the
/// explicit question that says people nearby may hear answers.
enum OutputKind:Equatable {
    case headphones, speaker, unknown
}

struct OutputInfo:Equatable {
    let uid:String
    let name:String
    let kind:OutputKind
    static func current()->OutputInfo? {
        let device = outputDevice()
        guard let uid = OutputIdentity.uid(device) else {return nil}
        return OutputInfo(uid:uid,name:OutputIdentity.name(device) ?? "this output",kind:OutputIdentity.kind(device))
    }
    /// Only known headphones may be approved without the question (the Test sample).
    var isPrivate:Bool {kind == .headphones}
    var promptTitle:String {kind == .speaker ? "Always speak on \(name)?" : "Speak on \(name)?"}
    var promptDetail:String {
        switch kind {
        case .headphones: return "Answers will play here automatically."
        case .speaker: return "People nearby will hear answers."
        case .unknown: return "If this is a speaker, people nearby will hear answers."
        }
    }
    var symbol:String {
        switch kind {
        case .headphones: return "headphones"
        case .speaker: return "hifispeaker"
        case .unknown: return "speaker.wave.2"
        }
    }
}

extension OutputIdentity {
    static let headphoneSource:UInt32 = 0x6864706e // 'hdpn'
    static let internalSpeakerSource:UInt32 = 0x6973706b // 'ispk'
    /// Classifies an output from what Core Audio reports. Built-in outputs say which jack
    /// they use (data source, or Apple's own UID when the source cannot be read). Display,
    /// HDMI and AirPlay outputs are heard in the room. Bluetooth, USB, virtual, aggregate
    /// and any other transport, and a transport that cannot be read, are unknown.
    static func kind(transport:UInt32?,dataSource:UInt32?,uid:String?)->OutputKind {
        guard let transport else {return .unknown}
        switch transport {
        case kAudioDeviceTransportTypeHDMI,kAudioDeviceTransportTypeDisplayPort,kAudioDeviceTransportTypeAirPlay:
            return .speaker
        case kAudioDeviceTransportTypeBuiltIn:
            if let dataSource {
                return dataSource == headphoneSource ? .headphones : dataSource == internalSpeakerSource ? .speaker : .unknown
            }
            let id = uid ?? ""
            if id.localizedCaseInsensitiveContains("headphone") {return .headphones}
            if id.localizedCaseInsensitiveContains("speaker") {return .speaker}
            return .unknown
        default:
            return .unknown
        }
    }
    static func kind(_ device:AudioDeviceID)->OutputKind {
        kind(transport:value(device,kAudioDevicePropertyTransportType,kAudioObjectPropertyScopeGlobal),
             dataSource:value(device,kAudioDevicePropertyDataSource,kAudioDevicePropertyScopeOutput),uid:uid(device))
    }
    private static func value(_ device:AudioDeviceID,_ selector:AudioObjectPropertySelector,_ scope:AudioObjectPropertyScope)->UInt32? {
        guard device != 0 else {return nil}
        var value:UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector:selector,mScope:scope,mElement:kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device,&address,0,nil,&size,&value) == noErr ? value : nil
    }
}

struct ApprovedOutput:Identifiable,Equatable {
    let uid:String
    let name:String
    var id:String {uid}
}

struct AllowedMicApp:Identifiable,Equatable {
    let bundle:String
    let name:String
    var id:String {bundle}
}

// MARK: - Call apps

/// The apps whose microphone use means a call or a meeting: the one place this list lives.
/// "Pause during calls" pauses automatic speech only while one of them captures the microphone.
/// Nothing else ever pauses it: Apple's speech services (Skydive's own voice input runs through
/// com.apple.corespeechd, not Skydive's process), Siri and Dictation, Skydive and its helpers,
/// recorders and streaming tools (OBS, screen recorders), dictation apps, and any process this
/// list does not name. A browser that uses the microphone counts as a call: that is how Google
/// Meet and other web calls run. An app matches by its bundle identifier or a helper's
/// ("<identifier>.<helper>"), compared without case.
enum CallApps {
    struct App:Equatable {
        let name:String
        /// The first identifier is the app's own: its icon and its Always allow entry.
        let ids:[String]
        var id:String {ids[0]}
    }
    static let all:[App] = [
        // Calls and meetings.
        App(name:"FaceTime",ids:["com.apple.FaceTime"]),
        App(name:"Phone",ids:["com.apple.mobilephone"]),
        // Apple's call services, which carry the audio of FaceTime and Phone (Continuity) calls.
        App(name:"FaceTime or Phone",ids:["com.apple.avconferenced","com.apple.TelephonyUtilities",
                                           "com.apple.telephonyutilities.callservicesd"]),
        App(name:"Zoom",ids:["us.zoom.xos"]),
        App(name:"Microsoft Teams",ids:["com.microsoft.teams2","com.microsoft.teams"]),
        App(name:"Webex",ids:["Cisco-Systems.Spark","com.webex.meetingmanager","com.cisco.webexmeetingsapp"]),
        App(name:"Slack",ids:["com.tinyspeck.slackmacgap"]),
        App(name:"Discord",ids:["com.hnc.Discord","com.hnc.DiscordPTB","com.hnc.DiscordCanary"]),
        App(name:"Skype",ids:["com.skype.skype"]),
        App(name:"WhatsApp",ids:["net.whatsapp.WhatsApp","desktop.WhatsApp"]),
        App(name:"Telegram",ids:["ru.keepcoder.Telegram","org.telegram.desktop","com.tdesktop.Telegram"]),
        App(name:"Signal",ids:["org.whispersystems.signal-desktop"]),
        App(name:"Messenger",ids:["com.facebook.archon"]),
        App(name:"Tuple",ids:["app.tuple.app"]),
        App(name:"Around",ids:["co.teamport.around"]),
        // Browsers: Google Meet and other calls in a web page. Safari's audio runs in WebKit's
        // GPU process.
        App(name:"Safari",ids:["com.apple.Safari","com.apple.SafariTechnologyPreview","com.apple.WebKit.GPU"]),
        App(name:"Google Chrome",ids:["com.google.Chrome"]),
        App(name:"Microsoft Edge",ids:["com.microsoft.edgemac"]),
        App(name:"Firefox",ids:["org.mozilla.firefox","org.mozilla.firefoxdeveloperedition","org.mozilla.nightly"]),
        App(name:"Arc",ids:["company.thebrowser.Browser"]),
        App(name:"Dia",ids:["company.thebrowser.dia"]),
        App(name:"Brave",ids:["com.brave.Browser"]),
        App(name:"Opera",ids:["com.operasoftware.Opera"]),
        App(name:"Vivaldi",ids:["com.vivaldi.Vivaldi"]),
        App(name:"Chromium",ids:["org.chromium.Chromium"]),
        App(name:"DuckDuckGo",ids:["com.duckduckgo.macos.browser"]),
        App(name:"Orion",ids:["com.kagi.kagimacOS"]),
        App(name:"Zen",ids:["app.zen-browser.zen"]),
    ]
    /// The call app `bundle` belongs to, or nil (no bundle identifier never matches).
    static func app(for bundle:String)->App? {
        guard !bundle.isEmpty else {return nil}
        let id = bundle.lowercased()
        return all.first { app in
            app.ids.contains { known in
                let known = known.lowercased()
                return id == known || id.hasPrefix(known + ".")
            }
        }
    }
}

// MARK: - Microphone guard

enum MicGuard {
    struct Blocker:Equatable {
        let name:String
        /// The call app's own identifier; empty when the app is unknown (only the allow for
        /// this call is offered then).
        let bundle:String
        /// The process using the microphone. "Allow anyway for this session" exempts exactly this
        /// process (Astra 4).
        let process:SkydiveProcess
    }
    /// The guard's read: no call app captures, one does, or no capture can be attributed to any
    /// process right now (Core Audio's process objects unreadable).
    enum Verdict:Equatable {
        case clear
        case call(Blocker)
        case unknown
    }
    /// The call guard's decision (lead decision, fix round 2): automatic speech pauses only while
    /// a known call app (CallApps) captures the microphone, unless the person always allows that
    /// app (`allowed`) or allowed this very process for now (`exempt`). A capturing entry that
    /// could be read always counts, even when other parts of the snapshot could not. "No call" is
    /// trusted from a complete snapshot, or else from a fresh one-time read of every process
    /// (`readNow`), which is tried before an incomplete snapshot's entries (they may be stale, round 3
    /// verification, Astra). When not even that can be read the answer is `.unknown`, never a pause: a
    /// running input device and an open browser are OBS, dictation or Skydive's own voice input
    /// far more often than a call (round 2 verification, Astra, Neon A2).
    static func verdict(snapshot:InputActivity.Snapshot?,readNow:()->[InputActivity.Entry]?,
                        identity:(pid_t)->SkydiveProcess,exempt:Set<SkydiveProcess> = [],
                        allowed:(InputActivity.Entry,CallApps.App)->Bool = {_,_ in false})->Verdict {
        func call(_ entries:[InputActivity.Entry])->Blocker? {
            for entry in entries where entry.capturing && entry.pid != getpid() {
                guard let app = CallApps.app(for:entry.bundle), !allowed(entry,app) else {continue}
                let process = identity(entry.pid)
                if exempt.contains(process) {continue}
                return Blocker(name:app.name,bundle:app.id,process:process)
            }
            return nil
        }
        if let snapshot, snapshot.complete {return call(snapshot.entries).map {.call($0)} ?? .clear}
        // Incomplete or missing: a fresh read of every process is current, so it decides. An entry
        // in the snapshot may be stale (its listener failed, or its state could not be read since).
        if let fresh = readNow() {return call(fresh).map {.call($0)} ?? .clear}
        // Nothing fresh: an entry that was read still names a call; otherwise nothing is known.
        if let snapshot, let found = call(snapshot.entries) {return .call(found)}
        return .unknown
    }
    /// The pause `verdict` names, if any.
    static func blocker(snapshot:InputActivity.Snapshot?,readNow:()->[InputActivity.Entry]?,
                        identity:(pid_t)->SkydiveProcess,exempt:Set<SkydiveProcess> = [],
                        allowed:(InputActivity.Entry,CallApps.App)->Bool = {_,_ in false})->Blocker? {
        if case let .call(found) = verdict(snapshot:snapshot,readNow:readNow,identity:identity,exempt:exempt,allowed:allowed) {return found}
        return nil
    }
    /// The signing team of a running process, for "Always allow": its team identifier, "apple" for
    /// Apple's own code, nil when it cannot be read or the code has no team.
    static func team(_ pid:pid_t)->String? {
        guard pid > 0 else {return nil}
        var guest:SecCode?
        let attributes = [kSecGuestAttributePid as String:NSNumber(value:pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil,attributes,[],&guest) == errSecSuccess, let guest else {return nil}
        var apple:SecRequirement?
        if SecRequirementCreateWithString("anchor apple" as CFString,[],&apple) == errSecSuccess, let apple,
           SecCodeCheckValidity(guest,[],apple) == errSecSuccess {return "apple"}
        var code:SecStaticCode?
        guard SecCodeCopyStaticCode(guest,[],&code) == errSecSuccess, let code else {return nil}
        var info:CFDictionary?
        guard SecCodeCopySigningInformation(code,SecCSFlags(rawValue:kSecCSSigningInformation),&info) == errSecSuccess,
              let values = info as? [String:Any] else {return nil}
        return values[kSecCodeInfoTeamIdentifier as String] as? String
    }
    /// The device reads the install gate's fallback makes (inUseNow, U52). Nil means it could not be read.
    struct DeviceReader {
        var devices:()->[AudioDeviceID]?
        /// The number of input streams (zero for an output-only device).
        var inputStreams:(AudioDeviceID)->Int?
        var running:(AudioDeviceID)->Bool?
        /// Whether any of the device's input streams is doing IO. Nil when it cannot be read.
        var inputActive:(AudioDeviceID)->Bool? = {_ in nil}
        static let coreAudio = DeviceReader(
            devices: {
                let system = AudioObjectID(kAudioObjectSystemObject)
                var address = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDevices,mScope:kAudioObjectPropertyScopeGlobal,
                                                         mElement:kAudioObjectPropertyElementMain)
                var size:UInt32 = 0
                guard AudioObjectGetPropertyDataSize(system,&address,0,nil,&size) == noErr else {return nil}
                guard size > 0 else {return []}
                var devices = [AudioDeviceID](repeating:0,count:Int(size)/MemoryLayout<AudioDeviceID>.size)
                guard AudioObjectGetPropertyData(system,&address,0,nil,&size,&devices) == noErr else {return nil}
                return Array(devices.prefix(Int(size)/MemoryLayout<AudioDeviceID>.size))
            },
            inputStreams: { device in
                var streams = AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyStreams,mScope:kAudioObjectPropertyScopeInput,
                                                         mElement:kAudioObjectPropertyElementMain)
                var size:UInt32 = 0
                guard AudioObjectGetPropertyDataSize(device,&streams,0,nil,&size) == noErr else {return nil}
                return Int(size)/MemoryLayout<AudioStreamID>.size
            },
            running: { device in
                var running:UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                var address = AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyDeviceIsRunningSomewhere,mScope:kAudioObjectPropertyScopeGlobal,
                                                         mElement:kAudioObjectPropertyElementMain)
                return AudioObjectGetPropertyData(device,&address,0,nil,&size,&running) == noErr ? running != 0 : nil
            },
            inputActive: { device in
                var address = AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyStreams,mScope:kAudioObjectPropertyScopeInput,
                                                         mElement:kAudioObjectPropertyElementMain)
                var size:UInt32 = 0
                guard AudioObjectGetPropertyDataSize(device,&address,0,nil,&size) == noErr else {return nil}
                var streams = [AudioStreamID](repeating:0,count:Int(size)/MemoryLayout<AudioStreamID>.size)
                guard !streams.isEmpty, AudioObjectGetPropertyData(device,&address,0,nil,&size,&streams) == noErr else {return nil}
                var active = AudioObjectPropertyAddress(mSelector:kAudioStreamPropertyIsActive,mScope:kAudioObjectPropertyScopeGlobal,
                                                        mElement:kAudioObjectPropertyElementMain)
                for stream in streams.prefix(Int(size)/MemoryLayout<AudioStreamID>.size) {
                    var value:UInt32 = 0
                    var length = UInt32(MemoryLayout<UInt32>.size)
                    guard AudioObjectGetPropertyData(stream,&active,0,nil,&length,&value) == noErr else {return nil}
                    if value != 0 {return true}
                }
                return false
            })
    }
    // The install gate's fallback (inUseNow, U52; never the call guard): is any input-capable device running for anyone? Every
    // device counts, not only the default input (a call can use another microphone). A
    // device list that cannot be read counts as running. A device whose input streams or
    // running state cannot be read counts as running too, unless it verifiably went away
    // (a second read of the list no longer has it) (INS-03). No input devices at all is
    // not running. `own` is the device Skydive Voice itself plays on: a headset or dock that
    // has both a microphone and the output reports running for the output alone (Neon core 9),
    // so it counts only while one of its input streams is active.
    static func anyInputRunning(_ reader:DeviceReader = .coreAudio,own:AudioDeviceID = 0)->Bool {
        guard let devices = reader.devices() else {return true}
        for device in devices where device != 0 {
            guard let streams = reader.inputStreams(device) else {
                if let again = reader.devices(), !again.contains(device) {continue}
                return true
            }
            guard streams > 0 else {continue}
            guard let running = reader.running(device) else {
                if let again = reader.devices(), !again.contains(device) {continue}
                return true
            }
            guard running else {continue}
            if device == own && own != 0 && reader.inputActive(device) == false {continue}
            return true
        }
        return false
    }
    /// For installing updates (U52): is any process other than Skydive Voice itself capturing
    /// microphone input right now? One fresh read of Core Audio's process objects, independent of
    /// monitoring, the call guard's switch, its allowed apps and session allowances (Skydive
    /// listening counts too). If the process list or any process cannot be read, any running
    /// input device counts (anyInputRunning), and a device list that cannot be read counts as
    /// in use.
    static func inUseNow(api:InputActivity.ProcessAPI = .coreAudio,devices:DeviceReader = .coreAudio,own:pid_t = getpid())->Bool {
        guard let capturing = api.capturingPids() else {return anyInputRunning(devices)}
        return capturing.contains {$0 != own}
    }
}

// MARK: - Login item

protocol LoginItemService:AnyObject {
    var status:SMAppService.Status {get}
    func register() throws
    func unregister() throws
    func openSettings()
}

final class MainAppLoginItem:LoginItemService {
    var status:SMAppService.Status {SMAppService.mainApp.status}
    func register() throws {try SMAppService.mainApp.register()}
    func unregister() throws {try SMAppService.mainApp.unregister()}
    func openSettings() {SMAppService.openSystemSettingsLoginItems()}
}

enum LoginState:Equatable {
    case on, off, needsApproval, unavailable
    init(_ status:SMAppService.Status) {
        switch status {
        case .enabled: self = .on
        case .requiresApproval: self = .needsApproval
        case .notRegistered: self = .off
        default: self = .unavailable
        }
    }
}

// MARK: - Settings

// Keys (UserDefaults): autoStart.enabled, autoStart.pauseForMic,
// autoStart.micAllowedApps (bundle ids), autoStart.micAllowedNames,
// autoStart.latch, autoStart.outputNames, history.keepDays, loginItem.offered.
// Shared with the Setup Guide through SetupState: setup.completed,
// history.enabled, autoStart.approvedOutputUIDs. The guide's Done screen
// writes automatic start and Open at login through this class.
final class GeneralSettings:ObservableObject {
    static let shared = GeneralSettings()
    /// "Speak automatically when Skydive opens" (Done screen) and "Turn on
    /// automatic replies when Skydive opens" (Settings).
    static let autoStartKey = "autoStart.enabled"
    /// Set once Open at login was offered (first registration, the Done screen or
    /// the Settings switch), so the app never registers by itself again.
    static let loginOfferedKey = "loginItem.offered"
    /// Display names for the approved output UIDs.
    static let outputNamesKey = "autoStart.outputNames"
    let defaults:UserDefaults
    private let login:LoginItemService
    /// True while this copy runs from a disk image or a translocated path
    /// (AppLocation). Nothing starts by itself and no login item is registered then.
    let needsMove:()->Bool
    var autoStartChanged:(Bool)->Void = {_ in}
    /// Approved outputs changed (an approval elsewhere, or Remove in Settings > Playback).
    var approvalsChanged:()->Void = {}
    /// The call guard's switch or its allowed apps changed.
    var micSettingsChanged:()->Void = {}
    var historyChanged:()->Void = {}
    /// The Setup Guide's Done applied its choices: setup is complete now.
    var setupCompleted:()->Void = {}
    var keepShortened:()->Void = {}
    var openHistory:()->Void = {}
    var clearHistory:()->Void = {}

    @Published var autoStart:Bool {
        didSet {autoStartRevision += 1;defaults.set(autoStart,forKey:Self.autoStartKey);autoStartChanged(autoStart)}
    }
    @Published var pauseForMic:Bool {
        didSet {defaults.set(pauseForMic,forKey:"autoStart.pauseForMic");micSettingsChanged()}
    }
    @Published var saveHistory:Bool {
        didSet {historyRevision += 1;defaults.set(saveHistory,forKey:SetupState.historyEnabledKey);historyChanged()}
    }
    /// Sparkle's two switches (SUEnableAutomaticChecks, SUAutomaticallyUpdate), read and written
    /// through `updates`: Settings > General > Updates and the Setup Guide's fourth toggle.
    let updates:UpdatePreferences
    var updatesChanged:()->Void = {}
    @Published var checkDaily:Bool {
        didSet {
            guard checkDaily != updates.checksDaily else {return}
            updatesRevision += 1
            updates.checksDaily = checkDaily
            updatesChanged()
        }
    }
    /// The stored choice; it takes effect only while daily checks are on.
    @Published var installUpdates:Bool {
        didSet {
            guard installUpdates != updates.installsAutomatically else {return}
            updatesRevision += 1
            updates.installsAutomatically = installUpdates
            updatesChanged()
        }
    }
    /// Bumped by every change to the update switches, here or in Sparkle's own window (INS-05).
    private(set) var updatesRevision = 0
    /// Sparkle changed a switch (its window's checkbox): show it, and count it as a change.
    func reloadUpdates() {
        let checks = updates.checksDaily, install = updates.installsAutomatically
        guard checks != checkDaily || install != installUpdates else {return}
        updatesRevision += 1
        if checks != checkDaily {checkDaily = checks}
        if install != installUpdates {installUpdates = install}
        updatesChanged()
    }
    /// Bumped by every change to these three choices, from any window or from macOS (Open at
    /// login turned off in System Settings). The Setup Guide's Done screen keeps a switch the
    /// person flipped only while nothing changed that choice since (INS-05).
    private(set) var historyRevision = 0
    private(set) var autoStartRevision = 0
    private(set) var loginRevision = 0
    @Published private(set) var keep:HistoryKeep
    @Published private(set) var openAtLogin:LoginState
    @Published private(set) var loginProblem = ""
    @Published private(set) var approved:[ApprovedOutput] = []
    @Published private(set) var micAllowed:[AllowedMicApp] = []
    /// setup.completed, for views. Open at login waits for it.
    @Published private(set) var setupComplete = false

    init(defaults:UserDefaults = .standard,login:LoginItemService = MainAppLoginItem(),
         needsMove:@escaping ()->Bool = {AppLocation.needsMove()},updates:UpdatePreferences? = nil) {
        self.defaults = defaults
        self.login = login
        self.needsMove = needsMove
        let switches = updates ?? UpdatePreferences(defaults:defaults)
        self.updates = switches
        checkDaily = switches.checksDaily
        installUpdates = switches.installsAutomatically
        autoStart = defaults.object(forKey:Self.autoStartKey) as? Bool ?? true
        pauseForMic = defaults.object(forKey:"autoStart.pauseForMic") as? Bool ?? true
        saveHistory = defaults.object(forKey:SetupState.historyEnabledKey) as? Bool ?? true
        keep = HistoryKeep(rawValue:defaults.integer(forKey:"history.keepDays")) ?? .forever
        openAtLogin = needsMove() ? .unavailable : LoginState(login.status)
        setupComplete = defaults.bool(forKey:SetupState.completedKey)
        loadApproved()
        loadMicAllowed()
    }

    var setupDone:Bool {defaults.bool(forKey:SetupState.completedKey)}
    /// Setup finished and this copy runs from a place that stays (not the disk
    /// image, not translocated). Only then does anything start by itself.
    var ready:Bool {setupDone && !needsMove()}
    // Re-read values another part of the app (the Setup Guide) may have changed.
    func reload() {
        let saving = defaults.object(forKey:SetupState.historyEnabledKey) as? Bool ?? true
        if saving != saveHistory {saveHistory = saving}
        let starting = defaults.object(forKey:Self.autoStartKey) as? Bool ?? true
        if starting != autoStart {autoStart = starting}
        if setupDone != setupComplete {setupComplete = setupDone}
        loadApproved()
        loadMicAllowed()
        // Sparkle may change the update switches itself (Neon core 9).
        reloadUpdates()
    }

    // Call apps that may use the mic without pausing automatic speech ("Always allow"). Each is
    // stored by its bundle identifier and, since 1.0.1, the signing team it had when allowed
    // (autoStart.micAllowedTeams). An entry saved before 1.0.1 has no team and keeps matching by
    // bundle identifier alone.
    static let micAllowedTeamsKey = "autoStart.micAllowedTeams"
    var micAllowedBundles:Set<String> {Set(defaults.stringArray(forKey:"autoStart.micAllowedApps") ?? [])}
    /// Whether the person always allows `bundle` (a capturing process of `app`): its own identifier
    /// or the app's is on the list, and the team stored with it matches `team()`, read only when
    /// one was stored.
    func micAllows(bundle:String,app:CallApps.App? = nil,team:()->String?)->Bool {
        let list = micAllowedBundles
        let teams = defaults.dictionary(forKey:Self.micAllowedTeamsKey) as? [String:String] ?? [:]
        for key in [bundle,app?.id].compactMap({$0}) where !key.isEmpty && list.contains(key) {
            guard let stored = teams[key] else {return true}
            if team() == stored {return true}
        }
        return false
    }
    func allowMicApp(_ bundle:String,name:String,team:String? = nil) {
        guard !bundle.isEmpty else {return}
        defaults.set(micAllowedBundles.union([bundle]).sorted(),forKey:"autoStart.micAllowedApps")
        var names = defaults.dictionary(forKey:"autoStart.micAllowedNames") as? [String:String] ?? [:]
        names[bundle] = name
        defaults.set(names,forKey:"autoStart.micAllowedNames")
        var teams = defaults.dictionary(forKey:Self.micAllowedTeamsKey) as? [String:String] ?? [:]
        teams[bundle] = team
        if teams.isEmpty {defaults.removeObject(forKey:Self.micAllowedTeamsKey)} else {defaults.set(teams,forKey:Self.micAllowedTeamsKey)}
        loadMicAllowed()
        micSettingsChanged()
    }
    func removeMicApp(_ bundle:String) {
        defaults.set(micAllowedBundles.subtracting([bundle]).sorted(),forKey:"autoStart.micAllowedApps")
        var names = defaults.dictionary(forKey:"autoStart.micAllowedNames") as? [String:String] ?? [:]
        names[bundle] = nil
        defaults.set(names,forKey:"autoStart.micAllowedNames")
        var teams = defaults.dictionary(forKey:Self.micAllowedTeamsKey) as? [String:String] ?? [:]
        if teams.removeValue(forKey:bundle) != nil {
            if teams.isEmpty {defaults.removeObject(forKey:Self.micAllowedTeamsKey)} else {defaults.set(teams,forKey:Self.micAllowedTeamsKey)}
        }
        loadMicAllowed()
        micSettingsChanged()
    }
    private func loadMicAllowed() {
        let names = defaults.dictionary(forKey:"autoStart.micAllowedNames") as? [String:String] ?? [:]
        let list = micAllowedBundles.map {AllowedMicApp(bundle:$0,name:names[$0] ?? $0)}
            .sorted {$0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending}
        if list != micAllowed {micAllowed = list}
    }

    // Retention. A shorter period deletes answers, so the view confirms first.
    func setKeep(_ value:HistoryKeep) {
        let shorter = value.shortens(keep)
        keep = value
        defaults.set(value.rawValue,forKey:"history.keepDays")
        if shorter {keepShortened()}
    }
    func cutoff(_ now:Date = Date())->Date? {keep.cutoff(now)}

    // Approved outputs, by stable UID.
    var approvedUIDs:Set<String> {Set(defaults.stringArray(forKey:SetupState.approvedOutputsKey) ?? [])}
    func isApproved(_ uid:String?)->Bool {uid.map {approvedUIDs.contains($0)} ?? false}
    /// `notify` is false only for the controller's own approvals, which apply the
    /// result themselves.
    func approve(_ output:OutputInfo,notify:Bool = true) {
        defaults.set((approvedUIDs.union([output.uid])).sorted(),forKey:SetupState.approvedOutputsKey)
        var names = defaults.dictionary(forKey:Self.outputNamesKey) as? [String:String] ?? [:]
        names[output.uid] = output.name
        defaults.set(names,forKey:Self.outputNamesKey)
        loadApproved()
        if notify {approvalsChanged()}
    }
    func remove(_ uid:String) {
        defaults.set(approvedUIDs.subtracting([uid]).sorted(),forKey:SetupState.approvedOutputsKey)
        var names = defaults.dictionary(forKey:Self.outputNamesKey) as? [String:String] ?? [:]
        names[uid] = nil
        defaults.set(names,forKey:Self.outputNamesKey)
        loadApproved()
        approvalsChanged()
    }
    private func loadApproved() {
        let names = defaults.dictionary(forKey:Self.outputNamesKey) as? [String:String] ?? [:]
        let list = approvedUIDs.sorted().map {ApprovedOutput(uid:$0,name:names[$0] ?? "Audio output")}
        if list != approved {approved = list}
    }

    // Open at login. Registered once, after setup is complete and only from a
    // copy that does not need to move. Turning it off later is never undone by
    // the app. A copy on the disk image or a translocated one shows .unavailable
    // and never registers: the item would point at a path that goes away.
    func registerOnFirstLaunch() {
        guard ready, !defaults.bool(forKey:Self.loginOfferedKey) else {refreshLogin();return}
        defaults.set(true,forKey:Self.loginOfferedKey)
        if LoginState(login.status) != .on {try? login.register()}
        refreshLogin()
    }
    func refreshLogin() {
        let state = needsMove() ? .unavailable : LoginState(login.status)
        if openAtLogin != state {openAtLogin = state;loginRevision += 1}
        // A failed switch stays explained until macOS shows what was asked for (Neon core 3: it
        // was cleared right away, so the user never saw it).
        if let wanted = loginWanted, wanted ? (state == .on || state == .needsApproval) : state == .off {
            loginWanted = nil
            loginProblem = ""
        }
    }
    /// What the last failed Open at login switch asked for (true: on), while its problem shows.
    private var loginWanted:Bool?
    func setOpenAtLogin(_ on:Bool) {
        loginProblem = ""
        loginWanted = nil
        // R1: the first registration waits for setup. Turning it off is always allowed.
        guard !needsMove(), !on || setupDone else {refreshLogin();return}
        defaults.set(true,forKey:Self.loginOfferedKey)
        loginRevision += 1
        do {
            if on {try login.register()} else {try login.unregister()}
        } catch {
            loginWanted = on
            loginProblem = on ? "Could not turn this on. Try again from System Settings."
                : "Could not turn this off. Try again from System Settings."
        }
        refreshLogin()
    }
    func openLoginItems() {login.openSettings()}

    /// What the Setup Guide's Done screen shows for Open at login: on until it
    /// was offered once (the default), then what macOS has. An item waiting for
    /// approval in System Settings counts as on.
    var openAtLoginSuggestion:Bool {
        !defaults.bool(forKey:Self.loginOfferedKey) || openAtLogin == .on || openAtLogin == .needsApproval
    }
    /// The Done screen's Open at login choice. Only once setup is complete and
    /// never from a copy that must move first. It counts as the first offer, so
    /// registerOnFirstLaunch never overrides it, and an item that already matches
    /// (on, or waiting for approval) is left alone.
    func applySetupChoice(openAtLogin on:Bool) {
        guard ready else {refreshLogin();return}
        defaults.set(true,forKey:Self.loginOfferedKey)
        let state = LoginState(login.status)
        if on == (state == .on || state == .needsApproval) {refreshLogin();return}
        setOpenAtLogin(on)
    }
    /// The Setup Guide's Done, right after it wrote setup.completed. Only the switches the
    /// person changed there arrive (nil: untouched); every other choice keeps its current
    /// value, including one changed in Settings or macOS while the guide was open (INS-05).
    /// Open at login comes first, with macOS's state read fresh, so nothing registers
    /// before that choice is applied: a changed switch is applied as chosen; an untouched one
    /// registers only the very first time (registerOnFirstLaunch), never after it was
    /// offered or turned off elsewhere. Then history and automatic start, then
    /// setupCompleted, which arms through the always-on controller.
    /// `installUpdates` is the guide's fourth toggle (U28), applied only if flipped; turning it
    /// on also turns daily checks on, since automatic install needs them. It runs before the
    /// updater starts (didComplete), so it is written through SPUUpdaterSettings.
    func applySetupChoices(history:Bool?,autoStart starting:Bool?,openAtLogin on:Bool?,installUpdates install:Bool? = nil) {
        refreshLogin()
        if let on {applySetupChoice(openAtLogin:on)} else {registerOnFirstLaunch()}
        if let history, history != saveHistory {saveHistory = history}
        if let starting, starting != autoStart {autoStart = starting}
        if let install {
            if install && !checkDaily {checkDaily = true}
            if install != installUpdates {installUpdates = install}
        }
        setupCompleted()
    }
    /// Remove Skydive Voice data: unregister and forget the offer, so setting up
    /// again starts from the default. Returns whether macOS no longer lists the item
    /// (checked afterwards: unregistering an item that was never there can throw too).
    @discardableResult
    func removeLoginItem()->Bool {
        loginRevision += 1
        try? login.unregister()
        defaults.removeObject(forKey:Self.loginOfferedKey)
        loginProblem = ""
        loginWanted = nil
        refreshLogin()
        let state = LoginState(login.status)
        return state != .on && state != .needsApproval
    }
}

// MARK: - Controller

// Connects the policy, the watcher, the overlay probe, the microphone guard
// and the history archive. The app delegate supplies Host closures, so tests
// drive this with fakes.
@MainActor
final class AlwaysOn {
    struct Host {
        var monitoring:()->(enabled:Bool,automatic:Bool) = {(false,false)}
        var watch:()->Void = {}
        var start:(_ automatic:Bool)->Void = {_ in}
        var stop:()->Void = {}
        var setAutomatic:(Bool)->Void = {_ in}
        // Automatic start turned off while live: manual playback with this message.
        var manual:(String)->Void = {_ in}
        var stopAutomaticSpeech:()->Void = {}
        var tick:()->Void = {}
        var refresh:()->Void = {}
        // History Replay: the normal manual playback path for this record.
        // Needs no Skydive and no monitoring.
        var replay:(_ text:String,_ uuid:UUID)->Void = {_,_ in}
        /// Shows a skipped-answer note on the pill (nil hides it).
        var note:(PillNote?)->Void = {_ in}
        /// Plays the Recent answer with this time, as a click would (manual playback).
        var playRecent:(Double)->Void = {_ in}
        /// History deleted answers (Astra 2): drop these Recent answers (their times; nil: all)
        /// from the replay list and any open menu, and stop playback when `stop`.
        var forgotten:(_ times:Set<Double>?,_ stop:Bool)->Void = {_,_ in}
    }
    var host = Host()
    /// Skipped answers, for the pill, Help, Copy diagnostics and History (LastNote).
    var skips = NoteLog.shared
    private(set) var policy = AutoStartPolicy()
    let settings:GeneralSettings
    let watcher:SkydiveWatcher
    let archive:HistoryArchive
    let input:InputActivity
    var locked:()->Bool = LockState.locked
    var output:()->OutputInfo? = OutputInfo.current
    /// Whether Skydive's overlay is on screen; nil when the window list cannot be read.
    var overlayVisible:(pid_t)->Bool? = OverlayProbe.visibility
    // The call guard's last complete-or-not snapshot (nil while it is not listening).
    var micSnapshot:()->InputActivity.Snapshot? = {nil}
    /// A fresh one-time read of every process's microphone use, for when the listeners' snapshot
    /// is missing or incomplete. Nil when Core Audio's process objects cannot be read.
    var micReadNow:()->[InputActivity.Entry]? = {InputActivity.ProcessAPI.coreAudio.entries()}
    #if TESTING
    /// Tests: a complete snapshot with these entries, or nil for "not listening" (and nothing
    /// readable now either).
    var micEntries:()->[InputActivity.Entry]? {
        get {{ [micSnapshot] in micSnapshot().flatMap {$0.complete ? $0.entries : nil} }}
        set {
            micSnapshot = { newValue().map {InputActivity.Snapshot(entries:$0,complete:true)} }
            micReadNow = {nil}
        }
    }
    #endif
    /// A process's identity (pid and start time), so an allowance never carries over to a reused
    /// pid. A pid whose start time cannot be read gets start time 0.
    var identity:(pid_t)->SkydiveProcess = { SkydiveProcess.lookup($0) ?? SkydiveProcess(pid:$0,started:0) }
    /// A process's signing team (MicGuard.team), cached per process launch.
    var team:(pid_t)->String? = {_ in nil}
    /// The signing-team read cachedTeam makes; a seam for tests.
    var teamRead:(pid_t)->String? = MicGuard.team
    /// Signing teams that were read, per process launch. A failed read is not kept (Opus low 3).
    private var teams:[SkydiveProcess:String] = [:]
    var now:()->Date = Date.init
    var clock:()->Double = {ProcessInfo.processInfo.systemUptime}

    // Two-stage watch. standby: no capture, only the metadata probe.
    private(set) var standby = false
    // Live monitoring (not the silent watch) and the Setup Guide's Try it are the
    // only times the call guard listens to Core Audio.
    private var monitoringLive = false
    private var guideWatching = false
    private var absentSince:Double?
    static let standbyGrace = 10.0
    static let probeInterval = 1.5
    private var probe:Timer?
    private var resumeWork:DispatchWorkItem?
    private var resumeTries = 0
    private(set) var suspended = false
    private var daily:NSBackgroundActivityScheduler?

    // One-click approval for the current output, and the mic pause.
    private(set) var prompt:OutputInfo?
    private(set) var micBlocker:String?
    private(set) var micBlockerBundle = ""
    /// "Allow anyway for this session": the call processes it was given for (Astra 4), and only
    /// those, so a later call in another app still pauses. A set, so two call apps capturing at
    /// once are each allowed with one click instead of taking turns (Neon A2). Persisted as those
    /// processes' identities only (pid and start time, like autoStart.latch) so an update's
    /// relaunch keeps them (U14). Each ends when its process ends; all end when Skydive quits.
    /// Never any answer text. A single value (an earlier build) still reads; a Skydive process
    /// saved by 1.0.0 never matches a call process, so it simply ends.
    nonisolated static let micOverrideKey = "autoStart.micOverride"
    private var micOverride = Set<SkydiveProcess>() {
        didSet {
            guard micOverride != oldValue else {return}
            let sorted = micOverride.sorted {($0.pid,$0.started) < ($1.pid,$1.started)}
            if !sorted.isEmpty, let data = try? JSONEncoder().encode(sorted) {
                settings.defaults.set(data,forKey:Self.micOverrideKey)
            } else {settings.defaults.removeObject(forKey:Self.micOverrideKey)}
        }
    }
    nonisolated static func decodeOverride(_ data:Data)->Set<SkydiveProcess> {
        if let list = try? JSONDecoder().decode([SkydiveProcess].self,from:data) {return Set(list)}
        if let one = try? JSONDecoder().decode(SkydiveProcess.self,from:data) {return [one]}
        return []
    }
    /// The call guard could not attribute microphone use to any process at its last check: it
    /// pauses nothing then, rereads at every check, and Copy diagnostics says so.
    private(set) var callAttributionFailed = false
    /// Copy diagnostics: "off" (the switch), "unavailable" (last check could not attribute
    /// capture to any process), else "on".
    var callDetection:String {
        guard settings.pauseForMic else {return "off"}
        return callAttributionFailed ? "unavailable" : "on"
    }
    /// When Skydive's overlay was last seen, or a new Skydive process appeared (clock()), and the
    /// Skydive process that was. The update gate's 30 quiet minutes count from here, for that
    /// process only (U10, F4).
    private(set) var lastOverlaySeen:Double?
    /// The process by pid and start time (Neon core 5): a reused pid or a relaunch not observed
    /// is a new process with its own quiet minutes.
    private(set) var overlayProcess:SkydiveProcess?
    var overlayPid:pid_t? {overlayProcess?.pid}
    private func quietProcess(_ pid:pid_t)->SkydiveProcess {
        if let process, process.pid == pid {return process}
        return identity(pid)
    }
    func overlaySeen(pid:pid_t? = nil) {
        lastOverlaySeen = clock()
        if let pid = pid ?? process?.pid {overlayProcess = quietProcess(pid)}
    }
    /// The Skydive part of the update gate's snapshot, with monitoring on or off: a Skydive
    /// process not seen before starts its quiet minutes now, and none running clears them.
    func updateSkydive(_ s:inout SafeSnapshot,running pid:pid_t?) {
        s.skydive = pid != nil
        s.lastOverlaySeen = skydiveQuiet(pid)
    }
    /// The update gate's overlay read: on screen or unknown stamps that process's quiet minutes.
    func updateOverlay(running pid:pid_t?,visible:(pid_t)->Bool?)->(visible:Bool?,lastSeen:Double?) {
        guard let pid else {return (false,skydiveQuiet(nil))}
        let seen = visible(pid)
        if seen != false {overlaySeen(pid:pid)}
        return (seen,skydiveQuiet(pid))
    }
    private func skydiveQuiet(_ pid:pid_t?)->Double? {
        guard let pid else {lastOverlaySeen = nil;overlayProcess = nil;return nil}
        if quietProcess(pid) != overlayProcess || lastOverlaySeen == nil {overlaySeen(pid:pid)}
        return lastOverlaySeen
    }

    // History identity for Recent answers and playback callbacks.
    private var recent:[Double:UUID] = [:]
    // The request Speech is working on (its ticket), whether it was heard yet, and the
    // record it may mark spoken.
    private var current:Utterance?
    private var currentHeard = false
    private var spokenTargets = Set<UUID>()
    private(set) var nowPlaying:UUID?
    private(set) var automaticAudio = false
    // The output automatic speech was last heard on during this monitoring session.
    private var lastAutomatic:String?
    var historyUpdated:()->Void = {}
    // Standby probes: a verified absence at the given clock time (the worker's
    // five-minute unload keeps counting), and the overlay coming back.
    var absenceVerified:(Double)->Void = {_ in}
    var leftStandby:()->Void = {}
    // The History window, kept by the app delegate glue.
    var window:HistoryWindow?

    init(settings:GeneralSettings = .shared,watcher:SkydiveWatcher? = nil,
         archive:HistoryArchive = HistoryArchive(),input:InputActivity = InputActivity()) {
        self.settings = settings
        self.watcher = watcher ?? SkydiveWatcher()
        self.archive = archive
        self.input = input
        policy.enabled = settings.autoStart
        // Setup complete and not running from the disk image or a translocated copy.
        policy.setupDone = settings.ready
        policy.latch = (settings.defaults.data(forKey:"autoStart.latch")).flatMap {
            try? JSONDecoder().decode(AutoStartPolicy.LatchRecord.self,from:$0)
        }
        micOverride = settings.defaults.data(forKey:Self.micOverrideKey).map(Self.decodeOverride) ?? []
        micSnapshot = { [weak input] in input?.state }
        team = { [weak self] pid in self?.cachedTeam(pid) ?? nil }
        archive.changed = { [weak self] in self?.historyUpdated() }
        input.changed = { [weak self] in self?.inputChanged() }
    }

    var process:SkydiveProcess? {watcher.process}
    // The 0.5 s capture timer and scan loop run only for a verified Skydive
    // process with a visible overlay (or within the short grace after it).
    var scanning:Bool {process != nil && !standby && !suspended}
    var isWatching:Bool {policy.phase == .watching}

    func install() {
        settings.autoStartChanged = { [weak self] _ in self?.reevaluate() }
        settings.approvalsChanged = { [weak self] in self?.approvalsChanged() }
        settings.micSettingsChanged = { [weak self] in self?.micSettingsChanged() }
        settings.historyChanged = { [weak self] in self?.historyUpdated() }
        settings.setupCompleted = { [weak self] in self?.defaultsChanged() }
        settings.keepShortened = { [weak self] in self?.prune() }
        settings.clearHistory = { [weak self] in self?.clearHistory() }
        watcher.changed = { [weak self] old,new in self?.skydiveChanged(from:old,to:new) }
        watcher.start()
        prune()
        scheduleDailyPrune()
    }
    // Retention also runs once a day while the app runs. The system schedules
    // this low-priority activity, so it adds no timer of the app's own.
    private func scheduleDailyPrune() {
        guard daily == nil else {return}
        let task = NSBackgroundActivityScheduler(identifier:"com.skydivevoice.history.retention")
        task.repeats = true
        task.interval = 24*60*60
        task.tolerance = 60*60
        task.qualityOfService = .background
        task.schedule { [weak self] done in
            Task { @MainActor in
                self?.prune()
                done(.finished)
            }
        }
        daily = task
    }

    // MARK: Skydive and overlay events

    func skydiveChanged(from old:SkydiveProcess?,to new:SkydiveProcess?) {
        // Another Skydive (or none): no note it showed is shared any more (FINAL-03).
        endNotes()
        skips.sessionEnded()
        held = nil
        if old != nil {
            archive.closeSession()
            recent.removeAll()
            micOverride = []
            prompt = nil
            standby = false
            absentSince = nil
            if policy.gone() == .stop {host.stop()}
        }
        if new == nil {
            // Skydive quit: its quiet minutes go with it; the next process starts its own.
            lastOverlaySeen = nil
            overlayProcess = nil
        }
        if let new {
            overlaySeen(pid:new.pid)
            archive.closeSession()
            prune()
            apply(policy.found(new,monitoring:host.monitoring().enabled,locked:locked()))
        }
        syncProbe()
        host.tick()
        host.refresh()
    }
    // The capture path verified an overlay frame. Returns true when this
    // armed live mode, so the caller rescans from the new silent baseline.
    @discardableResult
    func overlayVerified()->Bool {
        // Absent for a while before this frame: the overlay is newly up (Opus F2).
        if let since = absentSince, clock() - since >= Self.freshAfter {overlayNew = true}
        absentSince = nil
        overlaySeen()
        guard isWatching else {overlayNew = false;return false}
        apply(policy.overlay(approved:settings.isApproved(output()?.uid)))
        overlayNew = false
        return true
    }
    /// While watching arms live mode: the overlay newly appeared after its absence was verified
    /// (the capture loop saw no window for `freshAfter` seconds, or standby's probe), not one
    /// restored after unlock or already up at a manual start. Live mode then arms without the
    /// silent baseline, so the answer that brought the overlay up is spoken (Opus F2).
    private(set) var overlayNew = false
    static let freshAfter = 1.2
    /// A probe (or the capture path entering standby) really saw the overlay absent during this
    /// watch. Standby alone proves nothing: a watch starts in standby with the overlay possibly
    /// already up, and its stale answer must keep the silent baseline (Opus N1, Neon A1).
    /// Cleared whenever monitoring starts or stops.
    private var absenceSeen = false
    func overlayAbsent() {
        let t = clock()
        if absentSince == nil {absentSince = t}
        if let since = absentSince, t - since >= Self.standbyGrace, !standby {
            standby = true
            absenceSeen = true
            syncProbe()
        }
    }
    func probeTick() {
        guard let process, !suspended else {syncProbe();return}
        // A window list that cannot be read counts as the overlay on screen: never as an absence.
        if overlayVisible(process.pid) != false {
            overlaySeen()
            let was = standby
            if was && isWatching && absenceSeen {overlayNew = true}
            absenceSeen = false
            standby = false
            absentSince = nil
            syncProbe()
            if was {leftStandby()}
        } else if standby {
            absenceSeen = true
            absenceVerified(clock())
        }
        host.tick()
    }
    static let probeContinuity = probeInterval*2 + 1
    // Monitoring turned on or off by any path.
    func monitoringChanged(_ enabled:Bool,watching:Bool = false) {
        // Monitoring did not watch continuously across this: it shares no earlier note (FINAL-03).
        endNotes()
        standby = enabled && watching
        absentSince = nil
        overlayNew = false
        absenceSeen = false
        // Monitoring only starts after an unlock check or a click.
        if enabled {suspended = false}
        // A watch that starts while Skydive runs with no overlay on screen has seen it absent, so
        // an overlay that appears before the first probe tick is new (Opus low 1, round 3
        // verification). One that cannot be read, or is up, proves nothing.
        if standby, let process {absenceSeen = overlayVisible(process.pid) == false}
        monitoringLive = enabled && !watching
        // Cleared before the listeners are synced, so stopping never leaves them running
        // for automatic audio that already ended with monitoring (Neon round 3).
        if !enabled {
            policy.monitoringStopped()
            held = nil
            prompt = nil
            micBlocker = nil
            micBlockerBundle = ""
            automaticAudio = false
            lastAutomatic = nil
        }
        syncInput()
        syncProbe()
        // An overlay may already be up: check once now instead of after a full interval.
        if standby {DispatchQueue.main.async { [weak self] in self?.probeTick() }}
    }
    private func syncProbe() {
        let wanted = standby && !suspended && process != nil && host.monitoring().enabled
        if wanted && probe == nil {
            let timer = Timer(timeInterval:Self.probeInterval,repeats:true) { [weak self] _ in
                MainActor.assumeIsolated {self?.probeTick()}
            }
            timer.tolerance = 0.3
            RunLoop.main.add(timer,forMode:.common)
            probe = timer
        } else if !wanted, let timer = probe {
            timer.invalidate()
            probe = nil
        }
    }
    var probeRunning:Bool {probe != nil}

    private func apply(_ decision:AutoStartPolicy.Decision) {
        switch decision {
        case .nothing: break
        case .watch: host.watch()
        case .stop: host.stop()
        case let .start(automatic,offer):
            host.start(automatic)
            prompt = offer ? output() : nil
        case .manual:
            if automaticAudio {host.stopAutomaticSpeech()}
            prompt = nil
            host.manual(Self.autoStartOffMessage)
        }
        saveLatch()
    }
    static let autoStartOffMessage = "Automatic start is off. Manual playback only"

    // MARK: Suspension

    func suspend() {
        resumeWork?.cancel()
        resumeWork = nil
        let state = host.monitoring()
        policy.suspended(monitoring:state.enabled,output:output()?.uid,automatic:state.automatic,lastAutomatic:lastAutomatic)
        suspended = true
        endNotes()
        syncInput()
        syncProbe()
    }
    // Wake, unlock, screensaver end and display changes all land here. A short
    // debounce lets displays and audio settle before anything re-arms.
    func scheduleResume(after delay:Double = 1.5) {
        resumeTries = 0
        queueResume(after:delay)
    }
    private func queueResume(after delay:Double) {
        resumeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.resume() }
        resumeWork = work
        DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:work)
    }
    func resume() {
        resumeWork = nil
        // The session can report locked for a moment after the unlock notice.
        guard !locked() else {
            if suspended && resumeTries < 5 {resumeTries += 1;queueResume(after:2)}
            return
        }
        suspended = false
        watcher.refresh()
        prune()
        let current = output()?.uid
        apply(policy.resumed(running:process,monitoring:host.monitoring().enabled,output:current,
                             approved:settings.isApproved(current),locked:false))
        syncProbe()
        host.refresh()
    }

    // MARK: Person's choices

    func userTurnedOff() {policy.userTurnedOff();saveLatch()}
    func userChoseManual() {policy.userChoseManual();prompt = nil;saveLatch()}
    // The person confirmed the Start automatic replies alert for `output` (the one it
    // named), and monitoring started. Approves exactly that output.
    func userStartedAutomatic(on output:OutputInfo?) {
        if let output {settings.approve(output,notify:false)}
        policy.userStartedAutomatic()
        prompt = nil
        saveLatch()
    }
    // The prompt's "Speak on <output>?" click. `uid` is the output that row or button
    // showed. If the route changed after it was drawn, nothing is approved: the prompt
    // follows the new output and asks again.
    func approvePrompt(uid:String?) {
        guard let shown = prompt, shown.uid == uid, let current = output(), current.uid == shown.uid else {
            if prompt != nil {prompt = output()}
            outputChanged()
            host.refresh()
            return
        }
        settings.approve(current,notify:false)
        policy.userStartedAutomatic()
        prompt = nil
        saveLatch()
        if host.monitoring().enabled {host.setAutomatic(true)}
        // Opus F3: the answer that waited for this OK plays now, if it is under 30 seconds old.
        if let waiting = held, clock() - waiting.at < Self.heldFor {host.playRecent(waiting.recent)}
        held = nil
        host.refresh()
    }
    // "Allow anyway for this session" for the app the clicked row or button named
    // (`shown`). If another app took the mic since it was drawn, nothing is allowed and
    // the controls refresh to name the current one (INS-02).
    // The allowance covers that one call process (Astra 4): another call app, or a new call
    // process, pauses again.
    func allowMicAnyway(shown:String) {
        _ = micBlocked()
        guard let current = micBlocker, current == shown, let call = micBlockerProcess else {
            host.refresh()
            return
        }
        micOverride.insert(call)
        micBlocker = nil
        micBlockerBundle = ""
        micBlockerProcess = nil
        _ = micBlocked()
        host.refresh()
    }
    /// The Settings footer's actions, bound to what it showed (Display.primaryAction(for:)).
    func connect(_ display:Display) {
        display.approve = { [weak self] uid in self?.approvePrompt(uid:uid) }
        display.allowMic = { [weak self] app in self?.allowMicAnyway(shown:app) }
        display.allowMicAlways = { [weak self] bundle in self?.alwaysAllowMic(bundle:bundle) }
    }
    // "Always allow while <App> uses the mic": stored by the call app's bundle identifier and the
    // signing team of the process that was using the mic. `shown` is the app the clicked row or
    // button named. The blocker is checked again first: if another app took over the mic since
    // that control was drawn, nothing is allowed and the controls refresh to name the current
    // app (REV-06).
    func alwaysAllowMic(bundle shown:String) {
        _ = micBlocked()
        guard !shown.isEmpty, shown == micBlockerBundle, let name = micBlocker else {
            host.refresh()
            return
        }
        settings.allowMicApp(shown,name:name,team:micBlockerProcess.flatMap {team($0.pid)})
        _ = micBlocked()
        host.refresh()
    }
    func reevaluate() {
        setupTransition()
        let state = host.monitoring()
        apply(policy.setAllowed(enabled:settings.autoStart,setupDone:settings.ready,
                                monitoring:state.enabled,automatic:state.automatic,locked:locked()))
        // A manual session never shows the output question.
        if policy.intent == .manual {prompt = nil}
        syncProbe()
        host.refresh()
    }
    // Setup Guide or Settings changed shared keys (setup.completed, history.enabled,
    // autoStart.enabled). Arming and the first login item follow setup completion.
    func defaultsChanged() {
        settings.reload()
        setupTransition()
        guard settings.ready != policy.setupDone else {return}
        reevaluate()
    }
    // What follows setup completion, on whichever path sees it first (the guide's Done may
    // set automatic start, whose callback reevaluates before this observer runs), never only
    // on one of them (REV-10, Neon round 3): history may write again after Remove Skydive
    // Voice data, and the first login item is offered once. It runs before the policy learns
    // about the completion, so it sees the transition. The guide applies its Open at login
    // choice before anything here can run, so this never registers against that choice.
    private func setupTransition() {
        guard settings.ready else {return}
        if archive.removed {archive.resumeAfterRemoval()}
        if !policy.setupDone {settings.registerOnFirstLaunch()}
    }
    /// The app is quitting: queued history work finishes and the database closes first.
    func prepareForTermination() {
        daily?.invalidate()
        daily = nil
        archive.shutdown()
    }
    private func saveLatch() {
        if let latch = policy.latch, let data = try? JSONEncoder().encode(latch) {
            settings.defaults.set(data,forKey:"autoStart.latch")
        } else {settings.defaults.removeObject(forKey:"autoStart.latch")}
    }

    // MARK: Output

    // Any output change. Only a session that wants automatic replies (policy.intent)
    // changes anything: automatic speech continues only on an approved output, and
    // returning to one (A -> B -> A) resumes it. A manual session (chosen by hand, by
    // turning automatic start off, or by the echo guard) stays manual whatever the
    // route does. After an unlock on a different output, only the earlier output
    // resumes by itself; with an unknown earlier output only the click does.
    func outputChanged() {
        let state = host.monitoring()
        guard state.enabled, policy.intent != .manual else {return}
        let current = output()
        if policy.resumes(on:current?.uid,approved:settings.isApproved(current?.uid)) {
            policy.outputReturned()
            prompt = nil
            if !state.automatic {host.setAutomatic(true)}
        } else {
            if state.automatic {host.setAutomatic(false)}
            if automaticAudio {host.stopAutomaticSpeech()}
            prompt = current
        }
        host.refresh()
    }
    // Settings > Playback removed an approved output, or another part of the app
    // approved one. Removing the output in use stops automatic speech there now.
    func approvalsChanged() {
        if automaticAudio && !settings.isApproved(output()?.uid) {host.stopAutomaticSpeech()}
        outputChanged()
    }
    func offerPrompt() {prompt = output()}

    // MARK: Automatic speech gate

    // Checked before admission and again right before every chunk plays.
    func automaticAllowed()->Bool {automaticBlock() == nil && !suspended}
    /// Why automatic speech may not play now, as a skipped answer's reason: the output waits for
    /// an OK, or a call uses the microphone. Nil while it may (and while the Mac is locked, where
    /// nothing is read at all).
    func automaticBlock()->SkipReason? {
        guard !suspended else {return nil}
        guard settings.isApproved(output()?.uid) else {return .heldForOutput}
        return micBlocked() ? .call : nil
    }
    /// The process the current pause names, for "Allow anyway for this session".
    private(set) var micBlockerProcess:SkydiveProcess?
    private func micBlocked()->Bool {
        guard settings.pauseForMic else {
            callAttributionFailed = false
            if micBlocker != nil {micBlocker = nil;host.refresh()}
            micBlockerBundle = ""
            micBlockerProcess = nil
            return false
        }
        // An allowance ends with its call process.
        let alive = micOverride.filter {identity($0.pid) == $0}
        if alive != micOverride {micOverride = alive}
        let verdict = MicGuard.verdict(snapshot:micSnapshot(),readNow:micReadNow,identity:identity,exempt:micOverride,
                                       allowed:{ [settings,team] entry,app in
            settings.micAllows(bundle:entry.bundle,app:app,team:{team(entry.pid)})
        })
        callAttributionFailed = verdict == .unknown
        var found:MicGuard.Blocker?
        switch verdict {
        case let .call(blocker): found = blocker
        case .clear: break
        case .unknown:
            // Opus low 2 (round 3 verification): a read that names nothing does not lift a pause
            // in the middle of a call. The pause stays while its call process still runs (same pid
            // and start time); it lifts once that process is gone or a fresh read is clear.
            if let name = micBlocker, let process = micBlockerProcess, process.started != 0,
               identity(process.pid) == process, !micOverride.contains(process),
               !settings.micAllows(bundle:micBlockerBundle,app:CallApps.app(for:micBlockerBundle),
                                   team:{ [team] in team(process.pid)}) {
                // Astra (round 4 check): "Always allow" saved during this pause lifts it too.
                found = MicGuard.Blocker(name:name,bundle:micBlockerBundle,process:process)
            }
        }
        micBlockerBundle = found?.bundle ?? ""
        micBlockerProcess = found?.process
        if found?.name != micBlocker {micBlocker = found?.name;host.refresh()}
        return found != nil
    }
    private func cachedTeam(_ pid:pid_t)->String? {
        let key = identity(pid)
        if let known = teams[key] {return known}
        guard let value = teamRead(pid) else {return nil}
        if teams.count > 64 {teams.removeAll()}
        teams[key] = value
        return value
    }
    private func inputChanged() {
        // Not listening on purpose (watch only, stopped, locked, guard off): a late
        // Core Audio report is not a new blocker.
        guard guardActive else {clearBlocker();syncFallback();return}
        let blocked = micBlocked()
        if blocked && automaticAudio {
            automaticAudio = false
            host.stopAutomaticSpeech()
        }
        syncFallback()
    }
    // INS-03: a snapshot the guard cannot trust (a listener that could not be installed, a
    // list or process it could not read) sends no notice when a call starts. While
    // automatic audio is queued or playing, and only then, the check (a fresh read of every
    // process) repeats every half second, so even fully buffered audio stops within that time
    // once the call can be named; while nothing can be read it is also the retry. No timer
    // otherwise: it ends with that audio, a complete snapshot, the switch or the lock.
    static let fallbackInterval = 0.5
    private var fallback:Timer?
    var fallbackRunning:Bool {fallback != nil}
    #if TESTING
    var fallbackTimer:Timer? {fallback}
    #endif
    // The app keeps one controller for its lifetime; a dropped one (tests) leaves no
    // repeating timer on the main run loop (Neon round 4).
    isolated deinit {
        fallback?.invalidate()
        probe?.invalidate()
    }
    private func syncFallback() {
        let wanted = guardActive && automaticAudio && micSnapshot()?.complete != true
        if wanted && fallback == nil {
            let timer = Timer(timeInterval:Self.fallbackInterval,repeats:true) { [weak self] _ in
                MainActor.assumeIsolated {self?.inputChanged()}
            }
            timer.tolerance = 0.1
            RunLoop.main.add(timer,forMode:.common)
            fallback = timer
        } else if !wanted, let timer = fallback {
            timer.invalidate()
            fallback = nil
        }
    }
    // The guard listens while live monitoring or Try it needs it, and until any automatic
    // request ends (a Try it answer that plays by itself keeps it listening after the
    // watch stopped), and only while the switch is on and the Mac is not locked.
    private var guardActive:Bool {settings.pauseForMic && !suspended && (monitoringLive || guideWatching || automaticAudio)}
    private func syncInput() {
        if guardActive {input.start()} else {input.stop();clearBlocker()}
        syncFallback()
    }
    private func clearBlocker() {
        callAttributionFailed = false
        micBlockerBundle = ""
        micBlockerProcess = nil
        if micBlocker != nil {micBlocker = nil;host.refresh()}
    }
    // The guard's switch or its allowed apps changed in Settings: listen (or stop)
    // now and re-check the audio already playing or queued.
    func micSettingsChanged() {
        syncInput()
        inputChanged()
        host.refresh()
    }
    // Try it watches for an answer: the guard listens so a found answer plays without
    // a click only when no other app is on a call.
    func guideObserving(_ on:Bool) {
        guideWatching = on
        // A new watch ignores what is already on screen, so it joins only notes from now on.
        if on {tryItWatch &+= 1}
        syncInput()
    }
    var micMessage:String? {micBlocker.map {"Automatic speech paused: \($0) is using the microphone"}}

    // The Setup Guide's Try it plays found answers through the normal playback path.
    // Nothing plays while the Mac is locked or asleep. An answer that plays without a
    // click is an automatic request in every way (REV-04): it needs an approved output
    // and no other app on the microphone now, and Companion.speak rechecks exactly that
    // (automaticAllowed) before every chunk, so a call or a removed approval stops it.
    // The button stays for the click, which is the person's own choice.
    func guidePlaybackAllowed(automatic:Bool)->Bool {
        guard !suspended else {return false}
        return !automatic || automaticAllowed()
    }

    // MARK: History

    // Each answer the gate accepted in this read, once, silent and simultaneous
    // ones included. The newest Recent answer, if this read added it, is linked to
    // its record for Replay. Returns the record for the speech candidate, if any.
    func recordAccepted(_ gate:ReplyGate,topics:[String:String],newRecent:Bool,spoken text:String?)->UUID? {
        var result:UUID?
        let first = gate.recent.first
        for answer in gate.accepted {
            let time = newRecent && first?.0 == answer ? first?.1 : nil
            let id = record(answer,topic:topics[answer],recentTime:time)
            // The answer to speak, or the one answer the silent baseline took (LastNote).
            if answer == text || (text == nil && gate.silenced && gate.accepted.count == 1) {result = id}
        }
        return result
    }

    // Every accepted answer is recorded once, silent ones included. Nothing is saved before
    // setup is complete (INS-06): history is on by default, and the Setup Guide's Done screen
    // is where that choice is shown, so someone who skipped setup and started monitoring
    // from the menu never has answers kept without having seen it. Every accepted answer is
    // also noted for Try it, whether it is saved, spoken or neither (manual mode), so a note
    // Try it plays marks its record spoken once heard (FINAL-04).
    @discardableResult
    func record(_ text:String,topic:String?,recentTime:Double?)->UUID? {
        var uuid:UUID?
        if settings.saveHistory, settings.setupDone {
            let saved = archive.record(text,topic:topic,at:now(),skydive:process)
            if let recentTime {
                recent[recentTime] = saved
                recent = recent.filter {recentTime - $0.key < 900}
            }
            uuid = saved
        }
        monitoringSaw(text,record:uuid)
        return uuid
    }
    func entry(forRecent time:Double?)->UUID? {time.flatMap {recent[$0]}}
    // Speech's per-request events (PlaybackEvent). Every event names its ticket, so
    // the end of a replaced request never clears the one that replaced it. Spoken is
    // set only when that request's audio actually started; cancelled, failed, paused
    // before any audio or expired stays unspoken.
    func playback(_ event:PlaybackEvent) {
        switch event {
        case let .queued(request):
            // Something plays now: a skipped-answer note on the pill gives way.
            host.note(nil)
            current = request
            currentHeard = false
            spokenTargets = Set(request.uuid.map {[$0]} ?? [])
            nowPlaying = request.uuid
            automaticAudio = request.automatic
            syncInput()
        case let .audible(request):
            for i in notes.indices where notes[i].ticket == request.id {notes[i].heard = true}
            guard current?.id == request.id else {return}
            currentHeard = true
            // Only the current request, heard on an approved output, sets where automatic
            // speech may resume after a lock (Neon round 4).
            if request.automatic && monitoringLive, let uid = output()?.uid, settings.isApproved(uid) {lastAutomatic = uid}
            let heard = spokenTargets
            spokenTargets = []
            for uuid in heard {archive.markSpoken(uuid)}
            if request.automatic {skips.spoken(record:request.uuid)}
        case let .ended(request,audible):
            for i in notes.indices where notes[i].ticket == request.id {
                notes[i].ended = true
                if audible {notes[i].heard = true}
            }
            guard current?.id == request.id else {return}
            current = nil
            spokenTargets = []
            nowPlaying = nil
            automaticAudio = false
            syncInput()
        }
    }
    // MARK: One note, two observers (INS-08, FINAL-03, FINAL-04)

    // Monitoring and the Setup Guide's Try it each recognize a visible note through their own
    // gates, so one answer on screen can reach both. Whichever plays it first owns that
    // playback; the other joins it instead of playing it again, history's record is marked
    // spoken once that playback is heard (Try it's own playback included, automatic or
    // clicked, and with monitoring in manual mode), and Try it shows it as heard.
    //
    // They share it only while it is provably the same note (FINAL-03):
    // - the same verified Skydive process: a new or vanished process ends every association;
    // - monitoring joins a note at most once: its gate accepts a note once while it stays on
    //   screen, so the same words accepted again are a new note;
    // - Try it joins only notes noted during its current watch: a watch ignores notes already
    //   on screen when it starts, so anything older is another note;
    // - not once monitoring's capture saw Skydive's overlay without it for `goneAfter` seconds
    //   (no overlay window, or confirmed reads that do not show it), counting only reads that
    //   began after it was noted: the next identical answer is a new note;
    // - not across monitoring starting or stopping, a lock, Clear all or Remove data;
    // - and never longer than `sharedWindow` seconds.
    // Associations keep a keyed digest of the answer's note identity (noteIdentity, as ReplyGate
    // compares notes: VERIFY-02), never its text, and nothing after they end.
    enum AnswerSource {case monitoring, tryIt}
    struct SharedStart:Equatable {
        let ticket:Int
        /// The playback was already heard: the caller reports it (no audible event follows).
        let heard:Bool
    }
    static let sharedWindow = 20.0
    /// As ReplyGate: a note missing for this long is gone.
    static let goneAfter = 1.2
    private struct SharedNote {
        let id:Int
        let digest:Data
        let process:SkydiveProcess?
        let at:Double
        /// Try it's watch when it was noted.
        let watch:Int
        var tryIt = false
        var monitoring = false
        var record:UUID?
        /// The playback of this note, by either observer, and what became of it.
        var ticket:Int?
        var heard = false
        var ended = false
        var missingSince:Double?
    }
    private var notes:[SharedNote] = []
    private var nextNote = 0
    private var tryItWatch = 0
    private let noteKey = SymmetricKey(size:.bits256)
    /// Keyed on the note's identity, as ReplyGate keys it (VERIFY-02): the two observers OCR one
    /// note separately, and "Four." and "four" are the same note.
    private func digest(_ text:String)->Data {Data(HMAC<SHA256>.authenticationCode(for:Data(noteIdentity(text).utf8),using:noteKey))}
    #if TESTING
    var sharedNotes:Int {notes.count}
    #endif
    private func pruneNotes() {
        let t = clock(), running = process
        notes.removeAll {t - $0.at > Self.sharedWindow || $0.process != running}
    }
    private func endNotes() {notes.removeAll()}
    @discardableResult
    private func addNote(_ key:Data,tryIt:Bool,monitoring:Bool,record:UUID?)->Int {
        nextNote &+= 1
        notes.append(SharedNote(id:nextNote,digest:key,process:process,at:clock(),watch:tryItWatch,
                                tryIt:tryIt,monitoring:monitoring,record:record))
        if notes.count > 8 {notes.removeFirst(notes.count - 8)}
        return nextNote
    }
    // Monitoring's gate accepted `text` (saved as `record`, or nil): it joins Try it's note of
    // the same answer if there is one it may join, otherwise it is a note of its own.
    private func monitoringSaw(_ text:String,record:UUID?) {
        pruneNotes()
        let key = digest(text)
        guard let i = notes.lastIndex(where: {$0.digest == key && $0.tryIt && !$0.monitoring}) else {
            addNote(key,tryIt:false,monitoring:true,record:record)
            return
        }
        notes[i].monitoring = true
        notes[i].record = record
        if let record, let ticket = notes[i].ticket {attach(record,to:ticket,heard:notes[i].heard)}
    }
    /// Try it's watch recognized `text` (SetupGuideModel.found), whether or not it plays.
    func tryItFound(_ text:String) {
        pruneNotes()
        let key = digest(text)
        if let i = notes.lastIndex(where: {$0.digest == key && $0.monitoring && !$0.tryIt && $0.watch == tryItWatch}) {
            notes[i].tryIt = true
        } else {
            addNote(key,tryIt:true,monitoring:false,record:nil)
        }
    }
    private func noteIndex(_ text:String,for source:AnswerSource)->Int? {
        let key = digest(text)
        return notes.lastIndex {
            $0.digest == key && (source == .monitoring ? $0.monitoring : $0.tryIt && $0.watch == tryItWatch)
        }
    }
    /// What monitoring's capture saw, for the notes it shares (FINAL-03): the marked answers a
    /// confirmed read showed ([] when Skydive had no overlay window), or nil when the read
    /// proves nothing (ReplyGate.shown). `began` is when that capture started.
    func overlayObserved(_ shown:Set<String>?,at began:Double) {
        guard let shown, !notes.isEmpty else {return}
        let present = Set(shown.map(digest))
        for i in notes.indices.reversed() where began > notes[i].at {
            if present.contains(notes[i].digest) {notes[i].missingSince = nil;continue}
            let since = notes[i].missingSince ?? began
            if began - since >= Self.goneAfter {notes.remove(at:i)} else {notes[i].missingSince = since}
        }
    }
    /// Plays `text` automatically for `source` through `start` (which returns the request's
    /// ticket, Companion.speak), or joins the other observer's playback of the same note.
    /// `record` is history's identity for it (monitoring), nil for Try it. Returns the ticket
    /// to follow, or nil when nothing plays (`start` refused, or the other observer's
    /// playback of this note ended without being heard: it is not played a second time).
    func speakShared(_ text:String,record:UUID?,from source:AnswerSource,start:()->Int?)->SharedStart? {
        pruneNotes()
        if noteIndex(text,for:source) == nil {
            if source == .monitoring {monitoringSaw(text,record:record)} else {tryItFound(text)}
        }
        guard let i = noteIndex(text,for:source) else {return nil}
        if let ticket = notes[i].ticket {
            if notes[i].ended && !notes[i].heard {return nil}
            return SharedStart(ticket:ticket,heard:notes[i].heard)
        }
        return play(notes[i].id,start:start)
    }
    /// Try it's playback of a found answer (Companion.guideSpeak). Without a click it is an
    /// automatic request, shared with monitoring (speakShared). A click on the button that
    /// named `confirmed` plays only while that output is still the current one, and `start`
    /// binds the request to it as well (FINAL-02). A playback of this note that is already
    /// running is followed only through `start` (Companion.guideSpeak), which follows it only
    /// when it is bound to the clicked output and still current, and otherwise starts a request
    /// on that output: another output's ticket can never answer the click (POST-01). Either way
    /// the note's history record is marked spoken once this playback is heard (FINAL-04).
    func tryItSpeak(_ text:String,automatic:Bool,on confirmed:String?,start:()->Int?)->SharedStart? {
        guard guidePlaybackAllowed(automatic:automatic) else {return nil}
        if automatic {return speakShared(text,record:nil,from:.tryIt,start:start)}
        guard let confirmed, output()?.uid == confirmed else {return nil}
        pruneNotes()
        guard let i = noteIndex(text,for:.tryIt) else {
            // Not the note it was any more (gone, another Skydive): it plays, shared with nothing.
            guard let ticket = start() else {return nil}
            return SharedStart(ticket:ticket,heard:current?.id == ticket && currentHeard)
        }
        return play(notes[i].id,start:start)
    }
    // Starts the note's playback. start() may have followed a request already playing the
    // same answer (Companion.speak): the note's record joins it and shares its heard state.
    private func play(_ id:Int,start:()->Int?)->SharedStart? {
        guard let ticket = start() else {return nil}
        let heard = current?.id == ticket && currentHeard
        // start() can end notes (a route change stops monitoring): find this one again.
        if let i = notes.firstIndex(where: {$0.id == id}) {
            notes[i].ticket = ticket
            notes[i].heard = heard
            notes[i].ended = false
            if let record = notes[i].record {attach(record,to:ticket,heard:heard)}
        }
        return SharedStart(ticket:ticket,heard:heard)
    }
    // History's record for a playback another request started: spoken now if it was heard,
    // otherwise when it is; nothing if it ended unheard.
    private func attach(_ record:UUID,to ticket:Int,heard:Bool) {
        if heard {archive.markSpoken(record);return}
        guard current?.id == ticket else {return}
        spokenTargets.insert(record)
        if nowPlaying == nil {nowPlaying = record}
    }
    /// Whether the request playing now carries `record` (nil: any record): its own identity, or one
    /// attached to it afterwards, as when monitoring saves the note Try it is already playing
    /// (spokenTargets, nowPlaying, a shared note's ticket). Read before those are cleared.
    private func playingRecord(_ record:UUID?)->Bool {
        guard let current else {return false}
        func matches(_ uuid:UUID?)->Bool {uuid != nil && (record == nil || uuid == record)}
        return matches(current.uuid) || matches(nowPlaying) || spokenTargets.contains {matches($0)}
            || notes.contains {$0.ticket == current.id && !$0.ended && matches($0.record)}
    }
    func forget(_ uuid:UUID) {
        // The deleted answer stops if it plays (Astra 2), also when it plays through Try it's
        // shared playback, which started without its identity (round 2 verification).
        let playing = playingRecord(uuid)
        skips.forget(uuid)
        spokenTargets.remove(uuid)
        if nowPlaying == uuid {nowPlaying = nil}
        for i in notes.indices where notes[i].record == uuid {notes[i].record = nil}
        // The deleted answer's text leaves Recent answers and open menus too. The dedupe digests
        // stay, so it is not spoken again as new.
        let times = Set(recent.filter {$0.value == uuid}.keys)
        recent = recent.filter {$0.value != uuid}
        if !times.isEmpty || playing {host.forgotten(times,playing)}
    }
    // The History window's model. Replay goes through host.replay only while the
    // voice can start (voice files and the signed worker, VoiceReadiness), so a
    // missing voice shows its notice instead of failing. Works without Skydive.
    func makeHistoryModel(voiceCheck:@escaping ()->Bool = {VoiceReadiness.ready()})->HistoryModel {
        let model = HistoryModel(settings:settings,archive:archive)
        model.replay = { [weak self] entry in self?.replay(entry)}
        model.forget = { [weak self] uuid in self?.forget(uuid)}
        model.voiceCheck = voiceCheck
        model.failedCheck = { [weak self] in self?.archive.failed ?? false}
        return model
    }
    // Locked or asleep: nothing plays until the Mac is back.
    func replay(_ entry:HistoryEntry) {
        guard !suspended else {return}
        host.replay(entry.text,entry.uuid)
    }
    func prune() {
        guard let cutoff = settings.cutoff(now()), archive.fileExists else {return}
        archive.prune(before:cutoff)
    }
    func clearHistory() {
        // A History answer that plays stops (Astra 2), Try it's shared playback of one included.
        let playing = playingRecord(nil)
        skips.forgetAll()
        spokenTargets = []
        nowPlaying = nil
        endNotes()
        recent.removeAll()
        archive.clearAll()
        // Every Recent answer goes from the menu too.
        host.forgotten(nil,playing)
    }

    // MARK: Skipped answers (LastNote, Opus F1, F3)

    /// The answer automatic replies held because the output waited for an OK: its time in Recent
    /// answers and when it was held (clock()). It plays after the OK if it is under `heldFor`
    /// seconds old (Opus F3).
    private var held:(recent:Double,at:Double)?
    static let heldFor = 30.0
    private var nextPill = 0
    /// Monitoring did not speak an answer it read. `record` is its History entry, `recent` its time
    /// in Recent answers (for Replay). Notes the reason and shows it on the pill.
    func skipped(_ reason:SkipReason,record:UUID? = nil,recent:Double? = nil) {
        let warn = skips.skipped(reason,record:record)
        if reason == .heldForOutput, let recent {held = (recent,clock())}
        let message:String
        var action:PillNote.Action? = recent.map {.replay($0)}
        switch reason {
        case .unmarked:
            // One note at a time says nothing; the second in a row in this session does, once.
            guard warn else {return}
            message = "Skydive isn’t marking its answers. A ChatGPT update may have reset its custom instructions."
            action = .copyInstruction
        case .heldForOutput:
            guard let waiting = prompt ?? output() else {return}
            message = "An answer is waiting for your OK to play on \(waiting.name). \(waiting.promptDetail)"
            action = .speak(uid:waiting.uid,name:waiting.name)
        case .late: message = "That answer was ready too late to play by itself."
        case .call: message = "That answer wasn’t spoken during your call."
        case .echo:
            message = "Automatic replies paused for a minute. Several answers in a row can mean Skydive hears its own voice."
            action = .resume
        case .baseline: message = "That answer was already on screen when monitoring started."
        case .filtered:
            message = "Skipped an answer that looked like a code, password or link."
            action = nil
        }
        nextPill &+= 1
        host.note(PillNote(id:nextPill,message:message,action:action))
    }
    /// What monitoring's read showed besides the answer it may speak: unparsed notes the gate
    /// confirmed for the first time (an unmarked answer, a refused marked one), and answers it
    /// accepted only into the silent baseline. `automatic`: automatic replies are on now.
    func noteRead(_ gate:ReplyGate,record:UUID?,automatic:Bool) {
        for kind in gate.skipped {skipped(kind)}
        if !gate.accepted.isEmpty {skips.marked()}
        if gate.silenced && automatic {skipped(.baseline,record:record,recent:gate.recent.first?.1)}
    }
    /// A marked answer found while automatic replies are off by choice.
    func answerFound() {skips.found()}

    // MARK: Status wording

    func annotate(_ state:inout ServiceState) {
        guard state.failure == nil else {return}
        if let micBlocker, state.mode != .off {
            state.micApp = micBlocker
            state.micAlways = !micBlockerBundle.isEmpty
            state.micBundle = micBlockerBundle
        }
        if let prompt, state.mode == .manual {
            state.askOutput = prompt.name
            state.askOutputUID = prompt.uid
            state.hint = prompt.promptTitle + " " + prompt.promptDetail
        }
        guard settings.autoStart, policy.allowed else {return}
        if (state.mode == .off && process == nil) || isWatching {
            state.waiting = true
            state.hint = "Automatic replies turn on when you open Skydive."
        } else if state.mode == .off && policy.latched(.off) {
            state.hint = "Off for now. It turns on again the next time you open Skydive."
        }
    }
}
