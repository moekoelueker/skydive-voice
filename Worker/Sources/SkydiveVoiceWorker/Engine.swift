import Foundation
import FluidAudio
import VoiceProtocol

enum EngineFailure: Error { case modelMissing, loadFailed, notReady, synthesisFailed }

/// Kokoro-82M through FluidAudio's seven-stage Core ML chain with the English
/// af_heart voice. One request runs at a time; the server awaits each reply.
actor VoiceEngine {
    private var manager: KokoroAneManager?
    private var loadedDirectory: URL?
    private var inflections = Inflections(base: [:])

    /// The Hugging Face repository folder FluidAudio nests under the model directory.
    static let chainFolder = "kokoro-82m-coreml/ANE"
    static let chainFiles: [String] = {
        let stages = ["Albert", "Alignment", "Noise_v2", "PostAlbert", "Prosody", "Tail", "Vocoder"]
        let parts = ["coremldata.bin", "model.mil", "weights/weight.bin"]
        return stages.flatMap { stage in parts.map { "Kokoro\(stage).mlmodelc/\($0)" } } + ["af_heart.bin", "vocab.json"]
    }()
    /// FluidAudio reads its English G2P model and lexicon from ~/.cache/fluidaudio,
    /// whatever directory the chain uses. The app points this process's home into the
    /// model directory with CFFIXED_USER_HOME, so these live there too.
    static let sharedFiles: [String] = ["G2PEncoder", "G2PDecoder"].flatMap { model in
        ["coremldata.bin", "model.mil", "weights/weight.bin"].map { "\(model).mlmodelc/\($0)" }
    } + ["g2p_vocab.json", "us_lexicon_cache.json"]

    static func sharedDirectory() throws -> URL {
        try TtsCacheDirectory.ensure().appendingPathComponent("Models/kokoro", isDirectory: true)
    }

    /// Offline mode is on, so a missing file would otherwise surface as a vague
    /// failure, or for the lexicon as silently worse pronunciation.
    static func complete(_ directory: URL) -> Bool {
        guard let shared = try? sharedDirectory() else { return false }
        let chain = directory.appendingPathComponent(chainFolder, isDirectory: true)
        return chainFiles.allSatisfy { nonEmpty(chain.appendingPathComponent($0)) }
            && sharedFiles.allSatisfy { nonEmpty(shared.appendingPathComponent($0)) }
    }

    private static func nonEmpty(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }

    func load(directory: URL) async throws {
        if manager != nil, loadedDirectory == directory { return }
        await unload()
        guard Self.complete(directory), let shared = try? Self.sharedDirectory() else { throw EngineFailure.modelMissing }
        let created = KokoroAneManager(variant: .english, defaultVoice: WorkerProtocol.voice,
                                       directory: directory, computeUnits: .default)
        // The 10 MB lexicon decodes beside the seven model loads rather than after them.
        let lexicon = shared.appendingPathComponent("us_lexicon_cache.json")
        let decoding = Task.detached(priority: .userInitiated) { Inflections.baseForms(from: lexicon) }
        do {
            try await created.initialize()
        } catch {
            decoding.cancel()
            await created.cleanup()
            throw EngineFailure.loadFailed
        }
        manager = created
        loadedDirectory = directory
        inflections = Inflections(base: await decoding.value)
    }

    func synthesize(_ text: String) async throws -> [Float] {
        guard let manager else { throw EngineFailure.notReady }
        if let entries = inflections.update(for: text) { await manager.setEnglishCustomLexicon(entries) }
        let result: KokoroAneSynthesisResult
        do {
            // Speed stays 1.0. The app changes speed with its own time-pitch unit.
            result = try await manager.synthesizeDetailed(text: text, voice: WorkerProtocol.voice, speed: 1.0)
        } catch {
            throw EngineFailure.synthesisFailed
        }
        let samples = result.samples
        guard result.sampleRate == WorkerProtocol.sampleRate, !samples.isEmpty,
              samples.count <= WorkerProtocol.maxFrames, samples.allSatisfy(\.isFinite) else {
            throw EngineFailure.synthesisFailed
        }
        return samples
    }

    func unload() async {
        guard let manager else { return }
        await manager.cleanup()
        self.manager = nil
        loadedDirectory = nil
        inflections = Inflections(base: [:])
    }
}
