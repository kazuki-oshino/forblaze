import ForblazeCore
@MainActor public final class LiveInputSession {
    private let focus:any FocusService
    private let dictionary:any DictionaryStore
    private let sink:any TextSink
    private let clock:any SessionClock
    private let transformFactory:(DictionarySnapshot)->TextTransform
    private let punctuationService:(any PunctuationDecisionService)?
    private let clipboard:(any ClipboardWriter)?
    private let diagnostics:DiagnosticRecorder?
    private var clipboardText:String?
    private var latestRecognitionText:String?
    private var bufferedFinalText:String?
    public private(set) var previewsInField = false
    public var rexPreviewEnabled: () -> Bool = { false }
    public var previewsInRex: Bool { previewsInField && context?.rexPrompt != nil }
    /// 録音全体で一つの確定結果が届く。照合可能な入力欄では途中結果も同じ区間に仮表示する。
    public var defersPublicationUntilStop: () -> Bool = { false }
    private(set) var usesRecordingFinal = false
    private var recoveryText:String?
    public var hasRecoveryText:Bool {clipboard != nil && recoveryText != nil}
    private var punctuation:LivePunctuationSession?
    public var punctuationEnabled:()->Bool={false}
    public var copyToClipboardEnabled:()->Bool={false}
    public var balancedInputEnabled:()->Bool={false}
    public var onPreview:((String)->Void)?
    private var correction: CorrectionObservation?
    private var observationTask: Task<Void, Never>?
    public var onCorrection: ((SessionID, String, String) -> Void)? {
        didSet { if onCorrection == nil { cancelCorrectionObservation() } }
    }
    public func manualEdit() { correction?.manualEdit() }
    public func cancelCorrectionObservation() {
        correction = nil
        observationTask?.cancel()
    }
    private var state=SessionState()
    public private(set) var context:InjectionContext?
    public private(set) var dictionaryIssues:[DictionaryIssue]=[]
    public private(set) var recognitionVocabulary=RecognitionVocabulary()
    public var onTargetChanged:((SessionID,TargetEpoch,TargetIssue)->Void)?
    public var onFailure:((SessionID,SessionFailure)->Void)?
    private var transform=TextTransform {$0}
    private var queue:InjectionQueue?
    public var pendingCount:Int {queue?.pendingCount ?? 0}
    public init(focus:any FocusService,dictionary:any DictionaryStore,sink:any TextSink,clock:any SessionClock,transformFactory:@escaping (DictionarySnapshot)->TextTransform={TextTransform(dictionary:$0)},punctuationService:(any PunctuationDecisionService)?=nil,clipboard:(any ClipboardWriter)?=nil,diagnostics:DiagnosticRecorder?=nil) {
        self.focus=focus;self.dictionary=dictionary;self.sink=sink;self.clock=clock;self.transformFactory=transformFactory
        self.punctuationService=punctuationService
        self.clipboard=clipboard
        self.diagnostics=diagnostics
        focus.onChange={ [weak self] snapshot in
            guard let self else {return}
            self.cancelCorrectionObservation()
            guard let context=self.context else {return}
            if snapshot.epoch != context.epoch || snapshot.target.id != context.target || !snapshot.target.permitsInput {
                self.onTargetChanged?(context.session,snapshot.epoch,snapshot.inputIssue ?? .changed)
                self.punctuation?.invalidate();self.queue?.invalidate()
            }
        }
    }
    public func update(_ state:SessionState) {
        if previewsInField, state.phase == .finishing, self.state.phase == .listening {
            queue?.stopPreviews()
        }
        if state.phase == .preparing || state.finishesForRecovery || state.lastError != nil {
            cancelCorrectionObservation()
        }
        if state.phase == .preparing,self.state.phase != .preparing {recoveryText=nil}
        if state.phase == .stopping,self.state.phase == .listening || self.state.phase == .finishing,clipboard != nil {
            if usesRecordingFinal, state.finishesForRecovery || state.lastError != nil {
                recoveryText = latestRecognitionText
            } else if case .target=state.lastError {
                let outstanding=queue?.interruptedText ?? ""
                recoveryText=outstanding.isEmpty ? latestRecognitionText:outstanding
            }
        }
        self.state=state
        if state.permission != .open {punctuation?.invalidate();queue?.invalidate()}
    }
    @discardableResult public func copyRecoveryText() -> Bool {
        guard state.phase == .idle,let clipboard,let recoveryText else {return false}
        clipboard.write(recoveryText)
        self.recoveryText=nil
        return true
    }
    public func prepare(session:SessionID) async throws -> TargetEpoch {
        cancelCorrectionObservation()
        await observationTask?.value
        await close();try Task.checkCancellation()
        let target=await focus.prepare();try Task.checkCancellation()
        if let issue=target.inputIssue {throw SessionFailure.target(issue)}
        guard let id=target.target.id else {throw SessionFailure.target(.unavailable)}
        usesRecordingFinal = defersPublicationUntilStop()
        if usesRecordingFinal {bufferedFinalText=""}
        else if case .finalOnly=target.target.capability {bufferedFinalText=""}
        let destination = InjectionContext(session:session,epoch:target.epoch,target:id)
        let bounds = usesRecordingFinal && target.target.capability == .editable
            ? await focus.dictationBounds(in: destination) : nil
        try Task.checkCancellation()
        let prompt = usesRecordingFinal && bounds == nil && target.target.capability == .editable && rexPreviewEnabled()
            ? await focus.rexPrompt(in: destination) : nil
        try Task.checkCancellation()
        let rex = prompt?.text.isEmpty == true ? prompt : nil
        previewsInField = bounds?.selected.isEmpty == true || rex != nil
        var context=InjectionContext(session:session,epoch:target.epoch,target:id,finalTextOnly:bufferedFinalText != nil && bounds == nil && rex == nil)
        context.rexPrompt = rex
        self.context=context
        focus.start()
        let snapshot=try await dictionary.load();try Task.checkCancellation()
        guard self.context?.session==session else {throw CancellationError()}
        dictionaryIssues=snapshot.issues;transform=transformFactory(snapshot)
        recognitionVocabulary=snapshot.recognitionVocabulary
        clipboardText=copyToClipboardEnabled() && clipboard != nil ? "":nil
        let policy:InputPresentationPolicy=previewsInRex || balancedInputEnabled() ? .balanced:.direct
        queue=InjectionQueue(sink:sink,clock:clock,context:context,allows:{ [weak self] in
            guard let self else {return false}
            return self.context?.session==session && self.state.allows(session,context.epoch)
        },diagnostics:diagnostics,policy:policy,dictationBounds:bounds)
        queue?.onFailure={ [weak self] reason in self?.onFailure?(session,reason) }
        queue?.onAcknowledgment={ [weak self, usesRecordingFinal] acknowledgment in
            guard let self else { return }
            if usesRecordingFinal {
                if !acknowledgment.completed, self.context?.session == session, self.state.phase == .listening {
                    self.previewsInField = false
                    self.onPreview?(String((self.latestRecognitionText ?? "").suffix(RetentionLimits.previewCharacters)))
                }
                return
            }
            guard self.clipboardText != nil else { return }
            // 認識結果ではなく発行済みの差分を重ね、辞書・句読点補正と部分発行を含める。
            self.clipboardText?.removeLast(acknowledgment.deleted)
            self.clipboardText?.append(contentsOf:acknowledgment.inserted)
        }
        if bufferedFinalText==nil,punctuationEnabled(),let punctuationService,let queue {
            punctuation=LivePunctuationSession(service:punctuationService,clock:clock,queue:queue,allows:{ [weak self] in
                guard let self else {return false}
                return self.context?.session==session && self.state.allows(session,context.epoch)
            },policy:policy,diagnostics:diagnostics)
            punctuation?.onPreview={ [weak self] in self?.onPreview?($0) }
            punctuation?.onFailure={ [weak self] in self?.onFailure?(session,.injection) }
        }
        return context.epoch
    }
    public func confirm() async throws -> TargetEpoch {
        guard let context else {throw CancellationError()}
        let target=await focus.read();try Task.checkCancellation()
        if let issue=target.inputIssue {throw SessionFailure.target(issue)}
        guard target.epoch==context.epoch,target.target.id==context.target,target.target.permitsInput else {throw SessionFailure.target(.changed)}
        return target.epoch
    }
    public func receive(_ result:RecognitionResult) {
        guard let context,result.session==context.session,state.session==result.session else {return}
        let canSaveFinal = usesRecordingFinal && state.phase == .finishing && state.finishesForRecovery && result.isFinal
        guard canSaveFinal || state.allows(result.session,context.epoch) else {return}
        guard result.isFinal || bufferedFinalText == nil || (previewsInField && state.phase == .listening) else {return}
        let receivedAt=clock.elapsed
        let handoff=result.emittedAt.flatMap {$0<=receivedAt ? receivedAt-$0:nil}
        let corrected:TransformedText?
        if punctuation != nil {corrected=transform.applyWithProtection(to:result.text,maximumCharacters:RetentionLimits.segmentCharacters)}
        else {
            let limit = usesRecordingFinal ? RetentionLimits.recordingCharacters : RetentionLimits.segmentCharacters
            corrected = transform.apply(to:result.text,maximumCharacters:limit).map {TransformedText(text:$0)}
        }
        guard let corrected else {
            if result.isFinal || !previewsInField {onFailure?(result.session,.injection)}
            return
        }
        if previewsInField, !result.isFinal {
            guard !corrected.text.isEmpty else {return}
            latestRecognitionText=corrected.text
            queue?.enqueue(EditableTextSnapshot(text:corrected.text),receivedAt:receivedAt,handoff:handoff)
            return
        }
        if let buffered=bufferedFinalText {
            guard buffered.count+corrected.text.count<=RetentionLimits.recordingCharacters else {onFailure?(result.session,.injection);return}
            bufferedFinalText=buffered+corrected.text
            if bufferedFinalText?.isEmpty==false {latestRecognitionText=bufferedFinalText}
            return
        }
        if clipboard != nil,!corrected.text.isEmpty {latestRecognitionText=corrected.text}
        let value=SegmentText(id:result.segment,range:result.range,text:corrected.text,isFinal:result.isFinal,protectedPunctuation:corrected.protectedPunctuation)
        if let punctuation {punctuation.receive(value,receivedAt:receivedAt,handoff:handoff)} else {queue?.enqueue(value,receivedAt:receivedAt,handoff:handoff)}
    }
    func publishFinalText() async throws {
        guard let context, state.phase == .finishing else { return }
        guard let text = bufferedFinalText, !text.isEmpty, !state.finishesForRecovery else { return }
        _ = try await confirm()
        guard state.allows(context.session, context.epoch) else { return }
        bufferedFinalText = ""
        queue?.enqueue(EditableTextSnapshot(text:text,closesEditing:true,isRecognitionFinal:true))
    }
    public func drain() async {
        await punctuation?.finish()
        await queue?.drain()
        guard usesRecordingFinal, let queue, queue.editablePlanner.closed else { return }
        if clipboardText != nil { clipboardText = latestRecognitionText }
        guard onCorrection != nil, correction == nil, previewsInField, let context,
              state.phase == .finishing, state.allows(context.session, context.epoch),
              let bounds = queue.dictationBounds, let text = latestRecognitionText else { return }
        correction = CorrectionObservation(context: context, original: text, bounds: bounds, publishedAt: clock.elapsed)
    }
    private func stopFocusAfterObservation() async {
        guard observationTask == nil else { return }
        guard let candidate = correction, await candidate.verify(in: focus, clock: clock),
              correction === candidate else {
            correction = nil
            await focus.stop()
            return
        }
        observationTask = Task { [weak self, focus, clock] in
            let result = await candidate.observe(in: focus, clock: clock)
            if self?.correction === candidate {
                self?.correction = nil
                if let result { self?.onCorrection?(candidate.context.session, candidate.original, result) }
            }
            await focus.stop()
            self?.observationTask = nil
        }
    }
    public func close() async {
        recognitionVocabulary=RecognitionVocabulary();latestRecognitionText=nil;bufferedFinalText=nil
        usesRecordingFinal = false;previewsInField = false
        context=nil;punctuation?.invalidate()
        await queue?.close();await punctuation?.close();punctuation=nil;queue=nil;transform=TextTransform {$0}
        await stopFocusAfterObservation()
        let text=clipboardText;clipboardText=nil
        if let text,!text.isEmpty {clipboard?.write(text)}
    }
}
