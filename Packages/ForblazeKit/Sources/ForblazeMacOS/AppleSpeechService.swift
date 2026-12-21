import ForblazeCore
import ForblazeApplication
@MainActor protocol SpeechBackend: AnyObject {
    var resourceSnapshot:SpeechResourceSnapshot? {get}
    var finalizationLimit:Duration {get}
    var onObservation:((SpeechObservation)->Void)? {get set}
    var onLevel: ((Float) -> Void)? {get set}
    var onProgress: ((Double) -> Void)? {get set}
    func prepare(session:SessionID,farField:Bool,vocabulary:RecognitionVocabulary) async throws -> AsyncThrowingStream<RecognitionResult,Error>
    func startCapture(bufferSize:SpeechBufferSize) throws
    func maintainPreparation(enabled:Bool,farField:Bool)
    func closePreparation() async
    func closeInput()
    func stopCapture() async
    func finalize() async throws
    func cancel() async
}
public typealias AppleSpeechService = DictationSpeechService

@MainActor public final class DictationSpeechService: SpeechService {
    public private(set) var observations:[SpeechObservation]=[]
    public var resourceSnapshot:SpeechResourceSnapshot? {backend.resourceSnapshot}
    public var finalizationLimit:Duration {backend.finalizationLimit}
    public var previewsInRex: () -> Bool = { false }
    public var farField = true {didSet {maintainPreparation()}}
    public var prewarmEnabled=false {didSet {maintainPreparation()}}
    public var bufferSize=SpeechBufferSize.standard
    private var preparationAvailable=false
    public var onLevel: ((Float) -> Void)?
    public var onProgress: ((Double) -> Void)?
    private let apple: any SpeechBackend
    private let haas: (any SpeechBackend)?
    private let nano: (any SpeechBackend)?
    private let full: (any SpeechBackend)?
    private let speechCPP: (any SpeechBackend)?
    private let speechCPPNano: (any SpeechBackend)?
    private var activeBackend: (any SpeechBackend)?
    public private(set) var engine: SpeechEngine = .apple
    private var backend: any SpeechBackend {activeBackend ?? selectedBackend}
    private var selectedBackend: any SpeechBackend {backend(for:engine) ?? apple}
    private var session: SessionID?
    public convenience init(clock:any SessionClock=MonotonicSessionClock(),diagnostics:DiagnosticRecorder?=nil) {
        self.init(backend:NativeSpeechBackend(clock:clock,diagnostics:diagnostics))
    }
    public convenience init(clock:any SessionClock,diagnostics:DiagnosticRecorder?,
                            cohereTranscribe:@escaping @Sendable ([Float]) async throws -> String,
                            cohereFullTranscribe:(@Sendable ([Float]) async throws -> String)?=nil,
                            cohereSpeechCPPTranscribe:(@Sendable ([Float]) async throws -> String)?=nil,
                            cohereSpeechCPPNanoTranscribe:(@Sendable ([Float]) async throws -> String)?=nil,
                            haasRecognizer:(any StreamingRecognizer)?=nil) {
        self.init(backend:NativeSpeechBackend(clock:clock,diagnostics:diagnostics),
                  nano:CohereNanoSpeechBackend(clock:clock,transcribe:cohereTranscribe),
                  full:cohereFullTranscribe.map {NativeSpeechBackend(clock:clock,diagnostics:diagnostics,fullTranscribe:$0)},
                  speechCPP:cohereSpeechCPPTranscribe.map {NativeSpeechBackend(clock:clock,diagnostics:diagnostics,fullTranscribe:$0,parallelPreview:true)},
                  speechCPPNano:cohereSpeechCPPNanoTranscribe.map {NativeSpeechBackend(clock:clock,diagnostics:diagnostics,fullTranscribe:$0,parallelPreview:true)},
                  haas:haasRecognizer.map { HaasSpeechBackend(clock:clock,recognizer:$0) })
    }
    init(backend:any SpeechBackend,nano:(any SpeechBackend)?=nil,full:(any SpeechBackend)?=nil,
         speechCPP:(any SpeechBackend)?=nil,speechCPPNano:(any SpeechBackend)?=nil,haas:(any SpeechBackend)?=nil) {
        self.haas=haas
        apple=backend;self.nano=nano;self.full=full;self.speechCPP=speechCPP;self.speechCPPNano=speechCPPNano
        connect(backend)
        if let haas {connect(haas)}
        if let nano {connect(nano)}
        if let full {connect(full)}
        if let speechCPP {connect(speechCPP)}
        if let speechCPPNano {connect(speechCPPNano)}
    }
    private func backend(for engine:SpeechEngine) -> (any SpeechBackend)? {
        switch engine {
        case .apple:apple
        case .haas:haas
        case .cohereNano:nano
        case .cohereFull:full
        case .cohereSpeechCPP:speechCPP
        case .cohereSpeechCPPNano:speechCPPNano
        }
    }
    private func connect(_ backend:any SpeechBackend) {
        backend.onObservation={ [weak self] observation in
            guard let self else {return}
            self.observations.append(observation)
            if self.observations.count>RetentionLimits.metadataEntries {self.observations.removeFirst()}
        }
        backend.onLevel={ [weak self] in self?.onLevel?($0) }
        backend.onProgress={ [weak self] in self?.onProgress?($0) }
    }
    public func selectEngine(_ engine:SpeechEngine) {
        guard session==nil,engine != self.engine,backend(for:engine) != nil else {return}
        selectedBackend.maintainPreparation(enabled:false,farField:farField)
        self.engine=engine
        observations=[]
        maintainPreparation()
    }
    public func start(session:SessionID) async throws -> AsyncThrowingStream<RecognitionResult,Error> {
        try await start(session:session,vocabulary:RecognitionVocabulary())
    }
    public func start(session:SessionID,vocabulary:RecognitionVocabulary) async throws -> AsyncThrowingStream<RecognitionResult,Error> {
        let backend=selectedBackend
        activeBackend=backend;self.session=session;observations=[]
        (backend as? NativeSpeechBackend)?.publishesPrefixes = engine.usesSpeechCPP && previewsInRex()
        let bufferSize=self.bufferSize
        do {
            let stream = try await backend.prepare(session:session,farField:farField,vocabulary:vocabulary)
            try Task.checkCancellation()
            guard self.session == session else { throw CancellationError() }
            try backend.startCapture(bufferSize:bufferSize)
            return stream
        } catch {
            backend.closeInput();await backend.stopCapture();await backend.cancel()
            throw error
        }
    }
    public func closeInput() {backend.closeInput()}
    public func stopAudio() async {await backend.stopCapture()}
    public func finalize() async throws {try await backend.finalize()}
    public func cancel() async throws {
        backend.closeInput();await backend.stopCapture();await backend.cancel();session=nil;activeBackend=nil
        maintainPreparation()
    }
    public func setPreparationAvailable(_ available:Bool) {preparationAvailable=available;maintainPreparation()}
    private func maintainPreparation() {
        guard session==nil else {
            if !preparationAvailable || !prewarmEnabled {backend.maintainPreparation(enabled:false,farField:farField)}
            return
        }
        selectedBackend.maintainPreparation(enabled:engine.usesAppleSpeech && preparationAvailable && prewarmEnabled,farField:farField)
    }
    public func closePreparation() async {
        preparationAvailable=false
        await apple.closePreparation()
        await full?.closePreparation()
        await speechCPP?.closePreparation()
        await speechCPPNano?.closePreparation()
    }
}

extension SpeechBackend {
    var finalizationLimit:Duration {.seconds(5)}
    func maintainPreparation(enabled:Bool,farField:Bool) {}
    func closePreparation() async {}
    var resourceSnapshot:SpeechResourceSnapshot? {nil}
    var onObservation:((SpeechObservation)->Void)? {get {nil} set {}}
    var onLevel: ((Float) -> Void)? {get {nil} set {}}
    var onProgress: ((Double) -> Void)? {get {nil} set {}}
}
