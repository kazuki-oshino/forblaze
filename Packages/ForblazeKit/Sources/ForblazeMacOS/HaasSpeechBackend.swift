import ForblazeApplication
import ForblazeCore

@MainActor final class HaasSpeechBackend: SpeechBackend {
    private let clock: any SessionClock
    private let capture: any MicrophoneCapturing
    private let recognizer: any StreamingRecognizer
    private let gate = AudioGate()
    private let peak = StreamQueuePeak(capacity: 32)
    private var input: AsyncThrowingStream<AudioSamples, Error>.Continuation?
    private var output: AsyncThrowingStream<RecognitionResult, Error>.Continuation?
    private var conversion: Task<Int, Error>?
    private var recognition: Task<String, Error>?
    private var active: SessionID?
    private var segment = SegmentID()
    private var latest = ""
    var onLevel: ((Float) -> Void)?
    var finalizationLimit: Duration { .seconds(60) }
    var resourceSnapshot: SpeechResourceSnapshot? {
        .init(rawAudioPeak: peak.value, analyzerInputPeak: 0, recognitionPeak: 0,
              audioStreams: input == nil ? 0 : 1, resultStreams: output == nil ? 0 : 1,
              captureRunning: capture.isRunning)
    }

    init(clock: any SessionClock, capture: any MicrophoneCapturing = MicrophoneCapture(),
         recognizer: any StreamingRecognizer) {
        self.clock = clock
        self.capture = capture
        self.recognizer = recognizer
    }

    func prepare(session: SessionID, farField: Bool, vocabulary: RecognitionVocabulary) async throws
        -> AsyncThrowingStream<RecognitionResult, Error> {
        let converter = try AudioConversion.cohereRecording()
        let raw = AsyncThrowingStream<AudioSamples, Error>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let pcm = AsyncThrowingStream<[Float], Error>.makeStream()
        let result = AsyncThrowingStream<RecognitionResult, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        active = session
        segment = SegmentID()
        latest = ""
        peak.reset()
        input = raw.continuation
        output = result.continuation

        // 推論が遅れてもマイクのキューを塞がない。変換済みの音声は録音上限まで。
        conversion = Task { [weak self] in
            var count = 0
            func append(_ samples: [Float]) throws {
                guard !samples.isEmpty else { return }
                count += samples.count
                guard count <= AudioConversion.cohereMaximumSamples else { throw SessionFailure.recordingLimit }
                pcm.continuation.yield(samples)
            }
            do {
                for try await frame in raw.stream {
                    try Task.checkCancellation()
                    if let channel = frame.channels.first, !channel.isEmpty {
                        self?.onLevel?((channel.reduce(Float(0)) { $0 + $1 * $1 } / Float(channel.count)).squareRoot())
                    }
                    try append(try await converter.convertMonoFloatSamples(frame))
                }
                try Task.checkCancellation()
                try append(try await converter.finishMonoFloatSamples())
                pcm.continuation.finish()
                return count
            } catch {
                let failure = (error as? SessionFailure) ?? .audioDevice
                result.continuation.finish(throwing: failure)
                pcm.continuation.finish(throwing: failure)
                throw failure
            }
        }
        recognition = Task { [weak self, recognizer] in
            do {
                return try await recognizer.recognize(pcm.stream, terms: vocabulary.terms) { [weak self] text, count in
                    await self?.preview(text, count: count, session: session)
                }
            } catch {
                let failure = (error as? SessionFailure) ?? .recognition
                result.continuation.finish(throwing: failure)
                throw failure
            }
        }
        return result.stream
    }

    private func preview(_ text: String, count: Int, session: SessionID) {
        guard active == session, gate.isOpen, latest != text else { return }
        latest = text
        publish(text, session: session, count: count, final: false)
    }

    private func publish(_ text: String, session: SessionID, count: Int, final: Bool) {
        guard text.count <= RetentionLimits.recordingCharacters else {
            output?.finish(throwing: SessionFailure.recognition)
            return
        }
        let range = AudioRange(0, Double(count) / Double(AudioConversion.cohereSampleRate))
        output?.yield(.init(session: session, segment: segment, range: range, text: text,
                            isFinal: final, emittedAt: clock.elapsed))
    }

    func startCapture(bufferSize: SpeechBufferSize) throws {
        guard let input else { throw SessionFailure.audioDevice }
        try capture.start(bufferSize: bufferSize, gate: gate, samples: input, peak: peak)
    }

    func closeInput() { gate.set(false) }

    func stopCapture() async {
        closeInput()
        capture.stop()
        input?.finish()
        input = nil
    }

    func finalize() async throws {
        guard let session = active, let conversion, let recognition, let output else { return }
        defer { output.finish() }
        let count = try await conversion.value
        let text = try await recognition.value
        try Task.checkCancellation()
        guard session == active, !text.isEmpty || !latest.isEmpty else { return }
        publish(text, session: session, count: count, final: true)
    }

    func cancel() async {
        active = nil
        conversion?.cancel()
        recognition?.cancel()
        output?.finish()
        await stopCapture()
        _ = await conversion?.result
        _ = await recognition?.result
        conversion = nil
        recognition = nil
        output = nil
        latest = ""
    }
}
