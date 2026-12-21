import FluidAudio
import ForblazeApplication
import Foundation

public typealias CohereNanoModel = CohereModel

@MainActor public final class CohereModel: LocalSpeechModel {
    public enum Variant:Sendable {case nano, full, speechCPP, speechCPPNano}
    public var useCleanTranscript=false
    private let recognizer:any CohereTranscribing

    public init(_ variant:Variant = .nano, speechCPPExecutable:URL? = nil) {
        switch variant {
        case .nano, .full:
            recognizer=CohereRecognizer(variant:variant)
        case .speechCPP, .speechCPPNano:
            let executable=speechCPPExecutable ?? Bundle.main.url(forAuxiliaryExecutable:"speech")
            let filename=variant == .speechCPPNano ? CohereModelAssets.speechCPPNanoFilename : CohereModelAssets.speechCPPFilename
            recognizer=SpeechCPPRecognizer(executable:executable,modelFilename:filename)
        }
        super.init(assets: CohereModelAssets(variant), loader: recognizer)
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

    public func transcribe(_ samples:[Float]) async throws -> String {
        try await recognizer.transcribe(samples,clean:useCleanTranscript)
    }

}

protocol SpeechModelLoader: Sendable {
    func load(from directory: URL) async throws
    func close() async
}

@MainActor public class LocalSpeechModel {
    public private(set) var status:ModelStatus = .missing {
        didSet {if status != oldValue {onChange?()}}
    }
    public var onChange:(()->Void)?
    public private(set) var downloadProgress:Double? {
        didSet {if downloadProgress != oldValue {onChange?()}}
    }
    private let assets:CohereModelAssets
    private let loader:any SpeechModelLoader
    private var task:Task<Void,Never>?

    init(assets: CohereModelAssets, loader: any SpeechModelLoader) {
        self.assets = assets
        self.loader = loader
    }

    public func prepareIfInstalled() {
        if unloading { prepareAgain = true; return }
        guard status == .missing,assets.installed else {return}
        prepare(downloading:false)
    }

    public func download() {
        guard !unloading, status == .missing || status == .failed else {return}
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
                try await loader.load(from:assets.directory)
                try Task.checkCancellation()
                status = .installed
            } catch {
                if !unloading { status = Task.isCancelled ? .missing : .failed }
            }
        }
    }

    private func updateDownloadProgress(_ value:Double) {downloadProgress=value}

    // 切り替え直後に再選択されたら、解放完了後に改めて準備する。
    private var releaseTask: Task<Void, Never>?
    private var unloading: Bool { releaseTask != nil }
    private var prepareAgain = false

    public func unload() {
        prepareAgain = false
        guard !unloading, status != .missing else { return }
        let previous = task
        status = .preparing
        previous?.cancel()
        releaseTask = Task {
            await previous?.value
            await loader.close()
            releaseTask = nil
            status = .missing
            if prepareAgain { prepareIfInstalled() }
        }
    }

    public func close() async {
        prepareAgain = false
        if let releaseTask { await releaseTask.value; return }
        task?.cancel()
        await task?.value
        await loader.close()
    }
}

protocol CohereTranscribing: SpeechModelLoader {
    func transcribe(_ samples: [Float], clean: Bool) async throws -> String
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
