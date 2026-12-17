import AVFoundation
import Foundation
import CoreAudio

func outputDevice() -> AudioDeviceID {
    var id = AudioDeviceID(0)
    var bytes = UInt32(MemoryLayout.size(ofValue:id))
    var address = defaultOutput
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,&bytes,&id) == 0 else {return 0}
    return id
}
var defaultOutput: AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,
                               mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
}

/// The output one request plays on (FINAL-02, VERIFY-01): the device that was the default
/// output when the request started, and that device's stable UID. Every later check compares
/// both, so a device that went away and came back with a reused AudioDeviceID never counts.
struct OutputTarget:Equatable {
    let device:AudioDeviceID
    let uid:String
}

/// How playback reads the system's outputs. A seam so tests can move the default output at
/// any read; the app uses Core Audio.
struct OutputRoute {
    var defaultDevice:()->AudioDeviceID
    var uid:(AudioDeviceID)->String?
    static let coreAudio = OutputRoute(defaultDevice:outputDevice,uid:OutputIdentity.uid)
    /// `device` (a read of the default output) as a request's output, if it can be identified;
    /// with `required`, only if it is the output with that UID (the one a click confirmed).
    func target(_ device:AudioDeviceID,required:String? = nil)->OutputTarget? {
        guard device != 0, let uid = uid(device), required == nil || uid == required else {return nil}
        return OutputTarget(device:device,uid:uid)
    }
    /// The request's output is still the default output, and still the same device.
    func current(_ target:OutputTarget)->Bool {
        defaultDevice() == target.device && uid(target.device) == target.uid
    }
}

/// The engine's output unit as Player binds it (VERIFY-01): kAudioOutputUnitProperty_CurrentDevice
/// on the output node's audio unit. A seam so tests that render offline can play Core Audio's part.
struct OutputUnit {
    /// The device the engine's output renders to now, 0 if it cannot be read.
    var device:(AVAudioEngine)->AudioDeviceID
    /// Points the engine's output at `device`. False if Core Audio refused.
    var bind:(AVAudioEngine,AudioDeviceID)->Bool
    static let hardware = OutputUnit(device:{ engine in
        guard let unit = engine.outputNode.audioUnit else {return 0}
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&device,&size) == noErr else {return 0}
        return device
    },bind:{ engine,device in
        guard let unit = engine.outputNode.audioUnit else {return false}
        var device = device
        return AudioUnitSetProperty(unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,
                                    &device,UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
    })
}

protocol VoiceBackend: AnyObject {
    var loaded: Bool {get}
    func load() throws
    func synthesize(_ text: String) throws -> [Float]
    func close()
}
extension Kokoro: VoiceBackend {}
protocol PCMPlayer: AnyObject {
    var rate: Float {get set}
    var position: Int {get}
    var count: Int {get}
    /// The output the current request may sound on (Speech sets it per request; VERIFY-01).
    var output: OutputTarget? {get set}
    func pause(_ value:Bool)
    func seek(_ seconds:Int) throws
    func stop()
    /// `finished` runs once the last buffer played back to its end, or a seek went past the end.
    /// Its argument says whether the output verifiably rendered this request (`rendered`, read
    /// before the player stops): a seek past the end of audio never rendered is not hearing it.
    func enqueue(_ samples:[Float], last:Bool, finished:@escaping (_ rendered:Bool)->Void) throws
    /// The output has rendered some of this request's audio (not only scheduled it). Approval
    /// of an output and "heard" wait for this (Astra 3).
    var rendered: Bool {get}
}
extension PCMPlayer {
    var rendered: Bool {count > 0}
}

