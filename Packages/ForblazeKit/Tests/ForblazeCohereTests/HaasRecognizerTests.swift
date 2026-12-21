import Foundation
import Testing
@testable import ForblazeCohere

private actor PreviewLog {
    var values: [String] = []
    func append(_ text: String) { values.append(text) }
}

struct HaasRecognizerTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FORBLAZE_HAAS_TEST_PCM"] != nil),
          .timeLimit(.minutes(3)))
    func recognizesSyntheticSpeech() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FORBLAZE_HAAS_TEST_PCM"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let samples = data.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Float($0) / 32768 } }
        let assets = CohereModelAssets.haas
        try #require(assets.installed)
        let engine = HaasRecognizer()
        try await engine.load(from: assets.directory)
        let log = PreviewLog()
        let audio = AsyncThrowingStream<[Float], Error>.makeStream()
        for i in stride(from: 0, to: samples.count, by: 320) {
            audio.continuation.yield(Array(samples[i..<min(samples.count, i + 320)]))
        }
        audio.continuation.finish()
        let final = try await engine.recognize(audio.stream, terms: []) { text, _ in
            await log.append(text)
        }
        let previews = await log.values
        #expect(previews.contains { !$0.isEmpty && $0 != final })
        #expect(final.contains("会議"))
        #expect(final.contains("テストしています"))
        await engine.close()
    }
}

private actor LoaderProbe: SpeechModelLoader {
    func load(from directory: URL) {}
    func close() {}
}

@MainActor struct HaasPreparationTests {
    @Test(.enabled(if: CohereModelAssets.haas.installed)) func reselectingAfterUnloadCanPrepareAgain() async throws {
        let model = LocalSpeechModel(assets: .haas, loader: LoaderProbe())
        model.prepareIfInstalled()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.status == .preparing && ContinuousClock.now < deadline { await Task.yield() }
        #expect(model.status == .installed)
        model.unload()
        model.prepareIfInstalled()
        while model.status == .preparing && ContinuousClock.now < deadline { await Task.yield() }
        #expect(model.status == .installed)
        await model.close()
    }
}
