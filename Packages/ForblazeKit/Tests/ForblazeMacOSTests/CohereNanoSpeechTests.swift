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

    func stop() {isRunning=false;samples=nil}
}

private actor TranscriptionProbe {
    var frameCounts:[Int]=[]
    func recognize(_ samples:[Float]) -> String {
        frameCounts.append(samples.count)
        return "音声入力の確認です。"
    }
}

@MainActor struct CohereNanoSpeechTests {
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
