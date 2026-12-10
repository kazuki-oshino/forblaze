import Darwin
import FluidAudio
import Foundation
import Synchronization

actor SpeechCPPRecognizer: CohereTranscribing {
    private let executable: URL?
    private let modelFilename: String
    private var model: URL?
    private var worker: SpeechCPPWorker?
    private var transcribing = false

    init(executable: URL?, modelFilename: String) {
        self.executable = executable
        self.modelFilename = modelFilename
    }

    func load(from directory: URL) async throws {
        close()
        let model = directory.appending(path: modelFilename)
        try await start(model: model)
        self.model = model
    }

    func transcribe(_ samples: [Float], clean: Bool = false) async throws -> String {
        guard let model, !transcribing else { throw CocoaError(.fileReadUnknown) }
        if samples.isEmpty || CoherePipeline.isEffectivelySilent(samples[...]) { return "" }
        transcribing = true
        defer { transcribing = false }

        do {
            if worker?.isRunning != true { try await start(model: model) }
            guard let worker else { throw CancellationError() }
            return try await withTaskCancellationHandler {
                try await worker.transcribe(samples, clean: clean)
            } onCancel: {
                worker.stop()
            }
        } catch {
            worker?.stop()
            worker = nil
            try Task.checkCancellation()
            throw error
        }
    }

    func close() {
        worker?.stop()
        worker = nil
        model = nil
    }

    private func start(model: URL) async throws {
        try Task.checkCancellation()
        guard let executable else { throw CocoaError(.executableNotLoadable) }
        let worker = try SpeechCPPWorker(executable: executable, model: model)
        do {
            try await withTaskCancellationHandler {
                try await worker.waitUntilReady()
            } onCancel: {
                worker.stop()
            }
            try Task.checkCancellation()
            self.worker = worker
        } catch {
            worker.stop()
            try Task.checkCancellation()
            throw error
        }
    }
}

private struct SpeechCPPWorker: Sendable {
    private let process: Process
    private let input: FileHandle
    private let replies: AsyncThrowingStream<Data, any Error>

    var isRunning: Bool { process.isRunning }

    init(executable: URL, model: URL) throws {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["worker", model.path, "--device", "gpu"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try process.run()
        self.process = process
        self.input = input.fileHandleForWriting
        self.replies = Self.readLines(from: output.fileHandleForReading)
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    func waitUntilReady() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await line in replies {
                    guard try JSONDecoder().decode(SpeechCPPReply.self, from: line).isReady else {
                        throw CocoaError(.executableNotLoadable)
                    }
                    return
                }
                throw CocoaError(.executableNotLoadable)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(90))
                throw CocoaError(.executableNotLoadable)
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    @concurrent func transcribe(_ samples: [Float], clean: Bool) async throws -> String {
        let id = UUID().uuidString
        let chunkSize = 64_000
        for (sequence, offset) in stride(from: 0, to: samples.count, by: chunkSize).enumerated() {
            try Task.checkCancellation()
            let chunk = samples[offset..<min(offset + chunkSize, samples.count)]
            let pcm = chunk.map { sample -> Int16 in
                guard sample.isFinite else { return 0 }
                let normalized = min(1, max(-1, sample))
                return Int16((normalized * 32767).rounded()).littleEndian
            }
            let base64 = pcm.withUnsafeBytes { Data($0).base64EncodedString() }
            try send(["type": "chunk", "id": id, "seq": sequence, "pcm": base64])
        }
        try send(["type": "transcribe", "id": id, "sample_rate": 16_000,
                  "language": "ja", "transcript_mode": clean ? "clean" : "verbatim"])

        let decoder = JSONDecoder()
        for try await line in replies {
            try Task.checkCancellation()
            let reply = try decoder.decode(SpeechCPPReply.self, from: line)
            if reply.type == "progress", reply.id == id { continue }
            return try reply.confirmedText(request: id)
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    private func send(_ message: [String: Any]) throws {
        var line = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        line.append(10)
        try input.write(contentsOf: line)
    }

    private static func readLines(from output: FileHandle) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(64))
        let pending = Mutex(Data())
        output.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                continuation.finish()
                return
            }
            let failed = pending.withLock { buffer in
                buffer.append(data)
                while let newline = buffer.firstIndex(of: 10) {
                    if case .dropped = continuation.yield(Data(buffer[..<newline])) { return true }
                    buffer.removeFirst(newline - buffer.startIndex + 1)
                }
                return buffer.count > 4 * 1024 * 1024
            }
            if failed {
                handle.readabilityHandler = nil
                continuation.finish(throwing: CocoaError(.fileReadCorruptFile))
            }
        }
        return stream
    }
}