// Keep just the current reply. Rescheduling samples never calls Kokoro or Skydive.
//
// Bound to one output per request (VERIFY-01). AVAudioEngine's output follows the system default
// output, so a default that changed after the request's last check and before the engine started
// could take the first buffer to an output nobody confirmed. Before the engine starts for a
// request, its output unit is bound to the request's device (kAudioOutputUnitProperty_CurrentDevice),
// which must still be the default output with the request's UID; every buffer after that is
// scheduled only while the unit is still on that device with that UID. Anything else throws
// before a buffer is scheduled, and Speech ends the request ("Check your audio output").
final class Player: PCMPlayer {
    private var engine = AVAudioEngine()
    private var node = AVAudioPlayerNode()
    private var pitch = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(standardFormatWithSampleRate:24000,channels:1)!
    private var serial = 0
    private var audio = [Float]()
    private var completion: ((Bool) -> Void)?
    private var offset = 0
    private var paused = false
    private var frozen = 0
    private var speed:Float = 1
    private var configuration:NSObjectProtocol?
    /// The engine's output unit; nil while rendering offline without a stand-in (no device).
    private var unit:OutputUnit?
    private let hardware:Bool
    private let route:OutputRoute
    /// Bound for the current request: the unit was pointed at `output` before the engine started.
    private var bound = false
    /// The engine saw a configuration change (a format, Bluetooth profile, sleep or sample-rate
    /// change): its graph may sit on the old hardware format even on the same device, so the next
    /// request rebuilds it (Neon audio 1).
    private(set) var stale = false
    var output:OutputTarget? {didSet {if output != oldValue {bound = false}}}
    /// The engine stopped by itself (a route, format or Bluetooth profile change):
    /// whatever was playing is gone. Speech ends the request instead of waiting.
    var interrupted:()->Void = {}
    var count:Int {audio.count}
    var rate:Float {
        get {speed}
        set {speed = max(0.75,min(3,newValue));pitch.rate = speed}
    }
    /// The bound output rendered samples of this request: the player node's own clock moved
    /// past its start, which only happens while the device pulls audio from it.
    /// Sticky for the request: a paused or re-seeked node no longer reports what it played.
    var rendered:Bool {
#if TESTING
        if manual && !verifiesRender {return count > 0}
#endif
        return renderSeen || renderingNow
    }
    /// Render progress already seen for this request, kept across pause and seek.
    private var renderSeen = false
    /// A render time the player's clock can be read from. Only a valid sample time is: a render
    /// time with only a host time (or neither clock) can make playerTime throw or misread.
    static func readable(_ time:AVAudioTime?)->Bool {time?.isSampleTimeValid == true}
    private var renderingNow:Bool {
        guard count > 0, let time = node.lastRenderTime, Self.readable(time),
              let played = node.playerTime(forNodeTime:time) else {return false}
        return played.sampleTime > 0
    }
    /// Before the node pauses or restarts (its player time then reads nil or starts over).
    private func keepRender() {if renderingNow {renderSeen = true}}
    var position:Int {
        if paused {return frozen}
        // Read as renderingNow reads it: only a render time with a valid sample time.
        guard let time = node.lastRenderTime, Self.readable(time),
              let played = node.playerTime(forNodeTime:time) else {return offset}
        return min(count,offset + max(0,Int(played.sampleTime)))
    }
    /// `unit` and `route` are Core Audio's unless a test plays its part.
    init(unit:OutputUnit? = nil,route:OutputRoute = .coreAudio) {
        self.unit = unit ?? .hardware
        hardware = unit == nil
        self.route = route
        wire()
    }
    deinit {if let configuration {NotificationCenter.default.removeObserver(configuration)}}
    private func wire() {
        pitch.rate = speed
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node,to:pitch,format:format)
        engine.connect(pitch,to:engine.mainMixerNode,format:format)
#if TESTING
        if manual {try? engine.enableManualRenderingMode(.offline,format:format,maximumFrameCount:1024)}
#endif
        if let configuration {NotificationCenter.default.removeObserver(configuration)}
        let current = engine
        configuration = NotificationCenter.default.addObserver(forName:.AVAudioEngineConfigurationChange,object:current,queue:nil) { [weak self, weak current] _ in
            DispatchQueue.main.async {
                // A replaced engine's late notice says nothing about the one playing now.
                guard let self, let current, self.engine === current else {return}
                self.configurationChanged()
            }
        }
    }
    /// A new engine, whose output starts on the system default output.
    private func rebuild() {
        stale = false
        engine.stop()
        engine = AVAudioEngine()
        node = AVAudioPlayerNode()
        pitch = AVAudioUnitTimePitch()
        wire()
    }
    func configurationChanged() {
        stale = true
        // No completion callback arrives after this, so a request would hang as playing.
        guard count > 0 else {engine.reset();return}
        stop()
        interrupted()
    }
    func stop() {
        serial &+= 1
        node.stop()
        engine.stop()
        engine.reset()
        audio = []
        completion = nil
        paused = false
        renderSeen = false
        offset = 0
        frozen = 0
        // The next request names its own output.
        output = nil
    }
    /// Proves where the next buffer will sound, before it is scheduled (VERIFY-01). Throws, and
    /// nothing is scheduled, unless the engine's output unit is on the request's device and that
    /// device still has the request's UID. Before the engine's first start for a request the unit
    /// is bound to that device, which must also still be the default output: a default that moved
    /// since the request's last check fails closed instead of taking the first buffer with it.
    private func prove() throws {
        guard let unit else {return} // offline rendering reaches no device
        guard let output else {throw VoiceIssue.failed}
        if !bound {
            // Never re-pointed while it plays.
            guard !engine.isRunning else {throw VoiceIssue.failed}
            // A fresh engine starts on the default output. One left on another device (an earlier
            // request there) is replaced, not re-pointed: Core Audio answers a new device with a
            // configuration change that stops the engine a moment after it starts.
            if stale || unit.device(engine) != output.device {rebuild()}
            guard unit.device(engine) == output.device, route.defaultDevice() == output.device,
                  unit.bind(engine,output.device) else {throw VoiceIssue.failed}
            bound = true
        }
        guard unit.device(engine) == output.device, route.uid(output.device) == output.uid else {throw VoiceIssue.failed}
    }
    func pause(_ value:Bool) {
        guard value != paused else {return}
        if value {frozen = position; keepRender(); node.pause()}
        paused = value
        if !value && count > 0 {node.play()}
    }
    func seek(_ seconds:Int) throws {
        guard count > 0 else {return}
        let target = max(0,position + Int(Double(seconds) * 24000 * Double(rate)))
        keepRender()
        if target >= count, let done = completion {
            // Skipping to the end is not playing to it: only render progress already verified
            // counts as heard (Astra, round 2 verification).
            let heard = rendered
            stop()
            done(heard)
            return
        }
        // Before the tail is ready, keep a small lead-in at the buffered edge.
        let start = min(target, max(0,count-240))
        serial &+= 1
        node.stop()
        engine.reset()
        offset = start
        frozen = start
        try schedule(from:start)
    }
    func enqueue(_ samples:[Float], last:Bool, finished:@escaping (Bool)->Void) throws {
        guard !samples.isEmpty else {throw VoiceIssue.failed}
        let start = count
        audio.append(contentsOf:samples)
        if last {completion = finished}
        try schedule(from:start)
    }
    private func schedule(from start:Int) throws {
        try prove()
        let length = count-start
        guard let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(length)),
              let dest = buffer.floatChannelData?[0] else {throw VoiceIssue.failed}
        buffer.frameLength = buffer.frameCapacity
        audio.withUnsafeBufferPointer {dest.update(from:$0.baseAddress!.advanced(by:start),count:length)}
        if !engine.isRunning {try engine.start()}
