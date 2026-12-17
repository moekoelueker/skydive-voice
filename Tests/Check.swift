import ScreenCaptureKit
import AppKit
import ImageIO
import Foundation

@main
struct Check {
    static let sample = "Voice reply: The sky is blue. End reply."
    static let answer = "The sky is blue."
    static func fixture(_ labels: [(String,Int,Int)], big:Bool = false, opaque: Bool = false, drawing: Bool = false) -> CGImage {
        let width = big ? 5120 : 1600, height = big ? 2880 : 900
        let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
        if opaque {ctx.setFillColor(CGColor.white);ctx.fill(CGRect(x:0,y:0,width:width,height:height))}
        if drawing {
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(9)
            ctx.strokeEllipse(in:CGRect(x:85,y:300,width:200,height:110))
            ctx.move(to:CGPoint(x:850,y:450))
            ctx.addLine(to:CGPoint(x:1050,y:450))
            ctx.addLine(to:CGPoint(x:1010,y:485))
            ctx.move(to:CGPoint(x:1050,y:450))
            ctx.addLine(to:CGPoint(x:1010,y:415))
            ctx.strokePath()
        }
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:26),.foregroundColor:NSColor.black]
        for (text,x,y) in labels {
            let str = text as NSString
            let size = str.size(withAttributes:attrs)
            let box = CGRect(x:x,y:y,width:Int(size.width)+48,height:Int(size.height)+28)
            NSColor.white.setFill()
            NSBezierPath(roundedRect:box,xRadius:20,yRadius:20).fill()
            str.draw(at:NSPoint(x:x+24,y:y+14),withAttributes:attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }
    static func read(_ image:CGImage) throws -> Frame {
        var f = Frame(ids:[1,2])
        try BubbleReader.inspect(image,into:&f)
        return f
    }
    static func test() throws {
        for raw in ["Done","Voice reply: unfinished","Voice reply: Done. End reply.","Voice reply: your password is secret. End reply.", "Voice reply: End reply.", "Voice reply: A End reply. Voice reply: B End reply.", "Voice reply: "+String(repeating:"A",count:181)+" End reply."] {
            precondition(BubbleReader.parse(raw) == nil)
        }
        for invalid in ["[[unfinished]", "one [[answer]]", "[[one]] [[two]]", "[[Done.]]", "[[My password]]", "Voice note: hello"] {
            precondition(BubbleReader.parse(invalid) == nil)
        }
        precondition(BubbleReader.parse("Voice note: The sky is blue. End reply.") == nil)
        let compact = try read(fixture([("[[The sky is blue.]]",608,240)]))
        precondition(compact.replies == [answer])
        let art = try read(fixture([("Download",600,230)],drawing:true))
        let labeled = try read(fixture([(sample,500,600)],drawing:true))
        precondition(art.replies.isEmpty && labeled.replies == [answer],"drawing and marked note")
        let a = try read(fixture([(sample,5,3)]))
        let b = try read(fixture([(sample,4400,2780),("Click here",20,130)],big:true))
        precondition(a.replies == [answer] && b.replies == a.replies && b.regionCount == 2,"location")
        let multi = try read(fixture([("Voice reply: The sky\nis blue. End reply.",540,360)]))
        precondition(multi.replies == [answer],"multiline")
        let pair = try read(fixture([(sample,15,700),("Voice reply: Two plus two is four. End reply.",100,200)]))
        precondition(pair.replies.count == 2,"pair")
        let split = try read(fixture([("Voice reply: First",100,120),("Second. End reply.",100,450)]))
        precondition(split.replies.isEmpty)
        do { _ = try read(fixture([],opaque:true));fatalError("opaque") } catch CaptureIssue.opaque {}
        var g = ReplyGate()
        let blank = Frame(ids:a.ids), label = try read(fixture([("Click here",140,600)]))
        precondition(g.read(blank,at:0) == nil)
        precondition(g.read(a,at:0.1) == nil && g.read(b,at:0.4) == answer)
        _ = g.read(blank,at:0.6)
        precondition(g.read(b,at:0.9) == nil && g.read(b,at:1.1) == nil)
        _ = g.read(pair,at:1.2)
        precondition(g.read(pair,at:1.4) == "Two plus two is four.")
        _ = g.read(label,at:1.5)
        _ = g.read(label,at:2.8)
        _ = g.read(a,at:3)
        precondition(g.read(a,at:3.2) == answer)
        g.reset(clear:true)
        _ = g.read(a,at:4)
        precondition(g.read(a,at:4.2) == nil && g.recent.count == 1)
        g.expire(at:605)
        precondition(g.recent.isEmpty)
        g.reset(clear:true)
        _ = g.read(blank,at:6)
        _ = g.read(pair,at:6.3)
        precondition(g.read(pair,at:6.5) == nil)
        g.reset(clear:true)
        _ = g.read(blank,at:10)
        _ = g.read(a,at:10.2)
        precondition(g.read(a,at:10.4) == answer)
        var degraded = Frame(ids:a.ids)
        degraded.unmarkedWidths = a.sizes[answer]!
        for i in 1...8 { _ = g.read(degraded,at:10.4+Double(i)*0.25) }
        _ = g.read(a,at:12.6)
        precondition(g.read(a,at:12.8) == nil)
        g.clearHistory()
        for i in 1...4 {precondition(g.read(a,at:13+Double(i)*0.3) == nil)}
        precondition(g.recent.isEmpty)
        _ = g.read(pair,at:14.5)
        precondition(g.read(pair,at:14.7) == "Two plus two is four.")
        for i in 1...601 {precondition(g.read(pair,at:14.7+Double(i)) == nil)}
        precondition(g.recent.isEmpty)
        g.reset(clear:true)
        _ = g.read(blank,at:0)
        for i in 1...6 {
            let f = Frame(ids:a.ids,replies:["Answer \(i)"],occupied:true)
            _ = g.read(f,at:Double(i))
            _ = g.read(f,at:Double(i)+0.2)
        }
        precondition(g.recent.count == 5 && g.recent.last?.0 == "Answer 2")
        g.reset(clear:true)
        _ = g.read(blank,at:0)
        let word = Frame(ids:[1],replies:["It's blue."])
        let variant = Frame(ids:[2],replies:["It’s blue!"])
        _ = g.read(word,at:0.1)
        precondition(g.read(word,at:0.3) != nil)
        g.overlayGone(at:0.5)
        precondition(g.read(variant,at:0.7) == nil && g.read(variant,at:0.9) == nil)
        for t in 1...4 {g.overlayGone(at:Double(t))}
        _ = g.read(b,at:4.3)
        precondition(g.read(b,at:4.5) == answer)
        g.reset(clear:true)
        let onSecond = Frame(ids:[1,2],replies:["A"],origins:["A":[2]])
        let onFirst = Frame(ids:[1,2],replies:["B"],origins:["B":[1]])
        _ = g.read(blank,at:0)
        _ = g.read(onSecond,at:0.1)
        precondition(g.read(onSecond,at:0.3) == "A")
        for n in 1...6 {_ = g.read(Frame(ids:[1]),at:0.3+Double(n)*0.4)}
        precondition(g.read(onSecond,at:3) == nil && g.read(onSecond,at:3.2) == nil)
        _ = g.read(onFirst,at:3.4)
        precondition(g.read(onFirst,at:3.6) == "B" && g.read(onFirst,at:3.8) == nil)
        _ = g.read(blank,at:4)
        _ = g.read(blank,at:5.4)
        _ = g.read(onSecond,at:5.6)
        precondition(g.read(onSecond,at:5.8) == "A")
        print("PASS: partial window loss, original suppressed, follow-up spoken, full clear rearmed")
        var cache = CropCache(), scratch = Frame()
        let crops = try BubbleReader.crops(fixture([(sample,10,120)]),into:&scratch)
        precondition(!cache.maySkip(crops,ids:[1],at:0))
        precondition(!cache.maySkip(crops,ids:[1],at:0.2))
        precondition(cache.maySkip(crops,ids:[1],at:0.4))
        precondition(cache.maySkip(crops,ids:[1],at:2.19))
        precondition(!cache.maySkip(crops,ids:[1],at:2.21))
        precondition(!cache.maySkip(crops,ids:[2],at:2.4))
        precondition(CaptureIssue.permissionLost(NSError(domain:SCStreamErrorDomain,code:-3801)))
        precondition(!CaptureIssue.permissionLost(NSError(domain:"other",code:-3801)))
        try performanceTests()
        try playbackTests()
        try engineTests()
        try transportTests()
        try releaseTests()

        var c = Controls(); c.enabled = true; c.automatic = true
        let ticket = c.epoch
        c.stop()
        precondition(!c.valid(ticket,since:0,at:1))
        precondition(!c.valid(c.epoch,since:0,at:4.2))
        for i in 1...3 {precondition(c.allowAuto(at:Double(i)))}
        // Opus F4: the echo guard pauses for a minute, automatic replies stay on.
        precondition(!c.allowAuto(at:4) && c.automatic && c.echoPaused(at:4) && c.canStart(at:4))
        precondition(!c.allowAuto(at:30) && !c.allowAuto(at:63.9,headphones:true))
        precondition(c.allowAuto(at:64.1) && !c.echoPaused(at:64.1),"back by itself after a minute")
        for i in 1...2 {precondition(c.allowAuto(at:64.1+Double(i)))}
        precondition(!c.allowAuto(at:67))
        c.resumeEcho()
        precondition(c.allowAuto(at:68) && c.allowAuto(at:69) && c.allowAuto(at:70),"Resume: counting starts over")
        for i in 1...10 {precondition(c.allowAuto(at:70+Double(i)/10,headphones:true),"known headphones are exempt")}
        for i in 1...3 {c.failed(at:Double(i))}
        precondition(!c.canStart(at:5))
        c.automatic = true
        c.routeChange()
        precondition(!c.automatic)
        c.disable()
        precondition(!c.enabled)
        precondition(!Identity.matches(getpid()) && !WorkerIdentity.valid(pid:getpid(),team:"9RM56HB5B4"))
        precondition(!VoiceFiles.installed(at:URL(fileURLWithPath:"/nonexistent")))
        precondition(segments("It is blue. Is that clear?").count == 2)
        print("PASS: Vision, 5K, movement, labels, separated and wrapped notes, malformed and stale input, state, identity and controls")
    }
    static func bench() throws {
        try workerHomeRedirectCheck()
        // A first load with no Core ML cache compiles the model for this Mac once.
        let caches = VoiceFiles.workerHome(verifiedBenchModels()).appendingPathComponent("Library/Caches")
        let compiled = FileManager.default.fileExists(atPath:caches.path)
        var cold = [Double]()
        for trial in 0..<6 {
            let worker = testKokoro()
            let start = now()
            try worker.load()
            _ = try worker.synthesize(segments(answer)[0])
            if trial == 0 {print("First load after install (\(compiled ? "Core ML cache present" : "empty Core ML cache")) ms",Int((now()-start)*1000))}
            else {cold.append(now()-start)}
            worker.close()
        }
        report("Fresh worker after unload, through first PCM",cold)
        let k = testKokoro()
        defer {k.close()}
        var t = now()
        try k.load()
        print("Load ms",Int((now()-t)*1000))
        t = now()
        _ = try k.synthesize(answer)
        print("First synthesis ms",Int((now()-t)*1000))
        var times = [Double]()
        for idle in [false,true] {
            var trials = [Double](), vision = [Double]()
            let count = CommandLine.arguments.contains("--extended") ? 45 : 15
            for index in 0..<count {
                try autoreleasepool {
                    let n = index % 15
                    let image = fixture([(sample,100+n*37,70+n*39)])
                    var g = ReplyGate()
                    _ = g.read(Frame(ids:[1,2]),at:now())
                    let start = now()
                    Thread.sleep(forTimeInterval:(idle ? ScanCadence.idle : ScanCadence.active)*Double((n*7)%15)/14)
                    let scan = now()
                    let first = try read(image)
                    _ = g.read(first,at:now())
                    let interval = ScanCadence.interval(candidate:g.needsConfirmation,regions:first.regionCount,unchanged:first.unchanged)
                    Thread.sleep(forTimeInterval:ScanCadence.delay(interval,elapsed:now()-scan))
                    let scan2 = now()
                    let second = try read(image)
                    guard let text = g.read(second,at:now()), text == answer else {
                        print("Miss at trial",index,"idle",idle,"expected first/second",first.replies == [answer],second.replies == [answer],"scan gap ms",Int((scan2-scan)*1000),"elapsed ms",Int((now()-start)*1000))
                        return
                    }
                    vision.append(now()-scan2)
                    let synth = now()
                    _ = try k.synthesize(segments(text)[0])
                    times.append(now()-synth)
                    trials.append(now()-start)
                }
            }
            print("Correct two-read replies",trials.count,"of",count)
            guard !trials.isEmpty else {throw VoiceIssue.failed}
            report(idle ? "idle fixture to PCM" : "active fixture to PCM",trials)
            report("Vision + segmentation",vision)
        }
        report("Warm synthesis",times)
        guard times.count == (CommandLine.arguments.contains("--extended") ? 90 : 30) else {throw VoiceIssue.failed}
        print("Warm worker RSS MiB",residentMiB(k.processID))
        let unloading = now()
        let pid = k.processID
        k.close()
        while kill(pid,0) == 0 && now()-unloading < 5 {Thread.sleep(forTimeInterval:0.002)}
        print("Unload to worker exit ms",Int((now()-unloading)*1000))
        let cancel = testKokoro()
        try cancel.load()
        let finished = DispatchSemaphore(value:0)
        DispatchQueue.global().async {
            defer {finished.signal()}
            _ = try? cancel.synthesize(String(repeating:"This sentence takes time. ",count:6))
        }
        Thread.sleep(forTimeInterval:0.01)
        t = now()
        cancel.close()
        precondition(finished.wait(timeout:.now()+1) == .success)
        let replacement = testKokoro()
        defer {replacement.close()}
        try replacement.load()
        _ = try replacement.synthesize(answer)
        print("Cancel through replacement PCM ms",Int((now()-t)*1000))
    }
    /// SV-14 / R21: genuinely cold loads. Each trial clones the voice files (APFS clone)
    /// into a new folder with no Core ML cache in its worker home, so the model is compiled
    /// for this Mac again; then times load plus the first sentence's PCM. INS-15: a trial is
    /// timed only after the cache folder is verifiably absent (removed and checked with
    /// lstat); one that is not is rejected and counted, never timed as cold. After the load,
    /// the worker must have built its cache in that fresh home. p95 is reported from at
    /// least 20 timed trials (nearest rank), otherwise the report says why not.
    static func coldLoads(_ count:Int) throws {
        let manager = FileManager.default
        let source = verifiedBenchModels()
        var times:[Double] = []
        var rejected = 0
        for trial in 1...max(1,count) {
            let folder = manager.temporaryDirectory.appendingPathComponent("skydive-voice-cold-\(UUID().uuidString)",isDirectory:true)
            defer {try? manager.removeItem(at:folder)}
            let root = folder.appendingPathComponent("Models",isDirectory:true)
            try manager.createDirectory(at:folder,withIntermediateDirectories:true)
            try manager.copyItem(at:source,to:root)
            let library = VoiceFiles.workerHome(root).appendingPathComponent("Library")
            var info = stat()
            if lstat(library.path,&info) == 0 {
                do {try manager.removeItem(at:library)} catch {print("Cold load \(trial) rejected: could not remove the cache folder (\(error))")}
            }
            guard lstat(library.path,&info) != 0 && errno == ENOENT else {
                rejected += 1
                print("Cold load \(trial) rejected: the worker home still has a Library folder")
                continue
            }
            precondition(VoiceFiles.verifyInstall(at:root),"cloned voice files verify") // the clone has new identities
            let worker = testKokoro(root:root)
            let start = now()
            try worker.load()
            _ = try worker.synthesize(segments(answer)[0])
            let elapsed = now()-start
            worker.close()
            guard manager.fileExists(atPath:library.appendingPathComponent("Caches").path) else {
                rejected += 1
                print("Cold load \(trial) rejected: the worker built no cache in its fresh home")
                continue
            }
            times.append(elapsed)
            print("Cold load \(trial) (fresh folder, verified empty Core ML cache) ms",Int(elapsed*1000))
        }
        guard !times.isEmpty else {print("No cold load could be timed; rejected",rejected);throw VoiceIssue.failed}
        let sorted = times.sorted()
        let p95 = sorted.count >= 20 ? "p95 \(Int(sorted[Int(ceil(Double(sorted.count)*0.95))-1]*1000))"
            : "p95 not reported (needs at least 20 timed trials)"
        print("Cold load through first PCM ms median",Int(sorted[sorted.count/2]*1000),p95,"min",Int(sorted.first!*1000),
              "max",Int(sorted.last!*1000),"n",sorted.count,"rejected",rejected)
    }
    static func report(_ title:String,_ data:[Double]) {
        let sorted = data.sorted()
        print(title,"ms p50",Int(sorted[sorted.count/2]*1000),"p95",Int(sorted[Int(ceil(Double(sorted.count)*0.95))-1]*1000))
    }
    @MainActor static func main() throws {
        // The harness never runs as the app: the app's own preferences domain is never in reach.
        precondition(Bundle.main.bundleIdentifier != "com.zenalabs.SkydiveVoice")
        switch CommandLine.arguments.dropFirst().first ?? "" {
        case "sample":
            let url = URL(fileURLWithPath:CommandLine.arguments[2])
            guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
                  let image = CGImageSourceCreateImageAtIndex(source,0,nil),
                  let crop = image.cropping(to:CGRect(x:549,y:157,width:347,height:43)) else {fatalError("bad fixture")}
            let recognized = try BubbleReader.recognize(crop)
            precondition(BubbleReader.parse(recognized) == answer)
            print("PASS supplied screenshot, sample region only")
        case "snapshots":
            try snapshots()
            try setupSnapshots()
        case "release": try releaseTests()
        case "folders": try folderOrder(Array(CommandLine.arguments.dropFirst(2)))
        case "download": try realDownload(CommandLine.arguments.dropFirst(2).first)
        case "transport": try transportTests()
        case "offline": try offlineKokoro()
        case "bench": try bench()
        case "cold": try coldLoads(Int(CommandLine.arguments.dropFirst(2).first ?? "3") ?? 3)
        case "idle": try idleSample()
        case "integration": try integrationTests()
        case "updates": try updateTests()
        case "round3": try round3Tests()
        case "round4": try round4Tests()
        default:
            try test()
            try alwaysOnTests()
            try historyTests()
            try integrationTests()
            try updateTests()
            try round3Tests()
            try round4Tests()
        }
    }
}
// A deliberately slow backend completes even after cancellation.
private final class FakeVoice: VoiceBackend {
    var loaded = true
    func close() {}
    func load() throws {}
    func synthesize(_ text:String) throws -> [Float] {
        Thread.sleep(forTimeInterval:text == "A" ? 0.35 : 0.045)
        return [text == "A" ? 1 : 2]
    }
}
private final class FakePlayer: PCMPlayer {
    var rate:Float = 1
    var position = 0
    var output:OutputTarget?
    var count:Int {received.count}
    var paused = false
    func pause(_ value:Bool) {paused = value}
    func seek(_ seconds:Int) throws {position += seconds}
    var received: [Float] = []
    var stops = 0
    func stop() {stops += 1}
    func enqueue(_ samples:[Float],last:Bool,finished:@escaping (Bool)->Void) throws { received += samples }
}
// Neon C3, C4, C6: an engine that stops by itself ends the request; no chunk exceeds
// what the worker takes; a second answer during the first warm-up keeps the load.
func engineTests() throws {
    // Chunks: first sentence alone, then pieces of at most 180 characters, words kept.
    let long = (1...8).map {"Sentence number \($0) has a handful of ordinary words in it."}.joined(separator:" ")
    let pieces = segments(long)
    precondition(long.count > 350 && pieces.allSatisfy {$0.count <= 180} && pieces.count >= 3)
    precondition(pieces.joined(separator:" ") == long,"no words lost or changed")
    let run = String(repeating:"word ",count:48).trimmingCharacters(in:.whitespaces)
    precondition(run.count > 180 && segments(run).allSatisfy {$0.count <= 180} && segments(run).joined(separator:" ") == run)
    precondition(segments("First sentence here.\nSecond sentence.") == ["First sentence here.","Second sentence."])
    precondition(segments("It is blue. Is that clear?") == ["It is blue.","Is that clear?"])

    // A second request while the first warm-up still loads replaces the request, not the load.
    final class Gate:@unchecked Sendable {let open = DispatchSemaphore(value:0)}
    final class Slow:VoiceBackend {
        let gate:Gate
        var loaded = false
        var spoken:[String] = []
        init(_ gate:Gate) {self.gate = gate}
        func close() {}
        func load() throws {gate.open.wait();loaded = true}
        func synthesize(_ text:String) throws -> [Float] {spoken.append(text);return [1]}
    }
    let gate = Gate()
    var made:[Slow] = []
    let sink = FakePlayer()
    let voice = Speech(player:sink,makeWorker:{let w = Slow(gate);made.append(w);return w})
    var events:[PlaybackEvent] = []
    voice.events = {events.append($0)}
    voice.warm()
    let one = voice.start("One.") {_ in true}
    let two = voice.start("Two.") {_ in true}
    precondition(events.contains(.ended(Utterance(id:one,text:"One.",uuid:nil,automatic:false),audible:false)),"the first request ends")
    gate.open.signal()
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.3))
    precondition(made.count == 1 && made[0].spoken.last == "Two." && !made[0].spoken.contains("One."),"one load, only the new answer")
    precondition(events.contains(.audible(Utterance(id:two,text:"Two.",uuid:nil,automatic:false))))
    voice.stop(unload:true)

    // The audio engine reconfigures (a Bluetooth profile switch, a format change): the
    // request ends at once instead of hanging as playing. Offline rendering: no sound.
    let player = Player()
    try player.offline()
    let speech = Speech(player:player,makeWorker:{FakeVoice()})
    speech.start("B") {_ in true}
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.2))
    precondition(speech.playing && speech.buffered)
    player.simulateConfigurationChange()
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.1))
    precondition(!speech.playing && !speech.inUse && player.count == 0,"an interrupted engine ends playback")
    print("PASS engine: 180-character chunks, warm-up kept for a replaced request, engine reconfiguration ends playback")
}
func playbackTests() throws {
    let sink = FakePlayer()
    let voice = Speech(player:sink, makeWorker:{FakeVoice()})
    voice.start("A",valid:{_ in true})
    Thread.sleep(forTimeInterval:0.01)
    voice.start("B",valid:{_ in true})
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.25))
    precondition(sink.received == [2])
    var c = Controls()
    for route in [true,false] {
        c.enabled = true
        c.automatic = true
        let epoch = c.epoch
        voice.start("A",valid:{_ in c.valid(epoch,since:0,at:1)})
        if route {c.routeChange()} else {c.disable()}
        RunLoop.current.run(until:Date(timeIntervalSinceNow:0.45))
        precondition(sink.received == [2] && !voice.playing)
    }
    voice.start("A",valid:{_ in true})
    voice.stop()
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.45))
    precondition(sink.received == [2] && sink.stops > 0)
    var allowed = true
    voice.start("B",valid:{_ in allowed})
    voice.togglePause()
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.15))
    precondition(voice.paused && voice.answer == "B" && sink.paused)
    voice.skip(3)
    precondition(sink.position == 3)
    allowed = false
    voice.togglePause()
    precondition(!voice.playing && voice.answer == nil && !voice.paused)
    voice.start("B",valid:{_ in true})
    voice.togglePause()
    voice.expire(at:now()+601)
    precondition(!voice.playing && voice.answer == nil)
    precondition(sink.received == [2,2])
    var flags = [Bool]()
    voice.start("First part. Second part.",valid:{first in flags.append(first);return true})
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.25))
    precondition(flags == [true,false] && sink.received == [2,2,2,2])
    voice.stop(unload:true)
    var calls = 0
    let reloaded = Speech(player:sink,makeWorker:{
        calls += 1
        if calls == 1 {return FailingWarmup()}
        return FakeVoice()
    })
    reloaded.warm()
    reloaded.start("B",valid:{_ in true})
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.3))
    precondition(calls == 2 && sink.received == [2,2,2,2,2])
}
private final class FailingWarmup: VoiceBackend {
    var loaded = false
    func close() {}
    func load() throws {Thread.sleep(forTimeInterval:0.16);throw VoiceIssue.failed}
    func synthesize(_ text:String) throws -> [Float] {throw VoiceIssue.failed}
}

