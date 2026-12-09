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