#if TESTING
        scheduledOn.append(unit.map {$0.device(engine)} ?? 0)
#endif
        let ticket = serial
        let last = completion != nil
        node.scheduleBuffer(buffer,completionCallbackType:.dataPlayedBack) { [weak self] _ in
            guard last else {return}
            DispatchQueue.main.async {
                guard let self, self.serial == ticket, let done = self.completion else {return}
                let heard = self.rendered
                self.stop()
                done(heard)
            }
        }
        if !paused && !node.isPlaying {node.play()}
    }
#if TESTING
    /// Renders offline from now on, rebuilt engines included. Offline rendering reaches no device,
    /// so there is nothing to bind, unless a test passed a stand-in for Core Audio's unit.
    private var manual = false
    /// Offline rendering counts as heard at once unless a test asks for real render progress.
    var verifiesRender = false
    /// The device the engine's output was on when each buffer was scheduled (0 offline).
    private(set) var scheduledOn:[AudioDeviceID] = []
    func offline() throws {
        try engine.enableManualRenderingMode(.offline,format:format,maximumFrameCount:1024)
        manual = true
        if hardware {unit = nil}
    }
    /// What AVAudioEngine posts when the hardware changes under it.
    func simulateConfigurationChange() {
        NotificationCenter.default.post(name:.AVAudioEngineConfigurationChange,object:engine)
    }
    func render(_ blocks:Int) throws -> Float {
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:1024)!
        var peak:Float = 0
        for _ in 0..<blocks {
            guard try engine.renderOffline(1024,to:buffer) == .success else {throw VoiceIssue.failed}
            for i in 0..<Int(buffer.frameLength) {peak = max(peak,abs(buffer.floatChannelData![0][i]))}
        }
        return peak
    }
