import ForblazeApplication
import ForblazeCore
import Testing
@testable import ForblazeMacOS

@MainActor private final class TestMicrophone: MicrophoneCapturing {
    var isRunning=false
    var samples:AsyncThrowingStream<AudioSamples,Error>.Continuation?

    func start(bufferSize:SpeechBufferSize,gate:AudioGate,
               samples:AsyncThrowingStream<AudioSamples,Error>.Continuation,peak:StreamQueuePeak) throws {
        self.samples=samples;isRunning=true;gate.set(true)
    }

    func feedAudio() {
        let wave=(0..<4_800).map {Float($0%100)/500}
        samples?.yield(.init(sampleRate:48_000,channels:[wave,wave]))
    }

    func feed(_ frames:[Float]) {
        samples?.yield(.init(sampleRate:16_000,channels:[frames]))
    }

    func stop() {isRunning=false;samples=nil}
}

private actor TranscriptionProbe {
    var frameCounts:[Int]=[]
    func recognize(_ samples:[Float]) -> String {
        frameCounts.append(samples.count)
        return "音声入力の確認です。"
    }
}

private actor PreviewProbe {
    private let release=AsyncStream<Void>.makeStream()
    private(set) var audio:[[Float]]=[]

    func recognize(_ samples:[Float]) async -> String {
        audio.append(samples)
        switch audio.count {
        case 1:return "仮表示です。"
        case 2:
            var iterator=release.stream.makeAsyncIterator()
            _=await iterator.next()
            return "停止後に届いた仮表示です。"
        default:return "全録音から確定しました。"
        }
    }
}

@MainActor struct CohereNanoSpeechTests {
    @Test func previewsDuringCaptureThenFinalizesAllAudioAndIgnoresStalePreview() async throws {
        let microphone=TestMicrophone(),probe=PreviewProbe()
        let backend=CohereNanoSpeechBackend(clock:MonotonicSessionClock(),capture:microphone,transcribe:{await probe.recognize($0)})
        let session=SessionID()
        let stream=try await backend.prepare(session:session,farField:true,vocabulary:.init())
        var results:[RecognitionResult]=[]
        let receiver=Task {
            for try await result in stream {results.append(result)}
        }
        try backend.startCapture(bufferSize:.standard)
        let head=[Float](repeating:0.1,count:20_800)
        microphone.feed(head)
        let firstDeadline=ContinuousClock.now.advanced(by:.seconds(2))
        while results.isEmpty,ContinuousClock.now<firstDeadline {try await Task.sleep(for:.milliseconds(5))}
        #expect(results.map(\.text)==["仮表示です。"])
        #expect(results.allSatisfy {!$0.isFinal && $0.session==session})

        let middle=[Float](repeating:0.2,count:14_400)
        microphone.feed(middle)
        let secondDeadline=ContinuousClock.now.advanced(by:.seconds(2))
        while await probe.audio.count<2,ContinuousClock.now<secondDeadline {try await Task.sleep(for:.milliseconds(5))}
        #expect(await probe.audio == [head,head+middle])

        let tail=[Float](repeating:0.3,count:3_200)
        microphone.feed(tail)
        await backend.stopCapture()
        try await backend.finalize()
        try await receiver.value
        let result=try #require(results.last)
        #expect(result.isFinal && result.text=="全録音から確定しました。")
        #expect(result.range==AudioRange(0,2.4))
        #expect(results.map(\.text)==["仮表示です。","全録音から確定しました。"])
        #expect(results.first?.segment==result.segment)
        #expect(await probe.audio == [head,head+middle,head+middle+tail])
        await backend.cancel()
    }

    @Test func keepsEarlierPreviewTextAndClearsItWhenFullAudioRecognizesSilence() async throws {
        let microphone=TestMicrophone()
        let backend=CohereNanoSpeechBackend(clock:MonotonicSessionClock(),capture:microphone,transcribe:{audio in
            if audio.count>192_000 {return ""}
            return audio.first==0.1 ? "最初の文。" : "続きの文。"
        })
        let stream=try await backend.prepare(session:SessionID(),farField:true,vocabulary:.init())
        var results:[RecognitionResult]=[]
        let receiver=Task {
            for try await result in stream {results.append(result)}
        }
        try backend.startCapture(bufferSize:.standard)
        microphone.feed([Float](repeating:0.1,count:192_000))
        let firstDeadline=ContinuousClock.now.advanced(by:.seconds(2))
        while results.isEmpty,ContinuousClock.now<firstDeadline {try await Task.sleep(for:.milliseconds(5))}
        microphone.feed([Float](repeating:0.2,count:20_800))
        let secondDeadline=ContinuousClock.now.advanced(by:.seconds(2))
        while results.count<2,ContinuousClock.now<secondDeadline {try await Task.sleep(for:.milliseconds(5))}
        #expect(results.map(\.text)==["最初の文。","最初の文。続きの文。"])
        await backend.stopCapture()
        try await backend.finalize()
        try await receiver.value
        #expect(results.last?.text=="" && results.last?.isFinal==true)
        #expect(Set(results.map(\.segment)).count==1)
        await backend.cancel()
    }

