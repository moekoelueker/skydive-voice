import Foundation

// The app and its voice worker talk through this file only. It is compiled into the
// worker as the VoiceProtocol module and directly into the app by build.sh.
// docs/PROTOCOL.md describes the wire format. Speech text only ever travels in a
// synthesize frame on stdin: never in argv, the environment or a log.

public enum WorkerProtocol {
    /// Protocol versions this build speaks. The app offers its range in hello and
    /// the worker answers with the highest version both sides support.
    public static let minVersion = 1
    public static let maxVersion = 1
    /// One frame, length prefix excluded. A 60 s reply is about 7.7 MB of base64.
    public static let maxFrameBytes = 8 * 1_024 * 1_024
    public static let sampleRate = 24_000
    public static let maxFrames = sampleRate * 60
    public static let maxTextLength = 500
    public static let voice = "af_heart"

    /// The version to use, or nil when the two ranges do not overlap.
    public static func negotiate(min hostMin: Int, max hostMax: Int,
                                 workerMin: Int = minVersion, workerMax: Int = maxVersion) -> Int? {
        let low = Swift.max(hostMin, workerMin), high = Swift.min(hostMax, workerMax)
        return low <= high ? high : nil
    }
}

/// Every frame is one JSON object with a `type`. Fields not used by a type stay absent.
public struct WorkerMessage: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case hello, load, loaded, synthesize, audio, error
    }
    /// Error codes. Kept as strings so a newer worker's code still decodes.
    public enum Code {
        public static let unsupportedVersion = "unsupportedVersion"
        public static let badRequest = "badRequest"
        public static let notReady = "notReady"
        public static let modelMissing = "modelMissing"
        public static let loadFailed = "loadFailed"
        public static let synthesisFailed = "synthesisFailed"
    }

    public var type: Kind
    public var id: UUID?
    // hello
    public var minVersion: Int?
    public var maxVersion: Int?
    public var version: Int?
    public var engine: String?
    public var voices: [String]?
    // load and synthesize
    public var modelDirectory: String?
    public var voice: String?
    public var text: String?
    // audio
    public var sampleRate: Int?
    public var frames: Int?
    public var pcm: Data?
    // error
    public var code: String?

    public init(type: Kind, id: UUID? = nil) {
        self.type = type
        self.id = id
    }

    public static func hello(min: Int = WorkerProtocol.minVersion, max: Int = WorkerProtocol.maxVersion) -> WorkerMessage {
        var message = WorkerMessage(type: .hello)
        message.minVersion = min
        message.maxVersion = max
        return message
    }
    public static func load(id: UUID, directory: String) -> WorkerMessage {
        var message = WorkerMessage(type: .load, id: id)
        message.modelDirectory = directory
        message.voice = WorkerProtocol.voice
        return message
    }
    public static func synthesize(id: UUID, text: String) -> WorkerMessage {
        var message = WorkerMessage(type: .synthesize, id: id)
        message.text = text
        message.voice = WorkerProtocol.voice
        return message
    }
    public static func failure(_ code: String, id: UUID? = nil) -> WorkerMessage {
        var message = WorkerMessage(type: .error, id: id)
        message.code = code
        return message
    }
    /// 24 kHz mono Float32 samples, little endian.
    public static func audio(id: UUID, samples: [Float]) -> WorkerMessage {
        var message = WorkerMessage(type: .audio, id: id)
        message.sampleRate = WorkerProtocol.sampleRate
        message.frames = samples.count
        var pcm = Data(count: samples.count * 4)
        pcm.withUnsafeMutableBytes { raw in
            for (i, sample) in samples.enumerated() {
                raw.storeBytes(of: sample.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
            }
        }
        message.pcm = pcm
        return message
    }

    /// The samples of an audio frame whose rate, count and byte size agree, else nil.
    /// Callers still check the values themselves.
    public func samples() -> [Float]? {
        guard type == .audio, sampleRate == WorkerProtocol.sampleRate, let frames,
              (1...WorkerProtocol.maxFrames).contains(frames), let pcm, pcm.count == frames * 4 else { return nil }
        return pcm.withUnsafeBytes { raw in
            (0..<frames).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
    }
}

/// A frame is a 4-byte big-endian length followed by that many bytes of UTF-8 JSON.
public enum WorkerFraming {
    public enum Failure: Error { case invalidLength, invalidMessage }

    public static func encode(_ message: WorkerMessage) throws -> Data {
        let encoder = JSONEncoder()
        // Base64 PCM is full of "/"; escaping each one would push long replies past the limit.
        encoder.outputFormatting = .withoutEscapingSlashes
        let body = try encoder.encode(message)
        guard (1...WorkerProtocol.maxFrameBytes).contains(body.count) else { throw Failure.invalidLength }
        var length = UInt32(body.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(body)
        return frame
    }

    /// The body length announced by a 4-byte prefix, or nil when it is out of range.
    public static func length(_ prefix: Data) -> Int? {
        guard prefix.count == 4 else { return nil }
        let count = prefix.reduce(0) { ($0 << 8) | Int($1) }
        return (1...WorkerProtocol.maxFrameBytes).contains(count) ? count : nil
    }

    public static func decode(_ body: Data) throws -> WorkerMessage {
        do { return try JSONDecoder().decode(WorkerMessage.self, from: body) }
        catch { throw Failure.invalidMessage }
    }
}
