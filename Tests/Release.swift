import Foundation
import CryptoKit

// Checks for the release pieces: the worker protocol, the pinned voice manifest, the
// downloader (against a local stub, never the network), the worker signature rules,
// the pronunciation rules and the Setup Guide trigger. `realDownload` is the only
// part that touches Hugging Face, and only when run as `.build/check download <dir>`.

/// A Kokoro client for the app build.sh just produced (SKYDIVE_VOICE_APP), checked
/// against that app's own team, with voice files from SKYDIVE_VOICE_MODELS if set.
func testKokoro(root:URL = benchModels()) -> Kokoro {
    let env = ProcessInfo.processInfo.environment
    let app = URL(fileURLWithPath:env["SKYDIVE_VOICE_APP"] ?? ".build/Skydive Voice.app")
    return Kokoro(helper:app.appendingPathComponent("Contents/Helpers/SkydiveVoiceWorker"),root:root,team:WorkerIdentity.team(at:app))
}

/// Voice files for the bench and offline checks must pass the same full check the app
/// requires (SV-12); the first run stamps them.
func verifiedBenchModels() -> URL {
    let root = benchModels()
    precondition(VoiceFiles.verifyInstall(at:root),"the voice files at \(root.path) do not match the manifest")
    return root
}

/// Neon C1: the hardened-runtime worker reads FluidAudio's shared files only from its own
/// home inside Models, never from ~/.cache, even when ~/.cache/fluidaudio exists.
func workerHomeRedirectCheck() throws {
    let manager = FileManager.default
    let copy = manager.temporaryDirectory.appendingPathComponent("skydive-voice-home-\(UUID().uuidString)/Models",isDirectory:true)
    try manager.createDirectory(at:copy.deletingLastPathComponent(),withIntermediateDirectories:true)
    defer {try? manager.removeItem(at:copy.deletingLastPathComponent())}
    try manager.copyItem(at:verifiedBenchModels(),to:copy) // an APFS clone, no extra space
    try manager.removeItem(at:VoiceFiles.workerHome(copy).appendingPathComponent(".cache"))
    let worker = testKokoro(root:copy)
    defer {worker.close()}
    let reply = try worker.loadReply()
    precondition(reply.code == WorkerMessage.Code.modelMissing,"the worker found shared files outside its home: \(reply.type)")
    print("PASS hardened worker reads its shared files only from Models/worker-home",
          manager.fileExists(atPath:NSHomeDirectory()+"/.cache/fluidaudio") ? "(with ~/.cache/fluidaudio present)" : "")
}

/// The voice files the bench and offline checks load: SKYDIVE_VOICE_MODELS only. Tests
/// never read or write the app's own folder (its worker home collects caches).
func benchModels() -> URL {
    guard let path = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_MODELS"] else {
        print("Set SKYDIVE_VOICE_MODELS to a folder holding the voice files (for example from .build/check download <new folder>).")
        exit(2)
    }
    return URL(fileURLWithPath:path,isDirectory:true)
}

/// Resident memory of a process in MiB, from ps.
func residentMiB(_ pid:pid_t) -> Int {
    let ps = Process(), out = Pipe()
    ps.executableURL = URL(fileURLWithPath:"/bin/ps")
    ps.arguments = ["-o","rss=","-p",String(pid)]
    ps.standardOutput = out
    try? ps.run()
    ps.waitUntilExit()
    let kib = Int(String(decoding:out.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)) ?? 0
    return kib/1024
}

/// Progress reports from the downloader's background callbacks.
final class Reports:@unchecked Sendable {
    private let lock = NSLock()
    private var values:[Int64] = []
    func add(_ value:Int64) {lock.withLock {values.append(value)}}
    var last:Int64? {lock.withLock {values.last}}
    var count:Int {lock.withLock {values.count}}
}

func blocking<T>(_ work:@escaping () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value:0)
    var result:Result<T,Error>?
    Task.detached {
        do {result = .success(try await work())} catch {result = .failure(error)}
        done.signal()
    }
    done.wait()
    return try result!.get()
}

