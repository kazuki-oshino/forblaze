import Testing
import ForblazeCore
import ForblazeApplication

@MainActor private final class GuidanceFocus:FocusService {
    var onChange:((FocusSnapshot)->Void)?
    var snapshot=FocusSnapshot(target:.init(id:nil,capability:.unavailable),epoch:.init(1))
    func read() async -> FocusSnapshot {snapshot}
    var prompt: RexPrompt?
    func rexPrompt(in context: InjectionContext) async -> RexPrompt? { prompt }
    var supportsRange = false
    func dictationBounds(in context: InjectionContext) async -> DictationTextBounds? {
        supportsRange ? .init(before: "", after: "") : nil
    }
    func start() {}
    func stop() async {}
}
private actor GuidanceDictionary:DictionaryStore {
    func load() -> DictionarySnapshot {.init(samples:"",personal:"")}
    func save(_ text:String) {}
}
@MainActor private final class GuidanceSink:TextSink {
    var calls=0
    var edits:[TextEdit]=[]
    var succeeds=false
    var diagnostic: LocalizedEditDiagnostic?
    func send(_ edit:TextEdit,context:InjectionContext,permit:@escaping @MainActor ()->Bool) async -> TextAcknowledgment {
        calls+=1
        edits.append(edit)
        if succeeds,permit() {return .init(deleted:edit.deleteCount,inserted:edit.insertion,completed:true)}
        return .init(deleted:0,inserted:"",completed:false,localizedDiagnostic:diagnostic)
    }
}
@MainActor private final class GuidanceClipboard:ClipboardWriter {
    var copied:[String]=[]
    func write(_ text:String) {copied.append(text)}
}
@MainActor private final class GuidanceSpeech:SpeechService {
    var starts=0
    var onStart:(()->Void)?
    var cleanupFails=false
    private var output=AsyncThrowingStream<RecognitionResult,Error>.makeStream()
    func start(session:SessionID) async throws -> AsyncThrowingStream<RecognitionResult,Error> {
        starts+=1;onStart?()
        output=AsyncThrowingStream<RecognitionResult,Error>.makeStream();return output.stream
    }
    func closeInput() {}
    func stopAudio() async {}
    func finalize() async throws {output.continuation.finish()}
    func emit(_ result:RecognitionResult) {output.continuation.yield(result)}
    func cancel() async throws {
        if cleanupFails {throw SessionFailure.cleanup}
        output.continuation.finish()
    }
}

@MainActor struct InputGuidanceTests {
    enum CohereStop: CaseIterable {case recordingKey,targetChanged,focusWhileFinishing,manualEdit,pasteFailure}

