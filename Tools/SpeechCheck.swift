// Build: swiftc -O -wmo Sources/{AppSupport,Audio,Bubbles,Capture,Kokoro,State,VoiceFiles,VoiceManifest}.swift \
//   Worker/Sources/VoiceProtocol/WorkerProtocol.swift Tools/SpeechCheck.swift -o .build/speechCheck
import Foundation

// No recording or playback. Exercise the real model with fixed examples only.
@main struct SpeechCheck {
    static func main() throws {
        let model = toolKokoro()
        defer { model.close() }
        try model.load()
        _ = try model.synthesize("Ready.")
        let examples = [
            "Yes. Ask Dr. Rivera. She can confirm it tomorrow.",
            "The morning train leaves at 9:30. It takes about forty minutes to get there.",
            "The total is 12.75 dollars. Would you like the breakdown?",
            "You're in the right place. The second button on the left opens the panel where you can change your preferences.",
            "Which of the two documents would you like to use?",
            "The U.S. example is on page four. There's another example on page eight."
        ]
        var first = [Double](), tails = [(Double,Double)]()
        for text in examples {
            let chunks = segments(text)
            precondition(chunks.joined(separator:" ") == text)
            let start = now()
            let firstFrames = try model.synthesize(chunks[0])
            let ready = now()
            first.append(ready - start)
            if chunks.count == 2 {
                _ = try model.synthesize(chunks[1])
                tails.append((Double(firstFrames.count) / 24000, now()-ready))
            }
        }
        print("Cases", first.count, "first PCM range in ms", Int(first.min()!*1000), Int(first.max()!*1000))
        for rate in [1.0,1.5,3.0] {
            let margins = tails.map {$0.0 / rate - $0.1}
            print("Two-part replies", margins.count, "minimum buffer margin ms at",rate, Int(margins.min()!*1000))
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