    @Test func publishesOneFinalResultOnlyAfterStop() async throws {
        let microphone=TestMicrophone(),probe=TranscriptionProbe()
        let backend=CohereNanoSpeechBackend(clock:MonotonicSessionClock(),capture:microphone,transcribe:{await probe.recognize($0)})
        let session=SessionID()
        let stream=try await backend.prepare(session:session,farField:true,vocabulary:.init())
        try backend.startCapture(bufferSize:.standard)
        microphone.feedAudio()
        #expect(await probe.frameCounts.isEmpty)

        await backend.stopCapture()
        #expect(await probe.frameCounts.isEmpty && !microphone.isRunning)
        try await backend.finalize()
        var iterator=stream.makeAsyncIterator()
        let result=try #require(try await iterator.next())
        #expect(result.session==session && result.isFinal && result.text=="音声入力の確認です。")
        #expect(result.range==AudioRange(0,0.1))
        #expect(try await iterator.next()==nil)
        #expect(await probe.frameCounts == [1_600])
        await backend.cancel()
    }

    @Test func cancelDiscardsAudioWithoutTranscription() async throws {
        let microphone=TestMicrophone(),probe=TranscriptionProbe()
        let backend=CohereNanoSpeechBackend(clock:MonotonicSessionClock(),capture:microphone,transcribe:{await probe.recognize($0)})
        let stream=try await backend.prepare(session:SessionID(),farField:true,vocabulary:.init())
        try backend.startCapture(bufferSize:.standard)
        microphone.feedAudio()
        await backend.stopCapture()
        await backend.cancel()
        try await backend.finalize()
        var iterator=stream.makeAsyncIterator()
        #expect(try await iterator.next()==nil)
        #expect(await probe.frameCounts.isEmpty)
    }
}

private actor ChunkProbe {
    private(set) var calls: [[Float]] = []
    func transcribe(_ audio: [Float], failFirst: Bool) throws -> String {
        calls.append(audio)
        if failFirst && calls.count == 1 { throw SessionFailure.recognition }
        return audio.contains(0.1) ? (audio.contains(0.2) ? "全体。" : "前半。") : "後半。"
    }
}

extension CohereNanoSpeechTests {
    @Test(arguments: [false, true])
    func precomputesOnlyAtAPauseAndFallsBackToAllAudioOnError(failFirst: Bool) async throws {
        let microphone = TestMicrophone(), probe = ChunkProbe()
        let backend = CohereNanoSpeechBackend(clock: MonotonicSessionClock(), capture: microphone) {
            try await probe.transcribe($0, failFirst: failFirst)
        }
        let stream = try await backend.prepare(session: SessionID(), farField: false, vocabulary: .init())
        try backend.startCapture(bufferSize: .standard)
        let first = [Float](repeating: 0.1, count: 16_000 * 13) + [Float](repeating: 0, count: 9_600)
        let last = [Float](repeating: 0.2, count: 8_000)
        microphone.feed(first)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await probe.calls.isEmpty, ContinuousClock.now < deadline {try await Task.sleep(for: .milliseconds(5))}
        #expect(await probe.calls.first?.last == 0)
        microphone.feed(last)
        await backend.stopCapture()
        try await backend.finalize()
        var finals: [String] = []
        for try await result in stream where result.isFinal { finals.append(result.text) }
        #expect(finals == [failFirst ? "全体。" : "前半。後半。"])
        let calls = await probe.calls
        #expect(calls.count == 2)
        let complete = failFirst ? calls.last : calls.flatMap { $0 }
        #expect(complete == first + last)
        await backend.cancel()
    }
}

extension CohereNanoSpeechTests {
    @Test func continuousSpeechIsNeverCutOnATimer() async throws {
        let probe = ChunkProbe()
        let finalizer = CohereFinalizer { try await probe.transcribe($0, failFirst: false) }
        let audio = [Float](repeating: 0.1, count: 16_000 * 21) + [Float](repeating: 0, count: 7_900)
        finalizer.advance(audio)
        #expect(!finalizer.isBusy)
        #expect(try await finalizer.finish(audio) == "前半。")
        #expect(await probe.calls.map(\.count) == [audio.count])
    }

    @Test func emptyTailRecognitionRetriesTheOriginalRecordingWithoutDuplicatingPrefix() async throws {
        let probe = ChunkProbe()
        let finalizer = CohereFinalizer { audio in
            let text = try await probe.transcribe(audio, failFirst: false)
            return text == "後半。" ? "" : text
        }
        let audio = [Float](repeating: 0.1, count: 16_000 * 13) + [Float](repeating: 0, count: 8_800)
        finalizer.advance(audio)
        let recording = audio + [Float](repeating: 0.2, count: 16_000)
        #expect(try await finalizer.finish(recording) == "全体。")
        #expect(await probe.calls.count == 3)
        #expect(await probe.calls.last?.count == recording.count)
    }