/// Serves fixed files over a fake https host with byte ranges, one-time error statuses
/// and an offline switch, so downloader tests are exact and need no network.
final class StubProtocol:URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var files:[String:Data] = [:]
    nonisolated(unsafe) static var failOnce:[String:Int] = [:]
    nonisolated(unsafe) static var offline = false
    nonisolated(unsafe) static var pause = 0.0
    nonisolated(unsafe) static var requests:[(path:String,range:String?)] = []
    static func reset() {lock.withLock {files = [:];failOnce = [:];offline = false;pause = 0;requests = []}}
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration:configuration)
    }
    override class func canInit(with request:URLRequest) -> Bool {request.url?.host == "stub.test"}
    override class func canonicalRequest(for request:URLRequest) -> URLRequest {request}
    override func startLoading() {
        let url = request.url!
        let range = request.value(forHTTPHeaderField:"Range")
        let (data,status,offline,pause):(Data?,Int?,Bool,Double) = Self.lock.withLock {
            Self.requests.append((url.path,range))
            let status = Self.failOnce.removeValue(forKey:url.path)
            return (Self.files[url.path],status,Self.offline,Self.pause)
        }
        if offline {client?.urlProtocol(self,didFailWithError:URLError(.notConnectedToInternet));return}
        guard let data, status == nil else {
            client?.urlProtocol(self,didReceive:HTTPURLResponse(url:url,statusCode:status ?? 404,httpVersion:"HTTP/1.1",headerFields:[:])!,cacheStoragePolicy:.notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var start = 0
        if let range,range.hasPrefix("bytes="),let value = Int(range.dropFirst(6).dropLast()) {start = value}
        let body = data.subdata(in:start..<data.count)
        var headers = ["Content-Length":"\(body.count)"]
        if start > 0 {headers["Content-Range"] = "bytes \(start)-\(data.count-1)/\(data.count)"}
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:url,statusCode:start > 0 ? 206 : 200,httpVersion:"HTTP/1.1",headerFields:headers)!,cacheStoragePolicy:.notAllowed)
        stride(from:0,to:body.count,by:16_384).forEach { offset in
            if pause > 0 {Thread.sleep(forTimeInterval:pause)}
            client?.urlProtocol(self,didLoad:body.subdata(in:offset..<min(body.count,offset+16_384)))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func fakeFiles() -> ([VoiceFile],[String:Data]) {
    var files:[VoiceFile] = [], served:[String:Data] = [:]
    for (name,size) in [("a/big.bin",300_000),("a/b/mid.json",50_000),("small.txt",1_000)] {
        let data = Data((0..<size).map {UInt8(truncatingIfNeeded:$0 &* 31 &+ size)})
        files.append(VoiceFile(path:name,remote:name,size:Int64(size),sha256:VoiceFiles.hex(SHA256.hash(data:data))))
        served["/repo/"+name] = data
    }
    return (files,served)
}

private func temporaryFolder(_ name:String) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-\(name)-\(UUID().uuidString)",isDirectory:true)
    try! FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
    return url
}

private func stubTransfer(_ files:[VoiceFile],root:URL,sources:[URL] = []) -> VoiceTransfer {
    VoiceTransfer(files:files,root:root,sources:sources,session:StubProtocol.session(),delays:[0.01,0.01,0.01],width:2,
                  remote:{URL(string:"https://stub.test/repo/\($0.remote)")!})
}

private func expectFailure(_ expected:VoiceInstallError,_ work:@escaping () async throws -> Void) {
    do {try blocking(work);fatalError("expected \(expected)")}
    catch let error as VoiceInstallError {precondition(error == expected,"expected \(expected), got \(error)")}
    catch {fatalError("expected \(expected), got \(error)")}
}

func releaseTests() throws {
    // The pinned manifest.
    let files = VoiceFiles.files
    precondition(files.count == 49 && VoiceFiles.totalBytes == 94_759_376,"manifest size")
    precondition(Set(files.map(\.path)).count == 49 && files.allSatisfy {VoiceFiles.safe($0.path)})
    precondition(files.allSatisfy {$0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) && $0.size > 0})
    precondition(files.filter {$0.path.hasPrefix(VoiceFiles.chainFolder+"/")}.count == 37)
    precondition(files.filter {$0.path.hasPrefix(VoiceFiles.sharedFolder+"/")}.count == 12)
    precondition(VoiceFiles.revision.count == 40 && VoiceFiles.remoteURL(files[0]).absoluteString
        == "https://huggingface.co/FluidInference/kokoro-82m-coreml/resolve/006395f65025af251858b1ab0a7178a6a1e73f9f/ANE/KokoroAlbert.mlmodelc/analytics/coremldata.bin")
    precondition(VoiceFiles.label(VoiceFiles.totalBytes) == "95 MB")
    for bad in ["","/etc/passwd","~/x","a/../b","a//b","./a","a\\b","a/."] {precondition(!VoiceFiles.safe(bad),bad)}

    // Protocol: negotiation, framing and strict audio checks.
    precondition(WorkerProtocol.negotiate(min:1,max:3) == 1 && WorkerProtocol.negotiate(min:2,max:3) == nil)
    precondition(WorkerProtocol.negotiate(min:1,max:5,workerMin:2,workerMax:4) == 4)
    let id = UUID()
    let request = WorkerMessage.synthesize(id:id,text:"The sky is blue.")
    let frame = try WorkerFraming.encode(request)
    precondition(WorkerFraming.length(frame.prefix(4)) == frame.count-4)
    let decoded = try WorkerFraming.decode(frame.dropFirst(4))
    precondition(decoded == request)
    precondition(WorkerFraming.length(Data([0,0,0,0])) == nil && WorkerFraming.length(Data([0,0x80,0,1])) == nil)
    do {_ = try WorkerFraming.decode(Data("{\"type\":\"nope\"}".utf8));fatalError("bad type")} catch WorkerFraming.Failure.invalidMessage {}
    let wave = (0..<2400).map {Float(sin(Double($0)/9))*0.3}
    let audio = WorkerMessage.audio(id:id,samples:wave)
    let echoed = try Kokoro.samples(WorkerFraming.decode(WorkerFraming.encode(audio).dropFirst(4)))
    precondition(echoed == wave)
    for broken in [[Float](repeating:0,count:100),[0.5,.nan],[0.5,9]] {
        do {_ = try Kokoro.samples(.audio(id:id,samples:broken));fatalError("accepted bad audio")} catch VoiceIssue.malformed {}
    }
    var wrongRate = audio; wrongRate.sampleRate = 22_050
    var short = audio; short.pcm = audio.pcm?.dropLast(4)
    precondition(wrongRate.samples() == nil && short.samples() == nil)
    let long = try WorkerFraming.encode(.audio(id:id,samples:[Float](repeating:0.25,count:WorkerProtocol.maxFrames)))
    precondition(long.count < WorkerProtocol.maxFrameBytes,"a 60 second reply fits one frame")

    // Worker signature rules fail closed.
    for team in [nil,"","abc","9RM56HB5B","9RM56HB5B4\" or true","9rm56hb5b4"] {precondition(WorkerIdentity.requirement(team:team) == nil)}
    precondition(WorkerIdentity.requirement(team:"9RM56HB5B4") != nil)
    precondition(!WorkerIdentity.valid(URL(fileURLWithPath:"/bin/ls"),team:"9RM56HB5B4"))
    precondition(!WorkerIdentity.valid(URL(fileURLWithPath:"/nonexistent"),team:"9RM56HB5B4"))

    // Misaki suffix rules.
    let base = ["cat":"kˈæt","walk":"wˈɔk","stop":"stˈɑp","plan":"plˈæn","that":"ðæt","bus":"bˈʌs","city":"sˈɪɾi",
                "make":"mˈAk","need":"nˈid","want":"wˈɑnt","sit":"sˈɪt","rate":"ɹˈAt","kiss":"kˈɪs",
                "hop":"hˈɑp","hope":"hˈOp","rat":"ɹˈæt","cry":"kɹˈI","visit":"vˈɪzɪt","eat":"ˈit"]
    let expected = ["cats":"kˈæts","walked":"wˈɔkt","stopped":"stˈɑpt","planned":"plˈænd","that's":"ðæts","that’s":"ðæts",
                    "buses":"bˈʌsᵻz","cities":"sˈɪɾiz","making":"mˈAkɪŋ","needed":"nˈidᵻd","wanted":"wˈɑntᵻd",
                    "sitting":"sˈɪɾɪŋ","rated":"ɹˈAɾᵻd","kisses":"kˈɪsᵻz","Walks":"wˈɔks",
                    // Neon audio 5: a silent e before the short form; -ied from -y.
                    "hoping":"hˈOpɪŋ","hopping":"hˈɑpɪŋ","rating":"ɹˈAɾɪŋ","cried":"kɹˈId","visiting":"vˈɪzɪɾɪŋ","eating":"ˈiɾɪŋ"]
    for (word,phonemes) in expected {precondition(Inflections.phonemes(for:word,base:base) == phonemes,word)}
    for word in ["cat","walkz","xyz","s","it's2"] {precondition(Inflections.phonemes(for:word,base:base) == nil,word)}
    var session = Inflections(base:base)
    precondition(session.update(for:"The cats walked.") == ["cats":"kˈæts","walked":"wˈɔkt"])
    precondition(session.update(for:"Cats walked!") == nil && session.update(for:"plain words") == nil)

    try transferTests()
    try setupFlowTests()
    try compatibilityTests()
    try locationTests()
    try releaseScriptTests()
    try folderOrderTests()
    try downloadRefusalTests()
    try stampSafetyTests()
    try removalDuringDownloadTests()
    print("PASS manifest, protocol, signature rules, inflections, setup flow, compatibility and downloader")
}

