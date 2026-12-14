import Testing
import ForblazeTestSupport
import ForblazeCore
import ForblazeApplication
@testable import ForblazeMacOS
@MainActor final class FakeSpeechBackend:SpeechBackend {
    var calls:[String]=[]
    var resourceSnapshot:SpeechResourceSnapshot?
    var onObservation:((SpeechObservation)->Void)?
    var failCapture=false
    var prepareGate:ControlledGate<Bool>?
    let preparing=ControlledGate<Bool>()
    let stream=AsyncThrowingStream<RecognitionResult,Error>.makeStream()
    var vocabularies:[RecognitionVocabulary]=[]
    func prepare(session:SessionID,farField:Bool,vocabulary:RecognitionVocabulary) async throws -> AsyncThrowingStream<RecognitionResult,Error> {vocabularies.append(vocabulary);calls.append("prepare");await preparing.send(true);if let prepareGate {_=await prepareGate.next()};return stream.stream}
    var captureSizes:[SpeechBufferSize]=[]
    var warmups:[Bool]=[]
    var preparationClosed=false
    func maintainPreparation(enabled:Bool,farField:Bool) {warmups.append(enabled)}
    func closePreparation() async {preparationClosed=true}
    func startCapture(bufferSize:SpeechBufferSize) throws {captureSizes.append(bufferSize);calls.append("capture");if failCapture {throw SessionFailure.audioDevice}}
    func closeInput() {calls.append("close")}
    func stopCapture() async {calls.append("release")}
    func finalize() async throws {calls.append("finalize");stream.continuation.finish()}
    func cancel() async {calls.append("cancel");stream.continuation.finish();resourceSnapshot = .init()}
}
@MainActor struct AppleSpeechTests {
    @Test func speechCPPNanoSelectionUsesItsOwnBackend() async throws {
        let apple=FakeSpeechBackend(),nano=FakeSpeechBackend(),speechCPP=FakeSpeechBackend(),speechCPPNano=FakeSpeechBackend()
        let service=AppleSpeechService(backend:apple,nano:nano,speechCPP:speechCPP,speechCPPNano:speechCPPNano)
        service.selectEngine(.cohereSpeechCPPNano)
        _=try await service.start(session:SessionID())
        service.closeInput();await service.stopAudio();try await service.finalize()
        #expect(speechCPPNano.calls==["prepare","capture","close","release","finalize"])
        #expect(apple.calls.isEmpty && nano.calls.isEmpty && speechCPP.calls.isEmpty)
        try await service.cancel()
        await service.closePreparation()
        #expect(speechCPPNano.preparationClosed)
    }

    @Test func speechCPPSelectionUsesItsOwnBackend() async throws {
        let apple=FakeSpeechBackend(),full=FakeSpeechBackend(),speechCPP=FakeSpeechBackend()
        let service=AppleSpeechService(backend:apple,full:full,speechCPP:speechCPP)
        service.selectEngine(.cohereSpeechCPP)
        _=try await service.start(session:SessionID())
        service.closeInput();await service.stopAudio();try await service.finalize()
        #expect(speechCPP.calls==["prepare","capture","close","release","finalize"])
        #expect(apple.calls.isEmpty && full.calls.isEmpty)
        try await service.cancel()
    }