    @Test func cancellationStopsPendingWorkWithoutStartingAnotherRequest() async throws {
        let started = AsyncStream<Void>.makeStream()
        let probe = ChunkProbe()
        let finalizer = CohereFinalizer { audio in
            _ = try await probe.transcribe(audio, failFirst: false)
            started.continuation.yield(())
            try await Task.sleep(for: .seconds(15))
            return "取り消した認識"
        }
        let audio = [Float](repeating: 0.1, count: 16_000 * 13) + [Float](repeating: 0, count: 8_800)
        finalizer.advance(audio)
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        let task = Task { try await finalizer.finish(audio) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await finalizer.cancel()
        #expect(!finalizer.isBusy && finalizer.prefix.isEmpty)
        #expect(await probe.calls.count == 1)
    }

    @Test func multiplePausesPreserveEverySampleInOrder() async throws {
        let probe = ChunkProbe()
        let finalizer = CohereFinalizer { try await probe.transcribe($0, failFirst: false) }
        var audio: [Float] = []
        for value: Float in [0.1, 0.2] {
            audio += [Float](repeating: value, count: 16_000 * 13)
            for _ in 0..<6 {
                audio += [Float](repeating: 0, count: 1_600)
                finalizer.advance(audio)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while finalizer.isBusy && ContinuousClock.now < deadline {try await Task.sleep(for: .milliseconds(1))}
        }
        audio += [Float](repeating: 0.1, count: 4_800)
        #expect(try await finalizer.finish(audio) == "前半。後半。前半。")
        let assembled = await probe.calls.flatMap { $0 }
        #expect(assembled.elementsEqual(audio))
        #expect(CohereFinalizer.join("Swift", "UI") == "Swift UI")
    }
}

private actor HaasProbe: StreamingRecognizer {
    var samples: [Float] = []
    var terms: [String] = []
    var finishes = 0

    func recognize(_ audio: AsyncThrowingStream<[Float], Error>, terms: [String],
                   preview: @Sendable (String, Int) async -> Void) async throws -> String {
        self.terms = terms
        for try await frame in audio {
            samples += frame
            await preview("途中", samples.count)
        }
        try Task.checkCancellation()
        finishes += 1
        return "途中と末尾"
    }
}

@MainActor struct HaasSpeechTests {
    @Test func incrementalAudioAndSingleFinal() async throws {
        let mic = TestMicrophone(), probe = HaasProbe()
        let backend = HaasSpeechBackend(clock: MonotonicSessionClock(), capture: mic, recognizer: probe)
        let id = SessionID()
        let results = try await backend.prepare(session: id, farField: false, vocabulary: .init(terms: ["Forblaze"]))
        var received: [RecognitionResult] = []
        let read = Task { for try await result in results { received.append(result) } }
        try backend.startCapture(bufferSize: .standard)
        let head = [Float](repeating: 0.1, count: 16_000)
        let tail = [Float](repeating: 0.2, count: 3_200)
        mic.feed(head)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while received.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(received.first?.isFinal == false)
        mic.feed(tail)
        await backend.stopCapture()
        try await backend.finalize()
        try await read.value
        #expect(received.map(\.text) == ["途中", "途中と末尾"])
        #expect(received.last?.isFinal == true)
        #expect(received.last?.range == AudioRange(0, 1.2))
        #expect(received.first?.segment == received.last?.segment)
        #expect(await probe.samples == head + tail)
        #expect(await probe.terms == ["Forblaze"])
        #expect(await probe.finishes == 1)
        await backend.cancel()
    }

    @Test func cancelDoesNotPublishAndNextRecordingStartsFresh() async throws {
        let mic = TestMicrophone(), probe = HaasProbe()
        let backend = HaasSpeechBackend(clock: MonotonicSessionClock(), capture: mic, recognizer: probe)
        let first = try await backend.prepare(session: SessionID(), farField: false, vocabulary: .init())
        try backend.startCapture(bufferSize: .standard)
        mic.feedAudio()
        await backend.cancel()
        #expect(!mic.isRunning)
        for try await item in first { #expect(!item.isFinal) }

        let id = SessionID()
        let second = try await backend.prepare(session: id, farField: false, vocabulary: .init())
        try backend.startCapture(bufferSize: .standard)
        mic.feed([Float](repeating: 0.1, count: 4_000))
        await backend.stopCapture()
        try await backend.finalize()
        var items: [RecognitionResult] = []
        for try await item in second { items.append(item) }
        #expect(items.count == 1)
        #expect(items.first?.session == id && items.first?.isFinal == true)
        #expect(items.first?.range == AudioRange(0, 0.25))
        await backend.cancel()
    }

    @Test func independentOfAppleRecognition() {
        let availability = Availability(permissions: [.inputMonitoring: .granted, .accessibility: .granted,
            .microphone: .granted, .speech: .denied], model: .installed, eventTap: .available, speechEngine: .haas)
        #expect(availability.canStart)
        #expect(!SpeechEngine.haas.usesSpeechCPP)
    }
}