private func transferTests() throws {
    let (files,served) = fakeFiles()
    let manager = FileManager.default

    // A partial file left by an earlier run resumes with a range request, a server
    // hiccup (503) is retried, and the folder installs in one swap.
    StubProtocol.reset()
    StubProtocol.files = served
    StubProtocol.failOnce = ["/repo/a/b/mid.json":503]
    var folder = temporaryFolder("install")
    var root = folder.appendingPathComponent("Models",isDirectory:true)
    var transfer = stubTransfer(files,root:root)
    let partial = transfer.staging.appendingPathComponent("a/big.bin.partial")
    try manager.createDirectory(at:partial.deletingLastPathComponent(),withIntermediateDirectories:true)
    try served["/repo/a/big.bin"]!.prefix(120_000).write(to:partial)
    let reports = Reports()
    try blocking {try await transfer.run {reports.add($0)}}
    precondition(VoiceFiles.installed(at:root,files:files) && files.allSatisfy {VoiceFiles.verify(root.appendingPathComponent($0.path),$0)})
    precondition(!manager.fileExists(atPath:transfer.staging.path),"staging is swapped in")
    let ranges = StubProtocol.requests.filter {$0.path == "/repo/a/big.bin"}.map(\.range)
    precondition(ranges == ["bytes=120000-"],"resumed where the earlier run stopped: \(ranges)")
    precondition(StubProtocol.requests.filter {$0.path == "/repo/a/b/mid.json"}.count == 2,"503 retried once")
    precondition(reports.last == 351_000)

    // A second run reuses the install and downloads nothing.
    StubProtocol.requests = []
    try blocking {try await transfer.run {_ in}}
    precondition(StubProtocol.requests.isEmpty)
    try manager.removeItem(at:folder)

    // A folder the user picked is hash-checked file by file; only the damaged one is fetched.
    let source = temporaryFolder("source")
    for file in files {
        let url = source.appendingPathComponent(file.path)
        try manager.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        var data = served["/repo/"+file.path]!
        if file.path == "small.txt" {data[0] ^= 1}
        try data.write(to:url)
    }
    StubProtocol.reset()
    StubProtocol.files = served
    folder = temporaryFolder("copy")
    root = folder.appendingPathComponent("Models",isDirectory:true)
    transfer = stubTransfer(files,root:root,sources:[source])
    try blocking {try await transfer.run {_ in}}
    precondition(VoiceFiles.installed(at:root,files:files) && StubProtocol.requests.map(\.path) == ["/repo/small.txt"])

    // SV-12: installed means hashed. A same-size change to one byte is noticed without
    // hashing (the stamp no longer matches), the full check then refuses it, and the
    // next run repairs only that file.
    let target = root.appendingPathComponent("small.txt")
    var original = try Data(contentsOf:target)
    var changed = original
    changed[10] ^= 0xFF
    let handle = try FileHandle(forWritingTo:target)
    try handle.write(contentsOf:changed)
    try handle.close()
    precondition(VoiceFiles.complete(at:root,files:files) && !VoiceFiles.installed(at:root,files:files),"same size, not installed")
    precondition(!VoiceFiles.verifyInstall(at:root,files:files))
    StubProtocol.requests = []
    transfer = stubTransfer(files,root:root)
    try blocking {try await transfer.run {_ in}}
    precondition(VoiceFiles.installed(at:root,files:files) && StubProtocol.requests.map(\.path) == ["/repo/small.txt"],"repaired")
    // Restoring the bytes and the modification time still counts as a change until checked.
    original = try Data(contentsOf:target)
    var times = [timeval(),timeval()]
    var info = stat()
    _ = lstat(target.path,&info)
    times[0] = timeval(tv_sec:info.st_atimespec.tv_sec,tv_usec:0);times[1] = timeval(tv_sec:info.st_mtimespec.tv_sec,tv_usec:0)
    try original.write(to:target)
    _ = utimes(target.path,&times)
    precondition(!VoiceFiles.installed(at:root,files:files) && VoiceFiles.verifyInstall(at:root,files:files) && VoiceFiles.installed(at:root,files:files),
                 "an unchanged file is checked again once, then counts")
    try manager.removeItem(at:folder)
    try manager.removeItem(at:source)

    // A folder seeded with placeholder bytes of the right sizes never counts as installed.
    try MainActor.assumeIsolated {
        let seeded = temporaryFolder("seeded").appendingPathComponent("Models",isDirectory:true)
        for file in VoiceFiles.files {
            let url = seeded.appendingPathComponent(file.path)
            try manager.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            precondition(manager.createFile(atPath:url.path,contents:nil))
            let handle = try FileHandle(forWritingTo:url)
            try handle.truncate(atOffset:UInt64(file.size))
            try handle.close()
        }
        precondition(VoiceFiles.complete(at:seeded) && !VoiceFiles.installed(at:seeded))
        let installer = VoiceInstaller(root:seeded)
        precondition(installer.checking,"the fingerprint check runs in the background")
        settle(installer)
        precondition(installer.failure == VoiceInstaller.damaged && !installer.installed,"placeholders are refused with the repair message")
        try manager.removeItem(at:seeded.deletingLastPathComponent())
    }

    // Wrong bytes never install; offline and missing files fail with plain messages.
    StubProtocol.reset()
    var wrong = served
    wrong["/repo/small.txt"] = Data(repeating:7,count:1_000)
    StubProtocol.files = wrong
    folder = temporaryFolder("damaged")
    root = folder.appendingPathComponent("Models",isDirectory:true)
    let damaged = stubTransfer(files,root:root)
    expectFailure(.damaged) {try await damaged.run {_ in}}
    precondition(!manager.fileExists(atPath:root.path) && StubProtocol.requests.filter {$0.path == "/repo/small.txt"}.count == 4)
    StubProtocol.offline = true
    expectFailure(.offline) {try await damaged.run {_ in}}
    precondition(VoiceInstallError.offline.message == "You’re offline. Connect to the internet, then try again.")
    precondition(VoiceInstallError.space(200_000).message.contains("Free up 1 MB"),"never 0 MB")
    StubProtocol.reset()
    StubProtocol.files = [:]
    expectFailure(.server(404)) {try await damaged.run {_ in}}
    precondition(!manager.fileExists(atPath:root.path))

    try manager.removeItem(at:folder)

    // Cancel keeps partial files for later and installs nothing.
    StubProtocol.reset()
    StubProtocol.files = served
    StubProtocol.pause = 0.02
    folder = temporaryFolder("cancel")
    root = folder.appendingPathComponent("Models",isDirectory:true)
    let slow = stubTransfer(files,root:root)
    let task = Task.detached {try await slow.run {_ in}}
    Thread.sleep(forTimeInterval:0.15)
    task.cancel()
    let outcome:Void? = try? blocking {try await task.value}
    precondition(outcome == nil && !manager.fileExists(atPath:root.path))
    let kept = (try? manager.subpathsOfDirectory(atPath:slow.staging.path)) ?? []
    precondition(kept.contains {$0.hasSuffix(".partial")},"partial download kept for resume")
    StubProtocol.reset()
    try manager.removeItem(at:folder)

    // Remove deletes the files and the half-finished download, after stopping the worker.
    try MainActor.assumeIsolated {
        let home = temporaryFolder("remove")
        let models = home.appendingPathComponent("Models",isDirectory:true)
        try manager.createDirectory(at:models.appendingPathComponent("kokoro-82m-coreml"),withIntermediateDirectories:true)
        try manager.createDirectory(at:home.appendingPathComponent(".Models.download"),withIntermediateDirectories:true)
        let installer = VoiceInstaller(root:models)
        var stopped = false
        installer.willRemove = {stopped = true}
        precondition(installer.phase == .missing)
        installer.install(from:home.appendingPathComponent("empty"))
        precondition(installer.failure?.hasPrefix("No matching voice files") == true,"an empty folder starts nothing")
        installer.remove()
        precondition(stopped && !manager.fileExists(atPath:models.path) && !manager.fileExists(atPath:home.appendingPathComponent(".Models.download").path))
        try manager.removeItem(at:home)
    }
}