    @Test(arguments: CohereStop.allCases, [false, true])
    func coherePublishesOnlyAtTheOriginalTargetOrOffersACopy(stop: CohereStop, inline: Bool) async throws {
        let focus=GuidanceFocus(),sink=GuidanceSink(),trigger=TriggerFake(),store=StoreFake(),clipboard=GuidanceClipboard()
        focus.snapshot = .init(target:.init(id:.init(process:1,element:1),capability:.editable),epoch:.init(1))
        store.value = .valid(.init(speechEngine:.cohereSpeechCPP))
        focus.supportsRange = inline
        sink.succeeds=true
        let clock=ClockFake()
        let input=LiveInputSession(focus:focus,dictionary:GuidanceDictionary(),sink:sink,clock:clock,clipboard:clipboard)
        let speech=GuidanceSpeech()
        let app=AppComposition(speech:speech,clock:clock,trigger:trigger,store:store,input:input)
        trigger.onToggle?(.init(1));await app.session.awaitPreparation()
        let id=try #require(app.session.state.session),segment=SegmentID()
        let recognized=AsyncStream<Void>.makeStream()
        var recognition=recognized.stream.makeAsyncIterator()
        app.session.onRecognition={_ in recognized.continuation.yield(())}
        speech.emit(.init(session:id,segment:segment,range:.init(0,1),text:"途中結果",isFinal:false))
        _=await recognition.next();recognized.continuation.finish()
        await input.drain()
        #expect(sink.edits.map(\.insertion) == (inline ? ["途中結果"] : []))
        #expect(app.model.showsCompactPreview == !inline)
        #expect(app.model.previewText == (inline ? "" : "途中結果"))
        sink.edits.removeAll()
        sink.succeeds=stop != .pasteFailure
        switch stop {
        case .recordingKey,.pasteFailure: trigger.onToggle?(.init(1))
        case .targetChanged,.focusWhileFinishing:
            if stop == .focusWhileFinishing {trigger.onToggle?(.init(1))}
            focus.snapshot = .init(target:.init(id:.init(process:1,element:2),capability:.editable),epoch:.init(2))
            focus.onChange?(focus.snapshot)
        case .manualEdit: trigger.onManualInput?()
        }
        #expect(app.session.state.phase == .finishing)
        let final="録音全体の確定文"
        input.receive(.init(session:id,segment:segment,range:.init(0,2),text:final,isFinal:true))
        await app.session.awaitFinalization();await app.session.awaitCleanup()
        #expect(app.session.state.phase == .idle && clipboard.copied.isEmpty && app.model.previewText.isEmpty)
        if stop == .recordingKey {
            #expect(sink.edits.map(\.insertion) == [final])
            #expect(sink.edits.first?.deleteCount == (inline ? 4 : 0))
            #expect(!app.model.showsRecoveryCopy)
        } else {
            if stop == .pasteFailure {#expect(sink.edits.map(\.insertion) == [final])}
            else {#expect(sink.edits.isEmpty)}
            #expect(app.model.showsRecoveryCopy)
            app.model.copyRecovery()
            #expect(clipboard.copied == [final])
        }
    }

    @Test(arguments: ["", "既存の入力"])
    func haasOnlyUsesEmptyRexPrompts(text: String) async {
        let focus = GuidanceFocus(), store = StoreFake()
        focus.snapshot = .init(target: .init(id: .init(process: 1, element: 1), capability: .editable), epoch: .init(1))
        focus.prompt = .init(agent: .codex, text: text)
        store.value = .valid(.init(speechEngine: .haas))
        let input = LiveInputSession(focus: focus, dictionary: GuidanceDictionary(), sink: GuidanceSink(), clock: ClockFake())
        let app = AppComposition(speech: GuidanceSpeech(), clock: ClockFake(), trigger: TriggerFake(), store: store, input: input)
        app.session.toggle()
        await app.session.awaitPreparation()
        #expect(input.previewsInRex == text.isEmpty)
        await app.session.shutdown()
    }

    @Test(arguments: [SpeechEngine.cohereNano, .cohereFull, .cohereSpeechCPP, .cohereSpeechCPPNano, .haas])
    func previewFailureContinuesInPanelAndCopiesOnlyTheFinal(engine: SpeechEngine) async throws {
        let focus = GuidanceFocus(), sink = GuidanceSink(), store = StoreFake(), clipboard = GuidanceClipboard()
        focus.snapshot = .init(target: .init(id: .init(process: 1, element: 1), capability: .editable), epoch: .init(1))
        focus.supportsRange = true
        store.value = .valid(.init(copyToClipboard: true, speechEngine: engine))
        let input = LiveInputSession(focus: focus, dictionary: GuidanceDictionary(), sink: sink, clock: ClockFake(), clipboard: clipboard)
        let app = AppComposition(speech: GuidanceSpeech(), clock: ClockFake(), trigger: TriggerFake(), store: store, input: input)
        app.session.toggle()
        await app.session.awaitPreparation()
        let id = try #require(app.session.state.session), segment = SegmentID()
        for text in ["途中", "途中の認識"] {
            input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: text, isFinal: false))
            await input.drain()
        }
        #expect(app.session.state.permission == .open && app.model.showsCompactPreview)
        #expect(sink.calls == 1 && clipboard.copied.isEmpty)
        sink.succeeds = true
        app.session.toggle()
        input.receive(.init(session: id, segment: segment, range: .init(0, 2), text: "確定文", isFinal: true))
        await app.session.awaitFinalization()
        await app.session.awaitCleanup()
        #expect(app.session.state.lastError == nil && clipboard.copied == ["確定文"])
        #expect(sink.edits.last?.localized?.dictationBounds != nil)
    }

