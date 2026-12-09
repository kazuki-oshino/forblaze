import ForblazeCore
import ForblazeApplication
@MainActor protocol SpeechBackend: AnyObject {
    var resourceSnapshot:SpeechResourceSnapshot? {get}
    var finalizationLimit:Duration {get}
    var onObservation:((SpeechObservation)->Void)? {get set}
    var onLevel: ((Float) -> Void)? {get set}
    var onProgress: ((Double) -> Void)? {get set}
    var onPanelPreview: ((SessionID, String) -> Void)? {get set}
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
    public var farField = true {didSet {maintainPreparation()}}
    public var prewarmEnabled=false {didSet {maintainPreparation()}}
    public var bufferSize=SpeechBufferSize.standard
    private var preparationAvailable=false
    public var onLevel: ((Float) -> Void)?
    public var onProgress: ((Double) -> Void)?
    public var onPanelPreview: ((SessionID, String) -> Void)?
    private let apple: any SpeechBackend
    private let nano: (any SpeechBackend)?
    private var activeBackend: (any SpeechBackend)?
    public private(set) var engine: SpeechEngine = .apple
    private var backend: any SpeechBackend {activeBackend ?? selectedBackend}
    private var selectedBackend: any SpeechBackend {engine == .cohereNano ? nano ?? apple : apple}
    private var session: SessionID?
    public convenience init(clock:any SessionClock=MonotonicSessionClock(),diagnostics:DiagnosticRecorder?=nil) {
        self.init(backend:NativeSpeechBackend(clock:clock,diagnostics:diagnostics))
    }
    public convenience init(clock:any SessionClock,diagnostics:DiagnosticRecorder?,cohereTranscribe:@escaping @Sendable ([Float]) async throws -> String) {
        self.init(backend:NativeSpeechBackend(clock:clock,diagnostics:diagnostics),
                  nano:CohereNanoSpeechBackend(clock:clock,transcribe:cohereTranscribe))
    }
    init(backend:any SpeechBackend,nano:(any SpeechBackend)?=nil) {
        apple=backend;self.nano=nano
        connect(backend)
        if let nano {connect(nano)}
    }
    private func connect(_ backend:any SpeechBackend) {
        backend.onObservation={ [weak self] observation in
            guard let self else {return}
            self.observations.append(observation)
            if self.observations.count>RetentionLimits.metadataEntries {self.observations.removeFirst()}
        }
        backend.onLevel={ [weak self] in self?.onLevel?($0) }
        backend.onProgress={ [weak self] in self?.onProgress?($0) }
        backend.onPanelPreview={ [weak self] id,text in
            guard let self,self.session==id else {return}
            self.onPanelPreview?(id,text)
        }
    }
    public func selectEngine(_ engine:SpeechEngine) {
        guard session==nil,engine != self.engine,engine == .apple || nano != nil else {return}
        apple.maintainPreparation(enabled:false,farField:farField)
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
        apple.maintainPreparation(enabled:engine == .apple && preparationAvailable && prewarmEnabled,farField:farField)
    }
    public func closePreparation() async {preparationAvailable=false;await apple.closePreparation()}
}

extension SpeechBackend {
    var finalizationLimit:Duration {.seconds(5)}
    func maintainPreparation(enabled:Bool,farField:Bool) {}
    func closePreparation() async {}
    var resourceSnapshot:SpeechResourceSnapshot? {nil}
    var onObservation:((SpeechObservation)->Void)? {get {nil} set {}}
    var onLevel: ((Float) -> Void)? {get {nil} set {}}
    var onProgress: ((Double) -> Void)? {get {nil} set {}}
    var onPanelPreview: ((SessionID, String) -> Void)? {get {nil} set {}}
}