/// Runs a repository script and returns its exit status and output.
private func script(_ path:String,_ arguments:[String]) -> (Int32,String) {
    let process = Process(), out = Pipe()
    process.executableURL = URL(fileURLWithPath:path)
    process.arguments = arguments
    process.standardOutput = out
    process.standardError = out
    try? process.run()
    let text = String(decoding:out.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus,text.trimmingCharacters(in:.whitespacesAndNewlines))
}

// SV-15: what release.sh may do with dist/VERSION. SV-17: the published feed must be
// byte for byte the signed appcast.
func releaseScriptTests() throws {
    let manager = FileManager.default
    let root = temporaryFolder("dist")
    defer {try? manager.removeItem(at:root)}
    let out = root.appendingPathComponent("1.0.0")
    precondition(script("scripts/release-output.sh",[out.path]).1 == "new")
    try manager.createDirectory(at:out,withIntermediateDirectories:true)
    precondition(script("scripts/release-output.sh",[out.path]).1 == "replace","an unfinished run is rebuilt")
    try Data(#"{"version":"1.0.0","notarized":false}"#.utf8).write(to:out.appendingPathComponent("release.json"))
    precondition(script("scripts/release-output.sh",[out.path]).1 == "replace","prepare-only output allows the full run")
    try Data(#"{"version":"1.0.0","notarized":true}"#.utf8).write(to:out.appendingPathComponent("release.json"))
    precondition(script("scripts/release-output.sh",[out.path]).1 == "finished","a notarized release is never replaced")
    try Data("not json".utf8).write(to:out.appendingPathComponent("release.json"))
    precondition(script("scripts/release-output.sh",[out.path]).1 == "finished","unreadable counts as finished")
    try manager.removeItem(at:out.appendingPathComponent("release.json"))
    try Data(#"{"status" : "Accepted", "id" : "x"}"#.utf8).write(to:out.appendingPathComponent("notary-app.json"))
    precondition(script("scripts/release-output.sh",[out.path]).1 == "finished","an accepted notarization without a manifest is kept")

    let feed = root.appendingPathComponent("appcast.xml"), manifest = root.appendingPathComponent("release.json")
    let signed = Data("<rss>feed</rss>\n<!-- sparkle-signatures:\nedSignature: x\nlength: 16\n-->\n".utf8)
    try signed.write(to:feed)
    let sha = VoiceFiles.hex(SHA256.hash(data:signed))
    try Data(#"{"feedLength":\#(signed.count),"feedSha256":"\#(sha)"}"#.utf8).write(to:manifest)
    precondition(script("scripts/check-feed.sh",[feed.path,manifest.path]).0 == 0,"the signed feed passes")
    try (signed + Data("\n<extra/>".utf8)).write(to:feed)
    precondition(script("scripts/check-feed.sh",[feed.path,manifest.path]).0 != 0,"extra trailing bytes fail")
    var other = signed
    other[2] ^= 1
    try other.write(to:feed)
    precondition(script("scripts/check-feed.sh",[feed.path,manifest.path]).0 != 0,"a different feed of the same size fails")
    try Data(#"{"length":1}"#.utf8).write(to:manifest)
    precondition(script("scripts/check-feed.sh",[feed.path,manifest.path]).0 != 0,"a manifest without the feed hash fails")
    // REV-17, Neon P2-1: a builder path near the start of a large binary fails the check
    // (strings is never cut off by a closed pipe), also with TMPDIR unset.
    let binary = root.appendingPathComponent("binary")
    var bytes = Data("\u{0}/Users/someone-else/build/x.swift\u{0}".utf8)
    for i in 0..<40_000 {bytes.append(Data("filler string number \(i)\u{0}".utf8))}
    try bytes.write(to:binary)
    precondition(bytes.count > 256 * 1024)
    let strip = {(arguments:[String]) in script("/usr/bin/env",["-u","TMPDIR","scripts/check-strings.sh",binary.path] + arguments).0}
    precondition(strip(["/Users/someone-else/",""]) == 1,"an early match fails the check")
    precondition(strip(["/Users/nobody-here/","/private/var/folders/"]) == 0,"no match passes")
    precondition(script("scripts/check-strings.sh",[root.appendingPathComponent("missing").path,"x"]).0 == 2,"an unreadable binary fails")
    // Neon P2-4: every feed item must name its build; nothing counts as build 0.
    let sparkle = "xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\""
    func build(_ items:String) -> (Int32,String) {
        try! Data("<rss \(sparkle)><channel>\(items)</channel></rss>".utf8).write(to:feed)
        return script("/usr/bin/python3",["scripts/feed-build.py",feed.path])
    }
    precondition(build("<item><sparkle:version>5</sparkle:version></item><item><sparkle:version>7</sparkle:version></item>") == (0,"7"))
    precondition(build("<item><enclosure sparkle:version=\"9\" url=\"x\"/></item>") == (0,"9"),"the enclosure attribute counts")
    precondition(build("<item><title>no build</title></item><item><sparkle:version>5</sparkle:version></item>").0 != 0,"a missing build fails")
    precondition(build("").0 != 0,"no items fails")
    // Neon P2-2: the --notarized rehearsal's preferences backup must be a real copy.
    let backup = root.appendingPathComponent("backup.plist")
    func backupOK(_ value:Any,keys:Int) -> Bool {
        try! PropertyListSerialization.data(fromPropertyList:value,format:.xml,options:0).write(to:backup)
        return script("/usr/bin/python3",["scripts/check-backup.py",backup.path,String(keys)]).0 == 0
    }
    precondition(!backupOK([String:Any](),keys:0),"an empty export fails")
    precondition(!backupOK(["speed":1.2],keys:3),"an export missing keys fails")
    precondition(backupOK(["speed":1.2,"setup.completed":true,"history.enabled":false],keys:3),"a full export passes")
    try Data("not a plist".utf8).write(to:backup)
    precondition(script("/usr/bin/python3",["scripts/check-backup.py",backup.path,"1"]).0 != 0,"an unreadable export fails")

    // The rehearsal's decisions (scripts/rehearsal-lib.sh), run the way the rehearsal runs
    // them: /bin/bash under set -euo pipefail, with a fake `defaults` first in PATH.
    let bin = root.appendingPathComponent("bin",isDirectory:true)
    try manager.createDirectory(at:bin,withIntermediateDirectories:true)
    let fake = bin.appendingPathComponent("defaults")
    try Data(#"""
    #!/bin/bash
    # A stand-in for defaults(1): $FAKE_DEFAULTS picks how the domain behaves.
    plist() { printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>%s</dict></plist>\n' "$1" > "$2"; }
    three='<key>speed</key><real>1.2</real><key>setup.completed</key><true/><key>history.enabled</key><false/>'
    case "$1:$FAKE_DEFAULTS" in
      read:absent|read:stuck-absent) echo "Domain $2 does not exist" >&2; exit 1 ;;
      read:unreadable) echo "Could not read domain $2: Operation not permitted" >&2; exit 1 ;;
      read:empty) printf '{\n}\n' ;;
      read:*) printf '{\n    "history.enabled" = 0;\n    "setup.completed" = 1;\n    speed = "1.2";\n}\n' ;;
      export:short) plist '<key>speed</key><real>1.2</real>' "$3" ;;
      export:*) plist "$three" "$3" ;;
      import:importfails) echo "Could not import" >&2; exit 1 ;;
      import:*) [[ -s "$3" ]] || exit 1 ;;
      delete:*) exit 0 ;;
    esac
    """#.utf8).write(to:fake)
    _ = chmod(fake.path,0o755)
    let work = root.appendingPathComponent("rehearsal-work",isDirectory:true)
    try manager.createDirectory(at:work,withIntermediateDirectories:true)
    func lib(_ command:String,defaults mode:String = "present") -> (Int32,String) {
        script("/usr/bin/env",["PATH=\(bin.path):/usr/bin:/bin","FAKE_DEFAULTS=\(mode)","/bin/bash","-c",
                               "set -euo pipefail; source scripts/rehearsal-lib.sh; \(command)"])
    }
    // INS-12, Neon round 3: an absent domain is recognized under pipefail; a present one is
    // backed up only when the export holds every key; anything unreadable changes nothing.
    precondition(lib("backup_domain com.example.rehearsal '\(work.path)'",defaults:"absent") == (0,"absent"),"absent under pipefail")
    precondition(lib("backup_domain com.example.rehearsal '\(work.path)'") == (0,"backup")
                 && manager.fileExists(atPath:work.appendingPathComponent("real-domain.plist").path),"a verified backup")
    precondition(lib("backup_domain com.example.rehearsal '\(work.path)'",defaults:"short").0 != 0,"an export missing keys fails")
    precondition(lib("backup_domain com.example.rehearsal '\(work.path)'",defaults:"unreadable").0 != 0,"an unreadable domain fails")
    precondition(lib("backup_domain com.example.rehearsal '\(work.path)'",defaults:"empty").0 != 0,"an empty dump fails")
    // Restores: a backup that imports, one that does not, and a domain that was absent.
    precondition(lib("restore_domain com.example.rehearsal '\(work.path)' backup").0 == 0,"the backup goes back")
    precondition(lib("restore_domain com.example.rehearsal '\(work.path)' backup",defaults:"importfails").0 != 0,"a failed import fails the run")
    precondition(lib("restore_domain com.example.rehearsal '\(work.path)' absent",defaults:"absent").0 == 0,"what the rehearsal wrote is gone")
    precondition(lib("restore_domain com.example.rehearsal '\(work.path)' absent").0 != 0,"a domain that is still there after the delete fails")
    // INS-11: only this copy's process, or a Sparkle installer seen running from its bundle,
    // can prove the rejection.
    let log = root.appendingPathComponent("sparkle.log")
    func rejection(_ lines:[String],app:Int,installers:[Int] = []) -> (Int32,String) {
        try! Data(lines.joined(separator:"\n").utf8).write(to:log)
        return lib("rejection_in '\(log.path)' \(app) \(installers.map(String.init).joined(separator:" "))")
    }
    let unrelated = "2026-12-16 03:00:01.100 E  Autoupdate[777:1a2b] [org.sparkle-project.Sparkle:Sparkle] (Ed)DSA signature validation failed. The update will be rejected"
    let otherApp = "2026-12-16 03:00:01.200 E  OtherApp[555:1a2b] [org.sparkle-project.Sparkle:Sparkle] (Ed)DSA signature validation failed. The update will be rejected"
    let ours = "2026-12-16 03:00:02.000 E  SkydiveVoice[555:3c4d] [org.sparkle-project.Sparkle:Sparkle] (Ed)DSA signature validation failed. The update will be rejected"
    let noise = "2026-12-16 03:00:00.500 I  SkydiveVoice[555:3c4d] [org.sparkle-project.Sparkle:Sparkle] Downloading update"
    precondition(rejection([noise,unrelated,otherApp],app:555).0 != 0,"another app's Sparkle never counts")
    precondition(rejection([noise],app:555).0 != 0,"a missing rejection fails")
    precondition(rejection([noise,unrelated,ours],app:555) == (0,ours),"this copy's own process")
    precondition(rejection([unrelated],app:555,installers:[777]) == (0,unrelated),"the installer seen running from this copy")
    precondition(rejection([ours],app:556).0 != 0,"another pid of the same name does not count")
    // FINAL-06: only Sparkle's EdDSA-specific lines count, never a generic validation failure.
    // The lines are Sparkle 2.9.6's own wording (SUUpdateValidator, SUSignatureVerifier).
    let prefix = "2026-12-16 03:00:02.000 E  SkydiveVoice[555:3c4d] [org.sparkle-project.Sparkle:Sparkle] Error: "
    for line in ["(Ed)DSA signature validation failed after using Apple code signing to validate the update archive. The update has a public (Ed)DSA key, but the public key shipped with the update doesn't match the signature. To prevent future problems, the update will be rejected.",
                 "EdDSA signature does not match. Data of the archive being checked is different than data that has been signed, or the public key and the private key are not from the same set.",
                 "(Ed)DSA signature validation before unarchiving failed for update /tmp/x.dmg"] {
        precondition(rejection([prefix + line],app:555).0 == 0,"EdDSA rejection counts: \(line)")
    }
    for line in ["No suitable bundle is found in the update. The update will be rejected.",
                 "The update archive is validly signed, but the app's Apple code signing signature is corrupted. The update will be rejected.",
                 "The update is improperly signed and could not be validated. Please try again later or contact the app developer. (SUSparkleErrorDomain 3002)"] {
        precondition(rejection([prefix + line],app:555).0 != 0,"a generic validation failure does not count: \(line)")
    }
    // The copy's own event log: Updates.describe's line for Sparkle's real error chain
    // (SUInstallationError 4005 > the installer's error, code 10 > SUValidationError 3002; the
    // local rehearsal logged "4005 < 10 < 3002 < 3002 signature") counts only when a 3002
    // names the (Ed)DSA signature. "extracted" before it is how Sparkle 2.9.6
    // works (its installer took the update before validating it); will-install and
    // ready-on-quit are never allowed.
    func chain(_ innermost:String,code:Int = 3002)->NSError {
        let validation = NSError(domain:"SUSparkleErrorDomain",code:code,userInfo:[NSLocalizedDescriptionKey:innermost])
        let installer = NSError(domain:"SUSparkleErrorDomain",code:10,userInfo:[NSLocalizedDescriptionKey:"Update validation was a failure",NSUnderlyingErrorKey:validation])
        return NSError(domain:"SUSparkleErrorDomain",code:4005,userInfo:[NSLocalizedDescriptionKey:"The update is improperly signed and could not be validated.",NSUnderlyingErrorKey:installer])
    }
    let eddsa = Updates.describe(chain("(Ed)DSA signature validation failed after using Apple code signing to validate the update archive. The update will be rejected."))
    precondition(eddsa == "SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 10 < SUSparkleErrorDomain 3002 signature",eddsa)
    let generic = Updates.describe(chain("No suitable bundle is found in the update. The update will be rejected."))
    precondition(generic == "SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 10 < SUSparkleErrorDomain 3002",generic)
    let codeSigning = Updates.describe(chain("The update archive is validly signed, but the app's Apple code signing signature is corrupted. The update will be rejected."))
    precondition(!codeSigning.hasSuffix(" signature"),"an Apple code signing failure is not the EdDSA signature")
    precondition(Updates.describe(chain("anything",code:3001)).hasSuffix(" signature"),"SUSignatureError")
    let events = root.appendingPathComponent("rehearsal-events.log")
    func eventCheck(_ lines:[String])->(rejection:Int32,installable:Int32) {
        try! Data((lines.joined(separator:"\n") + "\n").utf8).write(to:events)
        return (lib("events_rejection '\(events.path)'").0,lib("events_installable '\(events.path)'").0)
    }
    precondition(eventCheck(["found 6","downloaded 6","extracted 6","abort \(eddsa)"]) == (0,1),"extracted, then the EdDSA rejection: passes")
    precondition(eventCheck(["found 6","downloaded 6","extracted 6",
                             "abort SUSparkleErrorDomain 4005 < SUSparkleErrorDomain 10 < SUSparkleErrorDomain 3002 < SUSparkleErrorDomain 3002 signature"]) == (0,1),
                 "the line the local rehearsal recorded")
    precondition(eventCheck(["found 6","downloaded 6","extracted 6","abort \(generic)"]).rejection != 0,"extracted, then a generic failure: fails")
    precondition(eventCheck(["found 6","downloaded 6","abort SUSparkleErrorDomain 3002"]).rejection != 0,"a bare 3002 proves nothing")
    precondition(eventCheck(["found 6","downloaded 6","abort SUSparkleErrorDomain 3001"]).rejection != 0,"an abort line without the evidence word proves nothing")
    precondition(eventCheck(["found 6","downloaded 6","ready-on-quit 6","abort \(eddsa)"]).installable == 0,"made ready to install fails")
    precondition(eventCheck(["found 6","downloaded 6","will-install 6"]).installable == 0,"installing fails")
    // INS-11: only an item enabled before and after proves anything; approval pending is incomplete.
    precondition(lib("login_gate enabled enabled") == (0,"ok"))
    precondition(lib("login_gate enabled requiresApproval") == (2,"incomplete") && lib("login_gate requiresApproval requiresApproval") == (2,"incomplete"))
    precondition(lib("login_gate enabled none").0 == 1 && lib("login_gate none none").0 == 1)

    // INS-13: the packaged Info.plist must say exactly what the release announces.
    let fakeApp = root.appendingPathComponent("Fixture.app",isDirectory:true)
    try manager.createDirectory(at:fakeApp.appendingPathComponent("Contents"),withIntermediateDirectories:true)
    let canonical = try PropertyListSerialization.propertyList(from:Data(contentsOf:URL(fileURLWithPath:"Info.plist")),format:nil) as! [String:Any]
    let key = canonical["SUPublicEDKey"] as! String, feedURL = canonical["SUFeedURL"] as! String
    func plistCheck(_ change:(inout [String:Any])->Void) -> Int32 {
        var values = canonical
        change(&values)
        try! PropertyListSerialization.data(fromPropertyList:values,format:.xml,options:0).write(to:fakeApp.appendingPathComponent("Contents/Info.plist"))
        return script("scripts/check-release-plist.sh",[fakeApp.path,canonical["CFBundleShortVersionString"] as! String,
                                                          canonical["CFBundleVersion"] as! String,key,feedURL]).0
    }
    precondition(plistCheck {_ in} == 0,"the repository's Info.plist passes")
    precondition(plistCheck {$0["CFBundleVersion"] = "4"} != 0,"an inherited plist with a lower build fails")
    precondition(plistCheck {$0["SURequireSignedFeed"] = false} != 0,"signed feeds off fails")
    precondition(plistCheck {$0["SUVerifyUpdateBeforeExtraction"] = nil} != 0,"verification before extraction missing fails")
    precondition(plistCheck {$0["SUPublicEDKey"] = String(repeating:"A",count:43) + "="} != 0,"another public key fails")
    precondition(plistCheck {$0["SUFeedURL"] = "http://127.0.0.1:8000/appcast.xml"} != 0,"another feed fails")
    precondition(plistCheck {$0["SVUpdateRehearsal"] = true} != 0,"the rehearsal marker fails")
    precondition(plistCheck {$0["CFBundleIdentifier"] = "com.zenalabs.SkydiveVoice.UpdateRehearsal"} != 0,"another identifier fails")
    print("PASS release scripts: output folder rules (prepare to full, finished kept), exact feed bytes, builder paths found anywhere, feed builds required, verified preference backups, rehearsal evidence and restores, packaged plist")
}

/// The real thing: download the pinned 95 MB into <dir>/Models, stop partway, resume,
/// verify every hash, then show the messages for an unreachable host. <dir> must not
/// exist yet: it is created at 0700, so nothing anyone already has (a Models folder, a
/// staged download, the folder's permissions) is ever deleted or changed (REV-08).
func realDownload(_ path:String?) throws {
    let folder:URL
    if let path {
        folder = URL(fileURLWithPath:path,isDirectory:true)
        var info = stat()
        guard lstat(folder.path,&info) != 0 && errno == ENOENT else {
            print("REFUSED: \(folder.path) already exists. Name a folder that does not exist yet; the voice files go to <folder>/Models.")
            exit(4)
        }
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    } else {folder = temporaryFolder("real")}
    let root = folder.appendingPathComponent("Models",isDirectory:true)
    let manager = FileManager.default
    let first = VoiceTransfer(root:root)
    print("Downloading \(VoiceFiles.files.count) files, \(VoiceFiles.totalBytes) bytes, into",root.path)

    let started = now()
    let seen = Reports()
    let task = Task.detached {try await first.run {seen.add($0)}}
    while (seen.last ?? 0) < 35_000_000 && now()-started < 300 {Thread.sleep(forTimeInterval:0.05)}
    task.cancel()
    do {_ = try blocking {try await task.value};fatalError("finished before the interruption")}
    catch let error as VoiceInstallError {precondition(error == .cancelled,"\(error)")}
    let partial = ((try? manager.subpathsOfDirectory(atPath:first.staging.path)) ?? []).reduce(Int64(0)) {
        $0 + (VoiceFiles.size(of:first.staging.appendingPathComponent($1)) ?? 0)
    }
    print("Interrupted after \(Int((now()-started)*1000)) ms with \(partial) bytes staged; nothing installed:",!manager.fileExists(atPath:root.path))

    let resumed = now()
    let firstReport = Reports()
    let second = VoiceTransfer(root:root)
    try blocking {try await second.run {if firstReport.count == 0 {firstReport.add($0)}}}
    print("Second run reused what was staged and finished in \(Int((now()-resumed)*1000)) ms")
    precondition(VoiceFiles.installed(at:root))
    let bad = VoiceFiles.files.filter {!VoiceFiles.verify(root.appendingPathComponent($0.path),$0)}
    precondition(bad.isEmpty,"hash mismatch: \(bad.map(\.path))")
    print("PASS all \(VoiceFiles.files.count) files match their SHA-256; staging removed:",!manager.fileExists(atPath:second.staging.path))

    let offlineRoot = temporaryFolder("unreachable").appendingPathComponent("Models",isDirectory:true)
    let unreachable = VoiceTransfer(files:[VoiceFiles.files.last!],root:offlineRoot,delays:[0.2],
                                    remote:{_ in URL(string:"https://skydive-voice-offline.invalid/file")!})
    do {try blocking {try await unreachable.run {_ in}};fatalError("reached an invalid host")}
    catch let error as VoiceInstallError {print("Unreachable host:",error,"->",error.message)}
    StubProtocol.reset()
    StubProtocol.offline = true
    let offline = VoiceTransfer(files:[VoiceFiles.files.last!],root:offlineRoot,session:StubProtocol.session(),
                                remote:{_ in URL(string:"https://stub.test/x")!})
    do {try blocking {try await offline.run {_ in}};fatalError("offline succeeded")}
    catch let error as VoiceInstallError {print("No connection:",error,"->",error.message)}
    StubProtocol.reset()
    try? manager.removeItem(at:offlineRoot.deletingLastPathComponent())
}

/// REV-08: `download <folder>` never touches a folder that exists. A folder holding voice
/// files and a staged download, with its own permissions, comes out byte-identical.
func downloadRefusalTests() throws {
    let existing = temporaryFolder("existing")
    defer {try? FileManager.default.removeItem(at:existing)}
    for (path,text) in [("Models/kokoro-82m-coreml/ANE/sentinel.bin","MODEL"),(".Models.download/partial.bin","STAGED")] {
        let url = existing.appendingPathComponent(path)
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(text.utf8).write(to:url)
    }
    precondition(chmod(existing.path,0o755) == 0)
    let before = treeSnapshot(existing)
    let (home,_) = try scratchHome("download-home",marked:false)
    defer {try? FileManager.default.removeItem(at:home)}
    precondition(runChild(["download",existing.path],home:home) == 4,"an existing folder is refused")
    precondition(treeSnapshot(existing) == before,"its Models, staging and 0755 mode are unchanged")
    print("PASS download refuses an existing folder and leaves its files and permissions alone")
}

/// Waits (running the main loop) until an installer's background fingerprint check ended.
@MainActor func settle(_ installer:VoiceInstaller) {
    var waited = 0.0
    while installer.checking && waited < 10 {spin(0.02);waited += 0.02}
    precondition(!installer.checking,"the fingerprint check finished")
}
private func install(_ files:[VoiceFile],_ served:[String:Data],in root:URL) throws {
    for file in files {
        let url = root.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try served["/repo/"+file.path]!.write(to:url)
    }
}

/// REV-14 and Opus R2: a stamp only ever covers files reached without a link and exactly
/// the bytes that were hashed; a restore that changes every identity heals once, off the
/// main thread.
func stampSafetyTests() throws {
    let (files,served) = fakeFiles()
    let manager = FileManager.default
    // A seeded Models folder that is a link to matching files elsewhere: never stamped.
    let elsewhere = temporaryFolder("elsewhere").appendingPathComponent("Models",isDirectory:true)
    try install(files,served,in:elsewhere)
    let parent = temporaryFolder("linked")
    let linked = parent.appendingPathComponent("Models",isDirectory:true)
    try manager.createSymbolicLink(at:linked,withDestinationURL:elsewhere)
    precondition(VoiceFiles.complete(at:linked,files:files) && !VoiceFiles.verifyInstall(at:linked,files:files),"a linked root is refused")
    precondition(!manager.fileExists(atPath:elsewhere.appendingPathComponent(VoiceFiles.stampName).path),"no stamp lands behind the link")
    // A link deeper down (one of the root's own folders) is refused too.
    try manager.removeItem(at:linked)
    try manager.createDirectory(at:linked,withIntermediateDirectories:true)
    try install(files.filter {!$0.path.hasPrefix("a/")},served,in:linked)
    try manager.createSymbolicLink(at:linked.appendingPathComponent("a"),withDestinationURL:elsewhere.appendingPathComponent("a"))
    precondition(VoiceFiles.complete(at:linked,files:files) && !VoiceFiles.verifyInstall(at:linked,files:files),"a linked inner folder is refused")
    try manager.removeItem(at:parent)
    try manager.removeItem(at:elsewhere.deletingLastPathComponent())

    // A staged file changed after it was checked, keeping its size: never published or
    // stamped; the next run fetches it again.
    StubProtocol.reset()
    StubProtocol.files = served
    let folder = temporaryFolder("mutated")
    let root = folder.appendingPathComponent("Models",isDirectory:true)
    let transfer = stubTransfer(files,root:root)
    transfer.beforeInstall = { staging in
        let url = staging.appendingPathComponent("small.txt")
        var data = try! Data(contentsOf:url)
        data[3] ^= 0xFF
        let handle = try! FileHandle(forWritingTo:url)
        try! handle.write(contentsOf:data)
        try! handle.close()
    }
    expectFailure(.damaged) {try await transfer.run {_ in}}
    precondition(!manager.fileExists(atPath:root.path),"nothing published")
    StubProtocol.requests = []
    try blocking {try await stubTransfer(files,root:root).run {_ in}}
    precondition(VoiceFiles.installed(at:root,files:files) && StubProtocol.requests.map(\.path) == ["/repo/small.txt"],"refetched")

    // Opus R2: a restore keeps the bytes but changes every file's change time (chmod to the
    // same mode stands in). Not installed until checked; the worker-load path and the
    // installer check once, off the main thread, and stamp again.
    for file in files {
        let path = root.appendingPathComponent(file.path).path
        precondition(chmod(path,0o600) == 0)
    }
    precondition(VoiceFiles.complete(at:root,files:files) && !VoiceFiles.installed(at:root,files:files),"identities changed")
    let readyOffMain = DispatchSemaphore(value:0)
    let healed = Flag()
    DispatchQueue.global().async {healed.value = VoiceFiles.ready(at:root,files:files);readyOffMain.signal()}
    readyOffMain.wait()
    precondition(healed.value && VoiceFiles.installed(at:root,files:files),"checked once and stamped again")
    try manager.removeItem(at:folder)

    // The installer's refresh hashes off the main thread, for the real manifest's layout.
    try MainActor.assumeIsolated {
        let seeded = temporaryFolder("restored").appendingPathComponent("Models",isDirectory:true)
        try manager.createDirectory(at:seeded,withIntermediateDirectories:true)
        for file in VoiceFiles.files {
            let url = seeded.appendingPathComponent(file.path)
            try manager.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            precondition(manager.createFile(atPath:url.path,contents:nil))
            let handle = try FileHandle(forWritingTo:url)
            try handle.truncate(atOffset:UInt64(file.size))
            try handle.close()
        }
        let before = VoiceFiles.hashesOnMain
        StubProtocol.reset()
        let installer = VoiceInstaller(root:seeded,makeTransfer:{ _ in stubTransfer(VoiceFiles.files,root:seeded)})
        precondition(installer.checking && !installer.installed)
        settle(installer)
        precondition(VoiceFiles.hashesOnMain == before,"no fingerprint check on the main thread")
        // Neon round 3: the placeholders failed their check. The Voice step's refresh every
        // second shows that at once and starts no check again (no flicker, Download stays).
        precondition(installer.phase == .failed(VoiceInstaller.damaged) && VoiceFiles.knownFailed(at:seeded))
        for _ in 0..<3 {
            installer.refresh()
            precondition(!installer.checking && installer.phase == .failed(VoiceInstaller.damaged),"no new check for the same files")
        }
        // One file changes: a new check runs; a Download click during it starts the download.
        let changed = seeded.appendingPathComponent(VoiceFiles.files[0].path)
        let handle = try FileHandle(forWritingTo:changed)
        try handle.write(contentsOf:Data([1]))
        try handle.close()
        installer.refresh()
        precondition(installer.checking && !VoiceFiles.knownFailed(at:seeded),"changed files are checked again")
        installer.install()
        precondition(!installer.checking && installer.phase == .installing,"the click during the check is not dropped")
        installer.cancel()
        var waited = 0.0
        while installer.working && waited < 10 {spin(0.02);waited += 0.02}
        precondition(!installer.working)
        // Neon audio 3: a repair download that fails says why, and the next refresh keeps it.
        settle(installer)
        precondition(installer.phase == .failed(VoiceInstaller.damaged) && VoiceFiles.knownFailed(at:seeded))
        StubProtocol.offline = true
        installer.install()
        waited = 0
        while installer.working && waited < 10 {spin(0.02);waited += 0.02}
        let reason = installer.failure
        precondition(reason != nil && reason != VoiceInstaller.damaged,"the download's own failure shows: \(reason ?? "none")")
        installer.refresh()
        precondition(installer.failure == reason,"a refresh keeps it")
        StubProtocol.offline = false
        try manager.removeItem(at:seeded.deletingLastPathComponent())
    }
    // Neon round 3: two stamp writes at once (the worker's load and the installer's check
    // after a restore) both succeed and leave one valid stamp, no temporary files.
    let (files2,served2) = fakeFiles()
    let parallel = temporaryFolder("parallel").appendingPathComponent("Models",isDirectory:true)
    try install(files2,served2,in:parallel)
    precondition(VoiceFiles.verifyInstall(at:parallel,files:files2))
    let failures = Flag()
    DispatchQueue.concurrentPerform(iterations:40) { _ in
        if (try? VoiceFiles.writeStamp(parallel,files2)) == nil {failures.value = true}
    }
    precondition(!failures.value && VoiceFiles.installed(at:parallel,files:files2),"every concurrent stamp write succeeds")
    // Neon audio 7: intact files whose stamp cannot be written now (a full disk, here a folder
    // without write access) are not remembered as damaged; the next check succeeds.
    try manager.removeItem(at:parallel.appendingPathComponent(VoiceFiles.stampName))
    precondition(chmod(parallel.path,0o500) == 0)
    precondition(!VoiceFiles.verifyInstall(at:parallel,files:files2) && !VoiceFiles.knownFailed(at:parallel,files:files2),"not remembered as damaged")
    precondition(chmod(parallel.path,0o700) == 0)
    precondition(VoiceFiles.verifyInstall(at:parallel,files:files2),"checked again once the stamp can be written")
    let leftovers = try manager.contentsOfDirectory(atPath:parallel.path).filter {$0.hasPrefix(VoiceFiles.stampName + ".tmp")}
    precondition(leftovers.isEmpty,"no temporary stamp files: \(leftovers)")
    try manager.removeItem(at:parallel.deletingLastPathComponent())
    StubProtocol.reset()
    print("PASS voice stamps: linked roots and folders refused, a staged file changed after its check never published, a restore heals once off the main thread, a known failure is not checked again, Download during a check starts, concurrent stamps")
}

/// REV-13: Remove data during a download. The transfer stops and has ended before the
/// folder goes; nothing recreates it, no late completion reports back or warms the voice.
func removalDuringDownloadTests() throws {
    let (files,served) = fakeFiles()
    StubProtocol.reset()
    StubProtocol.files = served
    StubProtocol.pause = 0.05
    let home = temporaryFolder("removal")
    let support = home.appendingPathComponent("Skydive Voice",isDirectory:true)
    let root = support.appendingPathComponent("Models",isDirectory:true)
    try FileManager.default.createDirectory(at:support,withIntermediateDirectories:true)
    MainActor.assumeIsolated {
        // Neon audio 4: a finished install unloads the worker before the new files warm up.
        let fresh = temporaryFolder("repair").appendingPathComponent("Models",isDirectory:true)
        let repair = VoiceInstaller(root:fresh,makeTransfer:{stubTransfer(files,root:fresh,sources:$0)})
        var order:[String] = []
        repair.willRemove = {order.append("unload")}
        repair.didInstall = {order.append("warm")}
        repair.install()
        var finished = 0.0
        while repair.working && finished < 10 {spin(0.02);finished += 0.02}
        precondition(order == ["unload","warm"],"unload before warm: \(order)")
        try? FileManager.default.removeItem(at:fresh.deletingLastPathComponent())
        let installer = VoiceInstaller(root:root,makeTransfer:{stubTransfer(files,root:root,sources:$0)})
        var installed = 0
        installer.didInstall = {installed += 1}
        installer.install()
        precondition(installer.working)
        spin(0.12)
        let done = Flag()
        Task { @MainActor in
            await installer.stopForRemoval()
            done.value = true
        }
        var waited = 0.0
        while !done.value && waited < 10 {spin(0.02);waited += 0.02}
        precondition(done.value,"the download stopped")
        let (defaults,cleanup) = scratchDefaults()
        defer {cleanup()}
        let outcome = DataRemoval.run(defaults:defaults,domain:nil,folder:support,removeLoginItem:{true})
        precondition(outcome == .removed)
        installer.install() // refused while the removal runs
        spin(0.5)
        precondition(!FileManager.default.fileExists(atPath:support.path),"nothing recreated the folder")
        precondition(installed == 0 && !installer.installed && !installer.working,"no late completion")
        installer.finishRemoval()
        precondition(installer.phase == .missing)
    }
    StubProtocol.reset()
    try FileManager.default.removeItem(at:home)
    print("PASS Remove data during a download: the transfer ends first, nothing comes back, no late completion")
}
final class Flag:@unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value:Bool {
        get {lock.withLock {stored}}
        set {lock.withLock {stored = newValue}}
    }
}

