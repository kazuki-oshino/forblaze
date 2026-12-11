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
    private var finalOnlyText:String?
    private var manualPreview = ""
    private var manualFinalText: String?
    private var manualBounds: DictationTextBounds?
    private var manualInputRevision = 0
    private var lastPreviewIssue: Duration?
    public var capturesManualEditRange: () -> Bool = { false }
    func noteManualInput() {
        if state.phase == .finishing, state.finishingAfterManualInput { manualInputRevision += 1 }
    }
    private var recoveryText:String?
    public var hasRecoveryText:Bool {clipboard != nil && recoveryText != nil}
    private var punctuation:LivePunctuationSession?
    public var punctuationEnabled:()->Bool={false}
    public var copyToClipboardEnabled:()->Bool={false}
    public var balancedInputEnabled:()->Bool={false}
    public var onPreview:((String)->Void)?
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
            guard let self,let context=self.context else {return}
            if snapshot.epoch != context.epoch || snapshot.target.id != context.target || !snapshot.target.permitsInput {
                self.onTargetChanged?(context.session,snapshot.epoch,snapshot.inputIssue ?? .changed)
                self.punctuation?.invalidate();self.queue?.invalidate()
            }
        }
    }
    public func update(_ state:SessionState) {
        if state.phase == .preparing,self.state.phase != .preparing {recoveryText=nil}
        if state.phase == .stopping,self.state.phase == .listening || self.state.phase == .finishing,
           case .target=state.lastError,clipboard != nil {
            let outstanding=queue?.interruptedText ?? ""
            recoveryText=outstanding.isEmpty ? latestRecognitionText:outstanding
        }
        if state.finishingAfterManualInput, !self.state.finishingAfterManualInput {
            manualPreview = queue?.planner.issued ?? ""
            queue?.invalidate()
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
        await close();try Task.checkCancellation()
        let target=await focus.prepare();try Task.checkCancellation()
        if let issue=target.inputIssue {throw SessionFailure.target(issue)}
        guard let id=target.target.id else {throw SessionFailure.target(.unavailable)}
        if case .finalOnly=target.target.capability {finalOnlyText=""}
        let context=InjectionContext(session:session,epoch:target.epoch,target:id,finalTextOnly:finalOnlyText != nil);self.context=context
        focus.start()
        if capturesManualEditRange(), !context.finalTextOnly {
            manualBounds = await focus.dictationBounds(in: context)
            try Task.checkCancellation()
        }
        let snapshot=try await dictionary.load();try Task.checkCancellation()
        guard self.context?.session==session else {throw CancellationError()}
        dictionaryIssues=snapshot.issues;transform=transformFactory(snapshot)
        recognitionVocabulary=snapshot.recognitionVocabulary
        clipboardText=copyToClipboardEnabled() && clipboard != nil ? "":nil
        let policy:InputPresentationPolicy=balancedInputEnabled() ? .balanced:.direct
        queue=InjectionQueue(sink:sink,clock:clock,context:context,allows:{ [weak self] in
            guard let self else {return false}
            return self.context?.session==session && self.state.allows(session,context.epoch)
        },diagnostics:diagnostics,policy:policy)
        queue?.onFailure={ [weak self] reason in self?.onFailure?(session,reason) }
        queue?.onAcknowledgment={ [weak self] acknowledgment in
            guard let self else { return }
            if manualBounds != nil, acknowledgment.deleted > 0 || !acknowledgment.inserted.isEmpty {
                lastPreviewIssue = clock.elapsed
            }
            guard clipboardText != nil else { return }
            // 認識結果ではなく発行済みの差分を重ね、辞書・句読点補正と部分発行を含める。
            self.clipboardText?.removeLast(acknowledgment.deleted)
            self.clipboardText?.append(contentsOf:acknowledgment.inserted)
        }
        if finalOnlyText==nil,punctuationEnabled(),let punctuationService,let queue {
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
        guard let context,state.allows(result.session,context.epoch),result.session==context.session else {return}
        guard result.isFinal || (finalOnlyText == nil && !state.finishingAfterManualInput) else {return}
        let receivedAt=clock.elapsed
        let handoff=result.emittedAt.flatMap {$0<=receivedAt ? receivedAt-$0:nil}
        let corrected:TransformedText?
        if punctuation != nil {corrected=transform.applyWithProtection(to:result.text,maximumCharacters:RetentionLimits.segmentCharacters)}
        else {corrected=transform.apply(to:result.text,maximumCharacters:RetentionLimits.segmentCharacters).map {TransformedText(text:$0)}}
        guard let corrected else {onFailure?(result.session,.injection);return}
        if state.finishingAfterManualInput {
            manualFinalText = corrected.text
            latestRecognitionText = corrected.text
            return
        }
        if let buffered=finalOnlyText {
            guard buffered.count+corrected.text.count<=RetentionLimits.segmentCharacters*2 else {onFailure?(result.session,.injection);return}
            finalOnlyText=buffered+corrected.text
            if clipboard != nil,finalOnlyText?.isEmpty==false {latestRecognitionText=finalOnlyText}
            return
        }
        if clipboard != nil,!corrected.text.isEmpty {latestRecognitionText=corrected.text}
        let value=SegmentText(id:result.segment,range:result.range,text:corrected.text,isFinal:result.isFinal,protectedPunctuation:corrected.protectedPunctuation)
        if let punctuation {punctuation.receive(value,receivedAt:receivedAt,handoff:handoff)} else {queue?.enqueue(value,receivedAt:receivedAt,handoff:handoff)}
    }
    func publishFinalText() async throws {
        guard let context, state.phase == .finishing else { return }
        if state.finishingAfterManualInput {
            guard let text = manualFinalText, !text.isEmpty || !manualPreview.isEmpty, let bounds = manualBounds else { return }
            manualFinalText = nil
            await queue?.drain()
            // 直前に発行した仮表示キーが、これから選択する範囲を上書きしないようにする。
            if let lastPreviewIssue {
                let remaining = lastPreviewIssue + .milliseconds(150) - clock.elapsed
                if remaining > .zero { try await clock.sleep(for: remaining) }
            }
            _ = try await confirm()
            let change = LocalizedTextReplacement(expectedTail: manualPreview, replacement: text, preservedSuffix: "", dictationBounds: bounds)
            let revision = manualInputRevision
            let result = await sink.send(.init(deleteCount: manualPreview.count, insertion: text, localized: change), context: context, permit: { [weak self] in
                guard let self else { return false }
                return self.manualInputRevision == revision && self.state.allows(context.session, context.epoch)
            })
            if clipboardText != nil, result.completed || !result.inserted.isEmpty { clipboardText = text }
            if !result.completed, result.localizedDiagnostic?.issued == true { throw result.injectionFailure }
            return
        }
        guard let text = finalOnlyText, !text.isEmpty else { return }
        _ = try await confirm()
        guard state.allows(context.session, context.epoch) else { return }
        finalOnlyText = ""
        queue?.enqueue(EditableTextSnapshot(text:text,closesEditing:true,isRecognitionFinal:true))
    }
    public func drain() async {await punctuation?.finish();await queue?.drain()}
    public func close() async {
        recognitionVocabulary=RecognitionVocabulary();latestRecognitionText=nil;finalOnlyText=nil
        manualBounds = nil; manualPreview = ""; manualFinalText = nil; lastPreviewIssue = nil
        context=nil;punctuation?.invalidate()
        await queue?.close();await punctuation?.close();punctuation=nil;queue=nil;transform=TextTransform {$0}
        await focus.stop()
        let text=clipboardText;clipboardText=nil
        if let text,!text.isEmpty {clipboard?.write(text)}
    }
}
