import Darwin
import Foundation
import FluidAudio
import VoiceProtocol

// Skydive Voice's speech worker. The app starts it with stdin and stdout as pipes,
// speaks docs/PROTOCOL.md over them and ends it by closing stdin or terminating it.
// Nothing here writes speech text anywhere but the reply frame.

/// Reads whole frames from stdin with blocking reads on its own thread.
final class FrameReader: @unchecked Sendable {
    private let handle = FileHandle.standardInput
    private let queue = DispatchQueue(label: "SkydiveVoiceWorker.stdin")

    func next() async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readFrame()) }
        }
    }

    /// Nil at end of input or on a malformed length; both end the session.
    private func readFrame() -> Data? {
        guard let prefix = exactly(4), let count = WorkerFraming.length(prefix) else { return nil }
        return exactly(count)
    }

    private func exactly(_ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
            guard let part = try? handle.read(upToCount: min(count - data.count, 1 << 16)), !part.isEmpty else { return nil }
            data.append(part)
        }
        return data
    }
}

final class FrameWriter: @unchecked Sendable {
    private let handle: FileHandle
    init(fileDescriptor: Int32) { handle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: true) }

    /// False once the app has stopped reading.
    func send(_ message: WorkerMessage) -> Bool {
        guard let frame = try? WorkerFraming.encode(message) else { return false }
        do { try handle.write(contentsOf: frame); return true } catch { return false }
    }
}

enum Server {
    static let engineName = "FluidAudio 0.15.6 Kokoro-82M"

    static func run(reader: FrameReader, writer: FrameWriter) async {
        let engine = VoiceEngine()
        // The first frame must be hello. Anything else, or no common version, ends the session.
        guard let first = await reader.next(), let hello = try? WorkerFraming.decode(first), hello.type == .hello,
              let low = hello.minVersion, let high = hello.maxVersion else {
            _ = writer.send(.failure(WorkerMessage.Code.badRequest))
            return
        }
        guard let version = WorkerProtocol.negotiate(min: low, max: high) else {
            var refusal = WorkerMessage.failure(WorkerMessage.Code.unsupportedVersion)
            refusal.minVersion = WorkerProtocol.minVersion
            refusal.maxVersion = WorkerProtocol.maxVersion
            _ = writer.send(refusal)
            return
        }
        var reply = WorkerMessage(type: .hello)
        reply.version = version
        reply.engine = engineName
        reply.voices = [WorkerProtocol.voice]
        guard writer.send(reply) else { return }

        while let frame = await reader.next() {
            guard let request = try? WorkerFraming.decode(frame), let id = request.id else {
                _ = writer.send(.failure(WorkerMessage.Code.badRequest))
                break
            }
            guard writer.send(await answer(request, id: id, engine: engine)) else { break }
        }
        await engine.unload()
    }

    private static func answer(_ request: WorkerMessage, id: UUID, engine: VoiceEngine) async -> WorkerMessage {
        switch request.type {
        case .load:
            guard let path = request.modelDirectory, path.hasPrefix("/"), path.utf8.count <= 4_096,
                  request.voice == WorkerProtocol.voice else {
                return .failure(WorkerMessage.Code.badRequest, id: id)
            }
            do {
                try await engine.load(directory: URL(fileURLWithPath: path, isDirectory: true))
                return WorkerMessage(type: .loaded, id: id)
            } catch EngineFailure.modelMissing {
                return .failure(WorkerMessage.Code.modelMissing, id: id)
            } catch {
                return .failure(WorkerMessage.Code.loadFailed, id: id)
            }
        case .synthesize:
            guard let text = request.text, (1...WorkerProtocol.maxTextLength).contains(text.count),
                  request.voice == WorkerProtocol.voice else {
                return .failure(WorkerMessage.Code.badRequest, id: id)
            }
            do {
                return .audio(id: id, samples: try await engine.synthesize(text))
            } catch EngineFailure.notReady {
                return .failure(WorkerMessage.Code.notReady, id: id)
            } catch {
                return .failure(WorkerMessage.Code.synthesisFailed, id: id)
            }
        default:
            return .failure(WorkerMessage.Code.badRequest, id: id)
        }
    }
}

@main
struct SkydiveVoiceWorker {
    static func main() async {
        // Every file the worker needs is installed by the app. Never fetch anything.
        ModelHub.offlineMode = true
        // Replies use a private copy of stdout. Anything a library prints goes to
        // stderr instead, which the app discards, so it can never corrupt a frame.
        let replies = dup(STDOUT_FILENO)
        // Never inherited by anything a framework might spawn.
        _ = fcntl(replies, F_SETFD, FD_CLOEXEC)
        guard replies >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { exit(70) }
        _ = fcntl(replies, F_SETNOSIGPIPE, 1)
        signal(SIGPIPE, SIG_IGN)
        // Never outlive the app.
        let parent = getppid()
        guard parent > 1 else { exit(0) }
        let watcher = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global(qos: .utility))
        watcher.setEventHandler { _exit(0) }
        watcher.resume()
        guard getppid() == parent else { exit(0) }
        await Server.run(reader: FrameReader(), writer: FrameWriter(fileDescriptor: replies))
        watcher.cancel()
        exit(0)
    }
}
