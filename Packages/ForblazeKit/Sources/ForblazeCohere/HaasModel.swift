import Foundation
import ForblazeApplication
@preconcurrency import HaasCoreML

@MainActor public final class HaasModel: LocalSpeechModel {
    private let engine = HaasRecognizer()
    public var recognizer: any StreamingRecognizer { engine }

    public init() {
        super.init(assets: .haas, loader: engine)
    }
}

actor HaasRecognizer: SpeechModelLoader, StreamingRecognizer {
    private var model: HaasTranscriber?
    private var busy = false

    func load(from directory: URL) async throws {
        let loaded = try await HaasTranscriber.load(directory: directory, computeUnits: .cpuAndGPU)
        try Task.checkCancellation()
        try await loaded.prepare(streaming: true)
        try Task.checkCancellation()
        model = loaded
    }

    func close() { model = nil }

    func recognize(_ audio: AsyncThrowingStream<[Float], Error>, terms: [String],
                   preview: @Sendable (String, Int) async -> Void) async throws -> String {
        // step の中断中も、同じエンコーダーを別の録音に貸さない。
        guard let model, !busy else { throw CocoaError(.fileReadUnknown) }
        busy = true
        defer { busy = false }
        let vocabulary = terms.isEmpty ? nil : try Vocabulary(terms.map { ($0, []) })
        let stream = try model.makeStreamSession(mode: "verbatim", vocabulary: vocabulary)
        var count = 0
        var latest = ""
        for try await samples in audio {
            try Task.checkCancellation()
            try stream.push(samples)
            count += samples.count
            while stream.ready {
                try Task.checkCancellation()
                try await stream.step()
                let text = stream.text
                if text != latest {
                    latest = text
                    await preview(text, count)
                }
            }
        }
        try Task.checkCancellation()
        return try await stream.flush()
    }
}