#endif
}

/// The first sentence alone (fast first audio), then the rest, with no piece longer
/// than the worker takes in one request (180 characters, split at a space).
func segments(_ text:String) -> [String] {
    let text = text.split(whereSeparator:\.isWhitespace).joined(separator:" ")
    // A piece with no letter or digit ("...", ")") gives Kokoro nothing to say and ended the whole
    // reply mid-sentence: it joins the piece before it while that stays within the worker's 180
    // characters, or is dropped (Neon audio 2).
    var pieces:[String] = []
    for piece in firstSentence(text).flatMap({fit($0,limit:180)}) {
        if piece.rangeOfCharacter(from:.alphanumerics) != nil {pieces.append(piece)}
        else if let last = pieces.last, last.count + 1 + piece.count <= 180 {pieces[pieces.count-1] = last + " " + piece}
    }
    return pieces
}
private func fit(_ text:String,limit:Int) -> [String] {
    var rest = Substring(text), pieces:[String] = []
    while rest.count > limit {
        let window = rest.prefix(limit + 1)
        let cut = window.lastIndex(of:" ") ?? rest.index(rest.startIndex,offsetBy:limit)
        pieces.append(String(rest[..<cut]).trimmingCharacters(in:.whitespaces))
        rest = rest[cut...].drop {$0 == " "}
    }
    if !rest.isEmpty {pieces.append(String(rest))}
    return pieces.filter {!$0.isEmpty}
}
private func firstSentence(_ text:String) -> [String] {
    // Preserve short lead-ins and titles with the sentence they introduce.
    let words = text.split(separator:" ")
    let titles:Set<String> = ["mr.","mrs.","ms.","dr.","prof.","st.","jr.","sr.","vs.","no.","fig.","e.g.","i.e.","approx.","inc.","mt."]
    for (i,word) in words.dropLast().enumerated() {
        guard let mark = word.last, ".!?".contains(mark),
              words[i+1].first?.isUppercase == true else {continue}
        let prefix = text[..<word.endIndex]
        guard prefix.count >= 6 else {continue}
        if mark == "." && (titles.contains(word.lowercased()) || word.count <= 2 ||
            word.dropLast().contains(".")) {continue}
        return [String(prefix),String(text[words[i+1].startIndex...])]
    }
    return [text]
}

// The worker checks this before synthesizing the throwaway warm-up sample.
// All other decisions and the pending reply are owned by the main queue.
private final class Warmup {
    private let lock = NSLock()
    private var requested = false
    func request() {lock.withLock {requested = true}}
    var needsSample:Bool {lock.withLock {!requested}}
}

/// One request to speak. Its id is the playback ticket: every event names the request
/// it belongs to, so an event for an earlier request can never land on a later one.
struct Utterance:Equatable {
    let id:Int
    let text:String
    let uuid:UUID?
    let automatic:Bool
}
enum PlaybackEvent:Equatable {
    /// Accepted. Any earlier request has already reported .ended.
    case queued(Utterance)
    /// Its audio actually started: buffered and not paused. Once per request.
    case audible(Utterance)
    /// Finished, stopped, replaced or failed. `audible` says whether it was ever heard.
    case ended(Utterance,audible:Bool)
}