    @Test(arguments: [LocalizedEditDiagnostic.Reason.timeout, .fieldCleared, .textMismatch])
    func unconfirmedFinalReplacementClosesTheNotice(reason: LocalizedEditDiagnostic.Reason) async throws {
        let focus = GuidanceFocus(), sink = GuidanceSink(), trigger = TriggerFake(), store = StoreFake()
        focus.snapshot = .init(target: .init(id: .init(process: 1, element: 1), capability: .editable), epoch: .init(1))
        sink.diagnostic = .init(stage: .replacementReadback, reason: reason, issued: true)
        store.value = .valid(.init(speechEngine: .cohereSpeechCPP))
        let input = LiveInputSession(focus: focus, dictionary: GuidanceDictionary(), sink: sink, clock: ClockFake())
        let app = AppComposition(speech: GuidanceSpeech(), clock: ClockFake(), trigger: trigger, store: store, input: input)
        trigger.onToggle?(.init(1))
        await app.session.awaitPreparation()
        let session = try #require(app.session.state.session)
        trigger.onToggle?(.init(1))
        input.receive(.init(session: session, segment: SegmentID(), range: .init(0,1), text: "確定文", isFinal: true))
        await app.session.awaitFinalization()
        await app.session.awaitCleanup()
        #expect(sink.calls == 1 && app.session.state.phase == .idle)
        #expect((app.model.errorText == nil) == (reason != .textMismatch))
        trigger.onToggle?(.init(1))
        await app.session.awaitPreparation()
        #expect(app.session.state.phase == .listening)
        await app.session.shutdown()
    }

    @Test func copyingAfterTheWarningUsesTheInterruptedRecognitionAndClearsOnRestart() async throws {
        let focus=GuidanceFocus(),speech=GuidanceSpeech(),clipboard=GuidanceClipboard()
        focus.snapshot = .init(target:.init(id:.init(process:1,element:1),capability:.editable),epoch:.init(1))
        let input=LiveInputSession(focus:focus,dictionary:GuidanceDictionary(),sink:GuidanceSink(),clock:ClockFake(),clipboard:clipboard)
        let app=AppComposition(speech:speech,clock:ClockFake(),trigger:TriggerFake(),store:StoreFake(),input:input)
        app.session.toggle();await app.session.awaitPreparation()
        let id=try #require(app.session.state.session)
        input.receive(.init(session:id,segment:SegmentID(),range:.init(0,1),text:"途切れた認識結果",isFinal:true))
        focus.onChange?(.init(target:.init(id:nil,capability:.unavailable),epoch:.init(2)))
        await app.session.awaitCleanup()
        #expect(app.model.showsRecoveryCopy && !app.model.didCopyRecovery && clipboard.copied.isEmpty)
        app.model.copyRecovery()
        #expect(app.model.showsRecoveryCopy && app.model.didCopyRecovery && clipboard.copied == ["途切れた認識結果"])
        app.session.toggle()
        #expect(!app.model.showsRecoveryCopy && !app.model.didCopyRecovery)
        await app.session.awaitPreparation();await app.session.shutdown()
    }

    @Test func compositionConnectsClipboardPreferenceToTheInputSession() {
        let input=LiveInputSession(focus:GuidanceFocus(),dictionary:GuidanceDictionary(),sink:GuidanceSink(),clock:ClockFake())
        let store=StoreFake();store.value = .valid(.init(copyToClipboard:true))
        let app=AppComposition(speech:SpeechFake(),clock:ClockFake(),trigger:TriggerFake(),store:store,input:input)
        #expect(input.copyToClipboardEnabled())
        app.settings.setOption(.copyToClipboard,enabled:false,isIdle:true)
        #expect(!input.copyToClipboardEnabled())
    }

    @Test(arguments:[TargetCapability.unavailable,.noneditable,.protected])
    func repeatedRejectedStartDismissesNoticeWithoutRecording(capability:TargetCapability) async {
        let focus=GuidanceFocus(),sink=GuidanceSink(),trigger=TriggerFake(),speech=GuidanceSpeech()
        focus.snapshot = .init(target:.init(id:nil,capability:capability),epoch:.init(1))
        let input=LiveInputSession(focus:focus,dictionary:GuidanceDictionary(),sink:sink,clock:ClockFake())
        let app=AppComposition(speech:speech,clock:ClockFake(),trigger:trigger,store:StoreFake(),input:input)
        var cues:[RecordingSoundCue]=[];app.onSoundCue={cue,completion in cues.append(cue);completion()}
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        #expect(app.model.errorText != nil && app.model.recoveryHelp != nil)
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        #expect(app.session.state.phase == .idle && app.session.state.session==nil)
        #expect(app.session.state.lastError==nil && app.session.state.failurePhase==nil)
        #expect(app.model.errorText==nil && app.model.recoveryHelp==nil)
        #expect(speech.starts==0 && sink.calls==0 && cues.isEmpty)
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        #expect(app.model.errorText != nil && app.model.recoveryHelp != nil)
        focus.snapshot = .init(target:.init(id:.init(process:1,element:1),capability:.editable),epoch:.init(2))
        trigger.onToggle?(.init(1));await app.session.awaitPreparation()
        #expect(app.session.state.phase == .listening && speech.starts==1 && cues == [.start])
        await app.session.shutdown()
    }