    @Test func rexPrefixPreservesSpeechReceivedDuringInference() throws {
        let id = SessionID(), segment = SegmentID(), next = SegmentID()
        var preview = ApplePreviewTranscript(segment: segment, acceptsPrefixes: true)
        func raw(_ text: String, _ start: Double, _ end: Double, final: Bool = false) -> RecognitionResult {
            .init(session: id, segment: next, range: .init(start, end), text: text, isFinal: final)
        }
        _ = preview.append(.init(session: id, segment: SegmentID(), range: .init(0, 6), text: "誤変換", isFinal: true), from: .fast)
        _ = preview.append(raw("つづ", 6.6, 7), from: .fast)
        let update = preview.confirm("確定。", through: 6.25, session: id, at: .seconds(7))
        let confirmed = try #require(update)
        #expect(confirmed.text == "確定。つづ")
        #expect(!confirmed.isFinal && confirmed.segment == segment && confirmed.range.end == 7)
        #expect(preview.append(raw("続き", 6.6, 8, final: true), from: .fast)?.text == "確定。続き")
        #expect(preview.confirm("確定、続き。", through: 13, session: id, at: .seconds(14))?.text == "確定、続き。")
        #expect(preview.append(raw("遅延", 8, 12), from: .fast) == nil)
        #expect(preview.append(raw("別経路", 14, 15), from: .dictation) == nil)
        #expect(preview.append(raw("次", 14, 15), from: .fast)?.text == "確定、続き。次")
    }

    @Test func hybridKeepsEveryAppleSegmentEditableForTheFullResult() throws {
        let session=SessionID(),first=SegmentID(),second=SegmentID(),edit=SegmentID()
        var preview=ApplePreviewTranscript(segment:edit)
        let raw:[RecognitionResult]=[
            .init(session:session,segment:first,range:.init(0,1),text:"最初。",isFinal:true),
            .init(session:session,segment:second,range:.init(1,2),text:"続きを表示。",isFinal:false),
            .init(session:session,segment:second,range:.init(1,3),text:"続きです。",isFinal:true)
        ]
        let received=raw.compactMap {preview.append($0)}
        #expect(received.map(\.text)==["最初。","最初。続きを表示。","最初。続きです。"])
        #expect(received.allSatisfy {$0.segment==edit && !$0.isFinal && $0.range.start==0})
        var planner=InjectionPlanner()
        for result in received {
            let value=SegmentText(id:result.segment,range:result.range,text:result.text,isFinal:result.isFinal)
            let patch=try #require(planner.plan(value))
            planner.acknowledge(value,deleted:patch.deleteCount,inserted:patch.insertion,completed:true)
        }
        let final=SegmentText(id:edit,range:.init(0,4),text:"全文の確定です。",isFinal:true)
        #expect(planner.plan(final)==TextEdit(deleteCount:8,insertion:"全文の確定です。"))
    }

    @Test(arguments:[ApplePreviewTranscript.Source.dictation,.fast])
    func firstRecognizableTextKeepsTheSameSourceForTheSession(winner:ApplePreviewTranscript.Source) throws {
        let session=SessionID(),edit=SegmentID()
        var preview=ApplePreviewTranscript(segment:edit)
        let other:ApplePreviewTranscript.Source=winner == .dictation ? .fast : .dictation
        func raw(_ text:String,range:AudioRange = .init(0,1),final:Bool=false) -> RecognitionResult {
            .init(session:session,segment:SegmentID(),range:range,text:text,isFinal:final)
        }
        let punctuation=preview.append(raw(" … "),from:other)
        let first=preview.append(raw("先に見えた"),from:winner)
        let late=preview.append(raw("後から届いた",final:true),from:other)
        let cleared=preview.append(raw("",range:.init(0,2)),from:winner)
        #expect(punctuation==nil)
        #expect(first?.text=="先に見えた")
        #expect(late==nil)
        #expect(cleared?.text=="")
        _=preview.append(raw("最初。",range:.init(0,2),final:true),from:winner)
        let continued=preview.append(raw("続き。",range:.init(2,3)),from:winner)
        let next=try #require(continued)
        #expect(next.text=="最初。続き。" && next.segment==edit && !next.isFinal)
    }