// Main queue owns the current worker and playback. Each worker has a serial queue.
// An interrupted child is signalled immediately and cannot block its replacement.
final class Speech {
    private var io = DispatchQueue(label:"local.voice.kokoro",qos:.userInitiated)
    private let player: PCMPlayer
    private let makeWorker: () -> VoiceBackend
    /// How requests' outputs are read (Core Audio in the app).
    let route:OutputRoute
    init(player:PCMPlayer = Player(),makeWorker:@escaping () -> VoiceBackend = {Kokoro()},route:OutputRoute = .coreAudio) {
        self.player = player
        self.makeWorker = makeWorker
        self.route = route
        // The output changed under the request: it ends, and the status says why (Neon audio 1).
        (player as? Player)?.interrupted = { [weak self] in
            guard let self else {return}
            self.stop()
            self.status = Self.outputChanged
            self.changed()
        }
    }
    /// The output the current request is bound to (VERIFY-01), nil when none is playing.
    private(set) var output:OutputTarget?
    /// The ticket of the request playing this same note now, or nil. Two observers read one
    /// note through their own OCR, so it is compared by note identity, as ReplyGate does
    /// (VERIFY-02); the playing request keeps its own text.
    func ticket(playing text:String)->Int? {
        guard playing, let answer, sameNote(answer,text) else {return nil}
        return utterance?.id
    }
    private var engine: VoiceBackend?
    private var busy = false
    private var warming:Warmup?
    var hasWorker:Bool {engine != nil}
    var inUse:Bool {playing || busy}
    private var job = 0
    private(set) var playing = false
    private(set) var status = "Voice idle"
    static let outputChanged = "Audio output changed. Replay to listen"
    var onFailure: () -> Void = {}
    var changed: () -> Void = {}
    /// Per-request playback events, delivered on the main queue in order.
    var events: (PlaybackEvent) -> Void = {_ in}
    private(set) var utterance:Utterance?
    /// True once the current request was heard (see PlaybackEvent.audible).
    private(set) var audible = false
    private var nextID = 0

    private(set) var answer:String?
    private(set) var paused = false
    private var validPlayback: ((Bool)->Bool)?
    private var started = 0.0
    var rate:Float {
        get {player.rate}
        set {player.rate = newValue}
    }
    var progress:Double {player.count > 0 && !busy ? Double(player.position)/Double(player.count) : 0}
    var buffered:Bool {player.count > 0}
    func expire(at time:Double) {
        guard playing else {return}
        if time - started >= 600 {stop();return}
        guard !buffered,validPlayback?(true) != true else {return}
        // If only the automatic deadline expired, discard the pending words.
        // Finish loading the model for Replay without queuing any playback.
        if warming != nil && validPlayback?(false) == true {
            player.stop()
            endPlayback()
            status = "Warming up Kokoro"
            changed()
        } else {stop()}
    }
    func togglePause() {
        guard playing else {return}
        guard validPlayback?(false) == true else {stop();return}
        paused.toggle()
        player.pause(paused)
        // A request paused before its first audio is heard only when it resumes.
        if !paused && buffered {confirmAudible(job)}
        status = paused ? "Paused" : (buffered ? "Speaking" : "Preparing reply")
        changed()
    }
    func skip(_ seconds:Int) {
        guard playing, buffered else {return}
        guard validPlayback?(false) == true else {stop();return}
        do {try player.seek(seconds);changed()} catch {stop()}
    }
    private func endPlayback() {
        let ended = utterance, heard = audible
        answer = nil
        output = nil
        validPlayback = nil
        playing = false
        paused = false
        started = 0
        utterance = nil
        audible = false
        if let ended {events(.ended(ended,audible:heard))}
    }
    /// Heard only once the output really rendered some of it (Astra 3): checked now and then every
    /// 50 ms for up to 3 s while this request plays unpaused. A device that never pulls audio
    /// (gone, stuck, interrupted before the first sample) leaves it unheard.
    private func confirmAudible(_ ticket:Int,tries:Int = 60) {
        guard job == ticket, playing, !paused, !audible else {return}
        if player.rendered {markAudible();return}
        guard tries > 0 else {return}
        DispatchQueue.main.asyncAfter(deadline:.now()+0.05) { [weak self] in self?.confirmAudible(ticket,tries:tries-1) }
    }
    private func markAudible() {
        guard let utterance, !audible else {return}
        audible = true
        events(.audible(utterance))
    }

    func stop(unload: Bool = false) {
        job &+= 1
        warming?.request()
        warming = nil
        player.stop()
        endPlayback()
        if busy || unload {
            engine?.close()
            engine = nil
            status = "Voice idle"
        } else if engine != nil {status = "Kokoro ready"}
        busy = false
        changed()
    }