private final class DelayedLoad:VoiceBackend {
    var loaded = false
    var loads = 0
    var closes = 0
    var samples = [String]()
    func load() throws {
        loads += 1
        Thread.sleep(forTimeInterval:0.05)
        loaded = true
    }
    func close() {closes += 1}
    func synthesize(_ text:String) throws -> [Float] {
        samples.append(text)
        return [0.4]
    }
}
func performanceTests() throws {
    for text in ["Voice note: A. End reply.","Voice reply: A. End note.","Voice reply: [[A.]] End reply.",
                 "[[Voice reply: A. End reply.]]","[[Your OTP is 483 218]]","[[Code 432-786]]","[[Bearer abc]]",
                 "[[sk-abcdef012]]","[[opening settings]]","Voice reply: Click the button. End reply. End reply."] {
        precondition(BubbleReader.parse(text) == nil)
    }
    precondition(BubbleReader.parse("[[The wheel is spinning.]]") == "The wheel is spinning.")
    for label in ["PIN_CODE=1234", "CARD_PIN=1234", "Your PIN is 1234", "API_KEY=abcdef", "API-key: abcdef", "access_token=abcdef", "auth-token: abcdef", "private key: abcdef", "login_code=1832"] {
        precondition(BubbleReader.parse("[[\(label)]]") == nil)
        precondition(BubbleReader.parse("Voice reply: \(label). End reply.") == nil)
    }
    precondition(BubbleReader.parse("Voice note: Four. End note.") == "Four.")
    for text in ["You can call Dr. Rivera.", "Meet at St. James Park.", "Check the U.S. Federal Register.", "Ask M. Brown.", "It costs 4.25 dollars."] {
        precondition(segments(text) == [text])
    }
    let sentence = "Yes. Ask Dr. Rivera. She knows. Call later."
    precondition(segments(sentence) == ["Yes. Ask Dr. Rivera.","She knows. Call later."])
    precondition(segments(sentence).joined(separator:" ") == sentence)
    var life = WorkerLifetime()
    precondition(life.overlay(at:0,auto:true) == .warm)
    precondition(life.overlay(at:2,auto:true) == .none)
    precondition(life.update(at:3,automatic:true,loaded:true,inUse:false) == .none)
    for t in 4...302 {life.noWindow(at:Double(t))}
    precondition(life.update(at:302,automatic:true,loaded:true,inUse:false) == .none)
    var interrupted = life
    interrupted.uncertain()
    interrupted.noWindow(at:303)
    interrupted.noWindow(at:304)
    precondition(interrupted.update(at:304,automatic:true,loaded:true,inUse:false) == .none)
    precondition(interrupted.overlay(at:305,auto:true) == .none)
    precondition(interrupted.update(at:606,automatic:true,loaded:true,inUse:false) == .none)
    precondition(interrupted.update(at:906,automatic:true,loaded:true,inUse:false) == .unload)
    life.noWindow(at:303)
    life.noWindow(at:304)
    precondition(life.update(at:304,automatic:true,loaded:true,inUse:false) == .unload)
    precondition(life.update(at:360,automatic:true,loaded:false,inUse:false) == .none)
    precondition(life.overlay(at:362,auto:true) == .warm)
    var retired = life
    precondition(retired.update(at:363,automatic:true,loaded:false,inUse:false) == .none)
    precondition(retired.overlay(at:364,auto:true) == .warm)
    precondition(retired.overlay(at:365,auto:true) == .none)
    precondition(life.update(at:680,automatic:true,loaded:true,inUse:true) == .none)
    precondition(life.update(at:690,automatic:false,loaded:true,inUse:false) == .none)
    precondition(life.update(at:750,automatic:false,loaded:true,inUse:false) == .unload)
    precondition(life.overlay(at:755,auto:false) == .none)
    precondition(life.update(at:760,automatic:false,loaded:true,inUse:false) == .none)
    life.activity()
    precondition(life.update(at:820,automatic:false,loaded:true,inUse:false) == .none)
    precondition(life.update(at:881,automatic:false,loaded:true,inUse:false) == .unload)
    var g = ReplyGate()
    let empty = Frame(ids:[1])
    let answer = Frame(ids:[1],replies:["Yes."])
    let label = Frame(ids:[1],unmarkedWidths:[600],regionCount:1)
    g.overlayGone(at:0)
    g.overlayGone(at:1.3)
    precondition(g.read(answer,at:1.5) == nil && g.needsRecognition)
    precondition(g.read(Frame(ids:[1],replies:["Ye5."]),at:1.6) == nil && g.needsRecognition)
    precondition(g.read(answer,at:1.7) == nil && g.needsRecognition)
    precondition(g.read(answer,at:1.81) == "Yes." && !g.needsRecognition)
    for i in 0...5 {
        precondition(g.read(label,at:2+0.2*Double(i)) == nil && g.needsRecognition)
    }
    precondition(g.read(label,at:3.3) == nil && !g.needsRecognition)
    _ = g.read(answer,at:3.5)
    precondition(g.read(answer,at:3.61) == "Yes.")
    // The original display is removed after the note moves.
    let moved = Frame(ids:[2],replies:["Yes."],origins:["Yes.":[2]])
    precondition(g.read(moved,at:4) == nil && g.read(moved,at:4.12) == nil)
    for t in [4.4,4.8,5.2,5.7] {_ = g.read(Frame(ids:[2]),at:t)}
    precondition(g.read(moved,at:6) == nil && g.read(moved,at:6.12) == "Yes.")
    let both = Frame(ids:[1,2],replies:["Yes."],origins:["Yes.":[1,2]])
    for t in [6.4,6.6] {precondition(g.read(both,at:t) == nil)}
    for t in [6.8,7.0] {precondition(g.read(moved,at:t) == nil)}
    for t in [7.2,7.6,8.0,8.5] {_ = g.read(Frame(ids:[2]),at:t)}
    precondition(g.read(both,at:9) == nil && g.read(both,at:9.2) == nil)
    var mirrored = both
    mirrored.sizes = ["Yes.":[220,420]]
    for t in [9.4,9.6] {precondition(g.read(mirrored,at:t) == nil)}
    let faded = Frame(ids:[1,2],replies:["Yes."],origins:["Yes.":[2]],
                      sizes:["Yes.":[220]],unmarkedWidths:[420])
    for t in [9.8,10.0,10.2] {precondition(g.read(faded,at:t) == nil)}
    for t in [10.4,10.8,11.2,11.7] {_ = g.read(Frame(ids:[2]),at:t)}
    let restored = Frame(ids:[1,2],replies:["Yes."],origins:["Yes.":[1]],sizes:["Yes.":[420]])
    precondition(g.read(restored,at:12) == nil && g.read(restored,at:12.2) == nil)
    let mixed = try Check.read(Check.fixture([(Check.sample,40,580),("Voice note: Wrong. End reply.",32,50)]))
    precondition(mixed.replies == [Check.answer])
    g.reset(clear:true)
    _ = g.read(empty,at:0)
    precondition(g.read(mixed,at:0.2) == nil && g.read(mixed,at:0.32) == Check.answer)
    precondition(ScanCadence.interval(candidate:true,regions:1,unchanged:false) == 0.11)
    precondition(ScanCadence.interval(candidate:false,regions:1,unchanged:true) == 0.4)
    precondition(ScanCadence.delay(0.11,elapsed:0.12) == 0.04)
    for elapsed in [3.5,4.5] {
        let worker = DelayedLoad(), sink = FakePlayer()
        var spawns = 0
        let voice = Speech(player:sink,makeWorker:{spawns += 1;return worker})
        var controls = Controls()
        controls.enabled = true
        controls.automatic = true
        voice.warm()
        voice.start("B",valid:{first in controls.valid(0,since:first ? 0:nil,at:elapsed)})
        RunLoop.current.run(until:Date(timeIntervalSinceNow:0.22))
        precondition(spawns == 1 && worker.loads == 1)
        precondition(worker.samples == (elapsed < 4 ? ["B"] : []))
        precondition(sink.received.count == (elapsed < 4 ? 1:0))
        voice.stop(unload:true)
        precondition(worker.closes == 1)
    }
    var retried = WorkerLifetime()
    precondition(retried.update(at:100,automatic:true,loaded:true,inUse:false) == .none)
    precondition(retried.update(at:160,automatic:true,loaded:true,inUse:false) == .unload)
    let invalidWorker = DelayedLoad(), invalidSink = FakePlayer()
    var control = Controls()
    control.enabled = true
    control.automatic = true
    let epoch = control.epoch
    let invalid = Speech(player:invalidSink,makeWorker:{invalidWorker})
    invalid.warm()
    invalid.start("B",valid:{first in control.valid(epoch,since:first ? 0:nil,at:1)})
    control.routeChange()
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.15))
    precondition(invalidWorker.samples.isEmpty && invalidSink.received.isEmpty && !invalid.playing)
    invalid.stop(unload:true)
    let expiredWorker = DelayedLoad(), expiredSink = FakePlayer()
    let delayed = Speech(player:expiredSink,makeWorker:{expiredWorker})
    delayed.warm()
    delayed.start("B",valid:{first in !first})
    delayed.expire(at:now())
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.15))
    precondition(delayed.hasWorker && !delayed.playing && expiredSink.received.isEmpty)
    precondition(expiredWorker.samples.isEmpty && expiredWorker.closes == 0)
    delayed.start("B",valid:{_ in true})
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.15))
    precondition(expiredWorker.loads == 1 && expiredSink.received.count == 1)
    delayed.stop(unload:true)
    let loading = DelayedLoad(), sink = FakePlayer()
    let voice = Speech(player:sink,makeWorker:{loading})
    voice.warm()
    voice.start("B",valid:{_ in true})
    voice.stop()
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.12))
    precondition(sink.received.isEmpty && loading.closes == 1 && !voice.hasWorker)
    print("PASS warm handoff, expiry, lifecycle, clearance, split and marker negatives")
}
