// Build: swiftc -O -wmo Sources/{AppSupport,Bubbles,Capture,Kokoro,State,VoiceFiles,VoiceManifest}.swift \
//   Worker/Sources/VoiceProtocol/WorkerProtocol.swift Tools/Profile.swift -o .build/profile
import AppKit
import Foundation
func cpuTime() -> Double { Double(clock()) / Double(CLOCKS_PER_SEC) }
@main struct Profile {
    static func main() throws {
        let width=5120,height=2880
        let ctx=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        let blank=ctx.makeImage()!
        ctx.setFillColor(CGColor.white)
        ctx.fill(CGRect(x:400,y:200,width:600,height:56))
        let small=ctx.makeImage()!
        for (name,im) in [("empty",blank),("one bubble",small)] {
            _ = try BubbleReader.regions(im)
            let begin=cpuTime()
            var sum=0
            for _ in 0..<100 { sum += try autoreleasepool { try BubbleReader.regions(im).count } }
            print(name,sum,"regions. ms CPU/scan",(cpuTime()-begin)*10)
        }
        if CommandLine.arguments.contains("voice") {
            let engine=toolKokoro()
            defer {engine.close()}
            try engine.load()
            _ = try engine.synthesize("The sky is blue.")
            print("Worker warm")
            Thread.sleep(forTimeInterval:8)
        }
    }
}

/// The worker inside a built app (SKYDIVE_VOICE_APP, default .build/Skydive Voice.app) and voice
/// files from SKYDIVE_VOICE_MODELS or the installed location.
func toolKokoro() -> Kokoro {
    let env = ProcessInfo.processInfo.environment
    let app = URL(fileURLWithPath: env["SKYDIVE_VOICE_APP"] ?? ".build/Skydive Voice.app")
    let models = env["SKYDIVE_VOICE_MODELS"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? VoiceFiles.root
    return Kokoro(helper: app.appendingPathComponent("Contents/Helpers/SkydiveVoiceWorker"), root: models,
                  team: WorkerIdentity.team(at: app))
}
