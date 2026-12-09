import FluidAudio
import ForblazeApplication
import Foundation

@MainActor public final class CohereNanoModel {
    public private(set) var status:ModelStatus = .missing {
        didSet {if status != oldValue {onChange?()}}
    }
    public var onChange:(()->Void)?
    private let assets=CohereNanoAssets()
    private let recognizer=CohereNanoRecognizer()
    private var task:Task<Void,Never>?

    public init() {}

    public func prepareIfInstalled() {
        guard status == .missing,assets.installed else {return}
        prepare(downloading:false)
    }

    public func download() {
        guard status == .missing || status == .failed else {return}
        prepare(downloading:!assets.installed || status == .failed)
    }

    private func prepare(downloading:Bool) {
        guard task==nil else {return}
        status=downloading ? .downloading : .preparing
        task=Task {
            defer {task=nil}
            do {
                if downloading {try await assets.download();try Task.checkCancellation();status = .preparing}
                try await recognizer.load(from:assets.directory)
                try Task.checkCancellation()
                status = .installed
            } catch is CancellationError {status = .missing}
            catch {status = .failed}
        }
    }

    public func transcribe(_ samples:[Float]) async throws -> String {
        try await recognizer.transcribe(samples)
    }

    public func close() async {
        task?.cancel()
        await task?.value
    }
}

private actor CohereNanoRecognizer {
    private let pipeline=CoherePipeline()
    private var models:CoherePipeline.LoadedModels?

    func load(from directory:URL) async throws {
        models=try await CoherePipeline.loadModels(
            encoderDir:directory,decoderDir:directory,vocabDir:directory,
            model:.transcribe2Nano,wordTimestamps:false)
    }

    func transcribe(_ samples:[Float]) async throws -> String {
        guard let models else {throw CocoaError(.fileReadNoSuchFile)}
        let result=try await pipeline.transcribeLong(
            audio:samples,models:models,language:.japanese,
            chunking:.pauseAligned(),skipSilentWindows:true)
        guard result.cappedWindows==0 else {throw CocoaError(.fileReadCorruptFile)}
        return result.text.trimmingCharacters(in:.whitespacesAndNewlines)
    }
}
