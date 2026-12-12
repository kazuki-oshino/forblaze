import FluidAudio
import ForblazeApplication
import Foundation

public typealias CohereNanoModel = CohereModel

@MainActor public final class CohereModel {
    public enum Variant:Sendable {case nano, full, speechCPP, speechCPPNano}
    public private(set) var status:ModelStatus = .missing {
        didSet {if status != oldValue {onChange?()}}
    }
    public var onChange:(()->Void)?
    public var useCleanTranscript=false
    public private(set) var downloadProgress:Double? {
        didSet {if downloadProgress != oldValue {onChange?()}}
    }
    private let assets:CohereModelAssets
    private let recognizer:any CohereTranscribing
    private var task:Task<Void,Never>?

    public init(_ variant:Variant = .nano, speechCPPExecutable:URL? = nil) {
        assets=CohereModelAssets(variant)
        switch variant {
        case .nano, .full:
            recognizer=CohereRecognizer(variant:variant)
        case .speechCPP, .speechCPPNano:
            let executable=speechCPPExecutable ?? Bundle.main.url(forAuxiliaryExecutable:"speech")
            let filename=variant == .speechCPPNano ? CohereModelAssets.speechCPPNanoFilename : CohereModelAssets.speechCPPFilename
            recognizer=SpeechCPPRecognizer(executable:executable,modelFilename:filename)
        }
    }

    /// Voice と音声入力で同じ検証済み GGUF を使い、二重取得を避ける。
    public static func voiceRecognitionModel(preferNano: Bool) -> URL? {
        let variants: [Variant] = preferNano ? [.speechCPPNano, .speechCPP] : [.speechCPP, .speechCPPNano]
        for variant in variants {
            let assets = CohereModelAssets(variant)
            if assets.installed {
                let filename = variant == .speechCPPNano ? CohereModelAssets.speechCPPNanoFilename : CohereModelAssets.speechCPPFilename
                return assets.directory.appending(path: filename)
            }
        }
        return nil
    }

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
            defer {task=nil;downloadProgress=nil}
            do {
                if downloading {
                    try await assets.download { [weak self] value in
                        await self?.updateDownloadProgress(value)
                    }
                    try Task.checkCancellation()
                    status = .preparing
                }
                try await recognizer.load(from:assets.directory)
                try Task.checkCancellation()
                status = .installed
            } catch is CancellationError {status = .missing}
            catch {status = .failed}
        }
    }

    private func updateDownloadProgress(_ value:Double) {downloadProgress=value}

    public func transcribe(_ samples:[Float]) async throws -> String {
        try await recognizer.transcribe(samples,clean:useCleanTranscript)
    }

    public func close() async {
        task?.cancel()
        await task?.value
        await recognizer.close()
    }
}

protocol CohereTranscribing: Sendable {
    func load(from directory: URL) async throws
    func transcribe(_ samples: [Float], clean: Bool) async throws -> String
    func close() async
}

private actor CohereRecognizer: CohereTranscribing {
    let variant:CohereModel.Variant
    init(variant:CohereModel.Variant) {self.variant=variant}
    private let pipeline=CoherePipeline()
    private var models:CoherePipeline.LoadedModels?

    func load(from directory:URL) async throws {
        models=try await CoherePipeline.loadModels(
            encoderDir:directory,decoderDir:directory,vocabDir:directory,
            model:variant == .full ? .transcribe2 : .transcribe2Nano,wordTimestamps:false)
    }

    func transcribe(_ samples:[Float],clean:Bool) async throws -> String {
        guard let models else {throw CocoaError(.fileReadNoSuchFile)}
        let result=try await pipeline.transcribeLong(
            audio:samples,models:models,language:.japanese,
            transcriptMode:clean ? .clean : .verbatim,
            chunking:.pauseAligned(),skipSilentWindows:true)
        guard result.cappedWindows==0 else {throw CocoaError(.fileReadCorruptFile)}
        return result.text.trimmingCharacters(in:.whitespacesAndNewlines)
    }

    func close() {models=nil}
}