    @Test func targetLostAfterRecordingCanBeDismissedAtAnInvalidLocation() async {
        let focus=GuidanceFocus(),speech=GuidanceSpeech(),trigger=TriggerFake()
        focus.snapshot = .init(target:.init(id:.init(process:1,element:1),capability:.editable),epoch:.init(1))
        let input=LiveInputSession(focus:focus,dictionary:GuidanceDictionary(),sink:GuidanceSink(),clock:ClockFake())
        let app=AppComposition(speech:speech,clock:ClockFake(),trigger:trigger,store:StoreFake(),input:input)
        trigger.onToggle?(.init(1));await app.session.awaitPreparation()
        focus.snapshot = .init(target:.init(id:nil,capability:.unavailable),epoch:.init(2))
        focus.onChange?(focus.snapshot);await app.session.awaitCleanup()
        #expect(app.model.errorText=="入力先を確認できなくなったため、音声入力を終了しました")
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        #expect(app.session.state.phase == .idle && app.model.errorText==nil && speech.starts==1)
    }

    @Test func retryStillReportsTargetLostAfterSpeechStarts() async {
        let focus=GuidanceFocus(),speech=GuidanceSpeech(),trigger=TriggerFake()
        let input=LiveInputSession(focus:focus,dictionary:GuidanceDictionary(),sink:GuidanceSink(),clock:ClockFake())
        let app=AppComposition(speech:speech,clock:ClockFake(),trigger:trigger,store:StoreFake(),input:input)
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        focus.snapshot = .init(target:.init(id:.init(process:1,element:1),capability:.editable),epoch:.init(2))
        speech.onStart={focus.snapshot = .init(target:.init(id:nil,capability:.unavailable),epoch:.init(3))}
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        #expect(app.session.state.phase == .idle && speech.starts==1)
        #expect(app.session.state.lastError == .target(.unavailable) && app.model.errorText != nil)
    }

    @Test func dismissingNoticeDoesNotHideCleanupFailure() async {
        let focus=GuidanceFocus(),speech=GuidanceSpeech(),trigger=TriggerFake()
        let input=LiveInputSession(focus:focus,dictionary:GuidanceDictionary(),sink:GuidanceSink(),clock:ClockFake())
        let app=AppComposition(speech:speech,clock:ClockFake(),trigger:trigger,store:StoreFake(),input:input)
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        speech.cleanupFails=true
        trigger.onToggle?(.init(1));await app.session.awaitPreparation();await app.session.awaitCleanup()
        #expect(app.session.state.phase == .stopping && app.session.state.lastError == .cleanup)
        #expect(app.model.errorText=="終了処理が完了していません" && speech.starts==0)
    }

    @Test func rejectedStartIsSilentAndOneKeyPressRetriesWithoutOldCallbacksInterfering() async throws {
        let focus=GuidanceFocus(),sink=GuidanceSink(),trigger=TriggerFake()
        let input=LiveInputSession(focus:focus,dictionary:GuidanceDictionary(),sink:sink,clock:ClockFake())
        let app=AppComposition(speech:SpeechFake(),clock:ClockFake(),trigger:trigger,store:StoreFake(),input:input)
        var cues:[RecordingSoundCue]=[];app.onSoundCue={cue,completion in cues.append(cue);completion()}
        trigger.onToggle?(.init(1));let old=try #require(app.session.state.session)
        await app.session.awaitPreparation();await app.session.awaitCleanup()
        #expect(app.model.errorText=="入力欄を確認できません" && app.model.recoveryHelp != nil)
        #expect(cues.isEmpty && sink.calls==0)
        focus.snapshot = .init(target:.init(id:.init(process:1,element:1),capability:.editable),epoch:.init(2))
        trigger.onToggle?(.init(1))
        #expect(app.model.errorText==nil && app.model.recoveryHelp==nil)
        await app.session.awaitPreparation()
        #expect(app.session.state.phase == .listening && cues == [.start])
        input.onTargetChanged?(old,.init(3),.unavailable)
        app.session.send(.failed(old,.target(.protected)))
        #expect(app.session.state.phase == .listening && app.session.state.lastError==nil)
        trigger.onManualInput?()
        focus.onChange?(.init(target:.init(id:nil,capability:.unavailable),epoch:.init(3)))
        await app.session.awaitCleanup()
        #expect(app.model.errorText==nil && app.model.recoveryHelp==nil && cues == [.start,.stop])
        #expect(app.session.state.phase == .idle && sink.calls==0)
    }
}