    @Test func bufferSizeIsFixedBeforeAsynchronousPreparationAndWarmupRequiresOptIn() async throws {
        let backend=FakeSpeechBackend(),service=AppleSpeechService(backend:backend),gate=ControlledGate<Bool>()
        service.setPreparationAvailable(true)
        #expect(backend.warmups.last==false)
        service.prewarmEnabled=true
        #expect(backend.warmups.last==true)
        service.bufferSize = .small;backend.prepareGate=gate
        let task=Task {try await service.start(session:SessionID())}
        _=await backend.preparing.next()
        service.bufferSize = .standard
        await gate.send(true);_=try await task.value
        #expect(backend.captureSizes==[.small])
        service.setPreparationAvailable(false)
        #expect(backend.warmups.last==false)
        try await service.cancel()
        #expect(backend.warmups.last==false)
    }
    @Test func vocabularyIsPassedBeforeCaptureAndDoesNotLeakToTheNextSession() async throws {
        let backend=FakeSpeechBackend(),service=AppleSpeechService(backend:backend)
        _=try await service.start(session:SessionID(),vocabulary:RecognitionVocabulary(terms:["GraphQL"]))
        #expect(backend.vocabularies.last?.terms==["GraphQL"])
        #expect(backend.calls.prefix(2)==["prepare","capture"])
        try await service.cancel()
        _=try await service.start(session:SessionID())
        #expect(backend.vocabularies.last?.terms==[])
        try await service.cancel()
    }
    @Test func forwardsResourceCountsAndReportsReleaseAfterCancellation() async throws {
        let backend=FakeSpeechBackend(),service=AppleSpeechService(backend:backend)
        #expect(service.resourceSnapshot==nil)
        backend.resourceSnapshot = .init(rawAudioPeak:3,analyzerInputPeak:2,recognitionPeak:1,audioStreams:2,resultStreams:1,captureRunning:true)
        _=try await service.start(session:SessionID())
        #expect(service.resourceSnapshot==backend.resourceSnapshot)
        try await service.cancel()
        #expect(service.resourceSnapshot == .init())
    }

    @Test func rawRangesAndFailureStageAreRetainedWithoutTextAndBounded() async throws {
        let backend=FakeSpeechBackend(),service=AppleSpeechService(backend:backend)
        _=try await service.start(session:SessionID())
        for number in 0..<100 {backend.onObservation?(.init(.accepted,range:.init(0,Double(number+1)),isFinal:false))}
        backend.onObservation?(.init(.rejectedRange,range:.init(0.8,100),isFinal:true))
        #expect(service.observations.count==64)
        #expect(service.observations.last?.kind == .rejectedRange && service.observations.last?.isFinal==true)
        #expect(service.observations.last?.range == .init(0.8,100))
        try await service.cancel()
        _=try await service.start(session:SessionID())
        #expect(service.observations.isEmpty)
        backend.onObservation?(.init(.resultsFailed,errorCode:42))
        #expect(service.observations.last?.errorCode==42)
        try await service.cancel()
    }

    @Test func capturesAfterPreparationAndReleasesBeforeFinalization() async throws {
        let b=FakeSpeechBackend(),s=AppleSpeechService(backend:FakeSpeechBackend())
        let service=AppleSpeechService(backend:b)
        _=try await service.start(session:SessionID())
        #expect(b.calls == ["prepare","capture"])
        service.closeInput();await service.stopAudio();try await service.finalize();try await service.cancel()
        #expect(b.calls == ["prepare","capture","close","release","finalize","close","release","cancel"])
        try await s.cancel()
    }
    @Test func cancellationDuringModelPreparationCannotCapture() async throws {
        let b=FakeSpeechBackend(),gate=ControlledGate<Bool>();b.prepareGate=gate
        let service=AppleSpeechService(backend:b)
        let start=Task {try await service.start(session:SessionID())}
        _=await b.preparing.next();start.cancel();try await service.cancel();await gate.send(true)
        do {_=try await start.value;Issue.record("取消が必要")} catch {}
        #expect(!b.calls.contains("capture") && b.calls.contains("release"))
    }
    @Test func captureFailureAlwaysReleases() async {
        let b=FakeSpeechBackend();b.failCapture=true;let service=AppleSpeechService(backend:b)
        do { _=try await service.start(session:SessionID());Issue.record("起動失敗が必要") } catch {}
        #expect(b.calls.contains("release") && b.calls.contains("cancel"))
    }
}
