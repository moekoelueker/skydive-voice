import AppKit
import Darwin

// .build/check idle [seconds]
// CPU over a fixed window for each watch stage, measured in this process with
// getrusage. No audio, no screen capture, no Skydive needed.
//   closed     Skydive not running: AlwaysOn installed (KVO only), no timers.
//   hidden     Stage 1: metadata-only overlay probe every 1.5 s.
//   old hidden The 0.4 behavior with monitoring on and no overlay: window list
//              every 0.4 s plus the 0.5 s housekeeping tick.
//   visible    Stage 2 without capture: crop, hash and OCR of a synthetic note
//              at the active 0.2 s cadence (ScreenCaptureKit cost excluded).

private func cpu()->Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF,&usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec)/1e6
    let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec)/1e6
    return user + system
}
private func footprint()->Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size/MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to:&info) {
        $0.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&count)}
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint)/1_048_576 : 0
}

@MainActor
func idleSample() throws {
    let seconds = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2]) ?? 60 : 60
    func measure(_ name:String,_ interval:Double?,_ work:@escaping ()->Void) {
        var timer:Timer?
        if let interval {
            let t = Timer(timeInterval:interval,repeats:true) {_ in work()}
            t.tolerance = interval*0.1
            RunLoop.main.add(t,forMode:.common)
            timer = t
        }
        let start = cpu(), began = Date()
        RunLoop.main.run(until:began.addingTimeInterval(seconds))
        timer?.invalidate()
        let used = cpu()-start
        print(String(format:"%@: %.1f ms CPU in %.0f s (%.3f%% of one core), footprint %.1f MB",
                     name,used*1000,seconds,used/seconds*100,footprint()))
    }
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    defaults.set(true,forKey:SetupState.completedKey)
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let always = AlwaysOn(settings:settings,archive:HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults))
    always.watcher.find = {nil}
    always.install()
    precondition(!always.probeRunning && !always.scanning)
    measure("closed (Skydive not running, no timers)",nil) {}
    precondition(!always.probeRunning)
    always.watcher.stop()

    // Updates (U13): nothing staged adds no timer, observer or read, only a comparison when the
    // icon refreshes. Staged with Skydive closed, it installs through the block after the 1 s
    // settle; the settle is its only timer (no probe without a Skydive process).
    let updates = UpdateModel(store:UpdateStore(defaults:defaults),runningBuild:6,runningVersion:"1.0.1")
    var reads = 0
    updates.host.snapshot = {_ in reads += 1;return SafeSnapshot()}
    updates.host.automatic = {true}
    measure("updates, nothing staged (icon refresh every 0.5 s)",0.5) {updates.reevaluateSoon()}
    precondition(reads == 0 && !updates.probeRunning && !updates.watchingWindows,"nothing staged: no reads, no probe, no observers")
    var calls = 0
    updates.staged(UpdateOffer(build:7,version:"1.0.2",critical:false,found:Date())) {calls += 1}
    precondition(!updates.probeRunning,"no probe with Skydive closed")
    RunLoop.main.run(until:Date(timeIntervalSinceNow:1.5))
    precondition(calls == 1 && !updates.probeRunning && !updates.watchingWindows,"installed through the block after the settle")
    updates.willTerminate()
    print("updates staged with Skydive closed: installed after the settle, \(reads) gate reads, no probe")

    let pid = getpid()
    measure("hidden (stage 1 probe, 1.5 s)",AlwaysOn.probeInterval) {_ = OverlayProbe.visibility(pid)}
    var ticks = 0
    measure("old hidden (window list 0.4 s + tick 0.5 s)",0.1) {
        ticks += 1
        if ticks % 4 == 0 {_ = OverlayProbe.visibility(pid)}
        if ticks % 5 == 0 {_ = Identity.sky();_ = CGPreflightScreenCaptureAccess();_ = outputDevice()}
    }
    let image = Check.fixture([(Check.sample,500,400)])
    var cache = CropCache()
    var frames = 0
    measure("visible (synthetic crop+hash+OCR at 0.2 s, no capture)",0.2) {
        var frame = Frame(ids:[1])
        guard let crops = try? BubbleReader.crops(image,into:&frame) else {return}
        frames += 1
        if !cache.maySkip(crops,ids:[1],at:now()) {
            for crop in crops {try? BubbleReader.inspectCrop(crop,into:&frame,owner:1)}
        }
    }
    print("visible frames",frames)
}
