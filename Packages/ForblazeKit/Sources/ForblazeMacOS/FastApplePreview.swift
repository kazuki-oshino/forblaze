import Foundation
import Speech
import ForblazeCore

@MainActor final class FastApplePreview {
    private let frames=AsyncStream<AudioSamples>.makeStream(bufferingPolicy:.bufferingOldest(32))
    private var task:Task<Void,Never>?
    private var analyzerInput:AsyncStream<AnalyzerInput>.Continuation?
    var audioStreams:Int {(task == nil ? 0 : 1)+(analyzerInput == nil ? 0 : 1)}

    init(vocabulary:RecognitionVocabulary,receive:@escaping @MainActor (SpeechTranscriber.Result) throws -> Void) {
        task=Task { [weak self] in await self?.run(vocabulary:vocabulary,receive:receive) }
    }

    func feed(_ frame:AudioSamples) {
        if case .dropped=frames.continuation.yield(frame) {cancel()}
    }

    func cancel() {
        frames.continuation.finish()
        task?.cancel()
    }

    func waitForRelease() async {await task?.value}

    private func run(vocabulary:RecognitionVocabulary,receive:@MainActor (SpeechTranscriber.Result) throws -> Void) async {
        defer {frames.continuation.finish();analyzerInput=nil;task=nil}
        let module=SpeechTranscriber(locale:Locale(identifier:"ja-JP"),preset:.timeIndexedProgressiveTranscription)
        guard !Task.isCancelled,await AssetInventory.status(forModules:[module]) == .installed,
              let format=await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:[module]),
              !Task.isCancelled,let converter=try? AudioConversion(target:AudioFormatDescription(format)) else {return}
        let analyzer=SpeechAnalyzer(modules:[module])
        let input=AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy:.bufferingOldest(32))
        analyzerInput=input.continuation
        let feeder=Task { [frames] in
            do {
                for await frame in frames.stream {
                    try Task.checkCancellation()
                    if let converted=try await converter.convert(frame) {
                        guard case .enqueued=input.continuation.yield(converted) else {break}
                    }
                }
            } catch {}
            input.continuation.finish()
            await analyzer.cancelAndFinishNow()
        }
        await withTaskCancellationHandler {
            do {
                let context=AnalysisContext()
                context.contextualStrings[.general]=vocabulary.terms
                try await analyzer.setContext(context)
                try Task.checkCancellation()
                try await analyzer.start(inputSequence:input.stream)
                for try await result in module.results {
                    try Task.checkCancellation()
                    try receive(result)
                }
            } catch {
                // 仮表示が止まっても、録音と停止後の全文認識は続く。
            }
            feeder.cancel()
            await feeder.value
        } onCancel: {
            feeder.cancel()
        }
    }
}