    func warm() {
        guard engine == nil else {return}
        job &+= 1
        let ticket = job
        let worker = makeWorker()
        engine = worker
        let task = Warmup()
        warming = task
        busy = true
        status = "Warming up Kokoro"
        changed()
        io = DispatchQueue(label:"local.voice.kokoro",qos:.userInitiated)
        io.async { [weak self] in
            let failure:VoiceIssue?
            do {
                if !worker.loaded {try worker.load()}
                if task.needsSample {_ = try worker.synthesize("Ready.")}
                failure = nil
            } catch {
                worker.close()
                failure = error as? VoiceIssue ?? .failed
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,self.job == ticket,self.warming === task else {return}
                self.warming = nil
                self.busy = false
                if failure != nil {self.engine = nil}
                if let answer = self.answer,let valid = self.validPlayback {
                    guard valid(true) else {self.stop();return}
                    // If warming failed, retry this real request once on a new worker.
                    self.synthesize(answer,valid:valid)
                } else if let failure {
                    self.status = failure.rawValue
                    self.onFailure()
                } else {self.status = "Kokoro ready"}
                self.changed()
            }
        }
    }

    /// Starts a request and returns its ticket. A request already playing ends first
    /// (its .ended arrives before this one's .queued). `output` is the output the request is
    /// bound to (VERIFY-01): every check while it plays (each chunk, pause, skip, expiry) also
    /// requires that device to still be the default output with the same UID, and the player
    /// renders to that device only. The app always names one; nil only for test players.
    @discardableResult
    func start(_ answer:String,uuid:UUID? = nil,automatic:Bool = false,on output:OutputTarget? = nil,valid:@escaping (Bool)->Bool)->Int {
        if warming != nil && playing {
            // Still loading the voice for an earlier request (nothing synthesized yet):
            // that request ends, the new one takes its place, and the load carries on.
            // Stopping here would throw away a load that can take seconds the first time.
            player.stop()
            endPlayback()
        } else if playing || (busy && warming == nil) {stop()}
        nextID &+= 1
        let request = Utterance(id:nextID,text:answer,uuid:uuid,automatic:automatic)
        let route = self.route
        let checked:(Bool)->Bool = output.map { target in { first in valid(first) && route.current(target) } } ?? valid
        playing = true
        self.answer = answer
        self.output = output
        player.output = output
        utterance = request
        audible = false
        started = now()
        validPlayback = checked
        status = "Preparing reply"
        events(.queued(request))
        if let warming {warming.request()}
        else {synthesize(answer,valid:checked)}
        changed()
        return request.id
    }
    /// No output could be identified for a request (VERIFY-01): nothing starts, and the status
    /// says so, as when the player refuses an output.
    func refuseOutput() {
        stop()
        status = "Check your audio output"
        changed()
    }

    private func synthesize(_ answer:String,valid:@escaping (Bool)->Bool) {
        job &+= 1
        let ticket = job
        if engine == nil {io = DispatchQueue(label:"local.voice.kokoro",qos:.userInitiated)}
        let worker = engine ?? makeWorker()
        engine = worker
        let chunks = segments(answer)
        // Nothing speakable (blank, or only punctuation): end now instead of hanging as playing
        // until the request expires (Neon audio 2).
        guard !chunks.isEmpty else {
            stop()
            status = "Nothing to read aloud"
            changed()
            return
        }
        busy = true
        io.async { [weak self] in
            do {
                if !worker.loaded {try worker.load()}
                for (i,text) in chunks.enumerated() {
                    let samples = try worker.synthesize(text)
                    let last = i == chunks.count-1
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.job == ticket else {return}
                        if last {self.busy = false}
                        guard valid(i == 0) else {self.stop();return}
                        do {
                            try self.player.enqueue(samples,last:last) { [weak self] rendered in
                                guard let self, self.job == ticket else {return}
                                // Played back (or skipped) to the end: heard only if the output
                                // verifiably rendered some of it (Astra, round 2 verification).
                                if rendered {self.markAudible()}
                                self.endPlayback()
                                self.status = "Kokoro ready"
                                self.changed()
                            }
                            // Scheduled and not paused: heard once the output renders it.
                            if !self.paused {self.confirmAudible(ticket)}
                            self.status = self.paused ? "Paused" : "Speaking"
                            self.changed()
                        } catch {
                            self.stop()
                            self.status = "Check your audio output"
                            self.changed()
                        }
                    }
                }
            } catch {
                worker.close()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.job == ticket,self.engine === worker else {return}
                    self.stop(unload:true)
                    self.status = (error as? VoiceIssue)?.rawValue ?? VoiceIssue.failed.rawValue
                    self.onFailure()
                    self.changed()
                }
            }
        }
    }
}
