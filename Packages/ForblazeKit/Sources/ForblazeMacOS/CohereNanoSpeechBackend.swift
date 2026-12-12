import AVFoundation
import ForblazeApplication
import ForblazeCore

@MainActor final class CohereNanoSpeechBackend: SpeechBackend {
    static let sampleRate=AudioConversion.cohereSampleRate
    private static let maximumSamples=AudioConversion.cohereMaximumSamples
    private static let firstPreviewSamples=sampleRate*12/10
    private static let previewIntervalSamples=sampleRate*8/10
    private static let previewWindowSamples=sampleRate*12

    private struct Preview {
        var startSample=0
        var nextSample:Int
        var prefix=""
        var latest=""
    }

    var onLevel:((Float)->Void)?
    var onProgress:((Double)->Void)?
    var finalizationLimit:Duration {.seconds(60)}
    var resourceSnapshot:SpeechResourceSnapshot? {
        .init(rawAudioPeak:rawPeak.value,analyzerInputPeak:0,recognitionPeak:0,
              audioStreams:samples == nil ? 0 : 1,resultStreams:output == nil ? 0 : 1,captureRunning:capture.isRunning)
    }

    private let capture:any MicrophoneCapturing
    private let clock:any SessionClock
    private let transcribe:@Sendable ([Float]) async throws -> String
    private let accepting=AudioGate()
    private let rawPeak=StreamQueuePeak(capacity:32)
    private var samples:AsyncThrowingStream<AudioSamples,Error>.Continuation?
    private var output:AsyncThrowingStream<RecognitionResult,Error>.Continuation?
    private var collection:Task<[Float],Error>?
    private var previewTask:Task<Void,Never>?
    private var finalizer: CohereFinalizer?
    private var preview=Preview(nextSample:firstPreviewSamples)
    private var active:SessionID?
    private var segment=SegmentID()

    init(clock:any SessionClock,capture:any MicrophoneCapturing=MicrophoneCapture(),
         transcribe:@escaping @Sendable ([Float]) async throws -> String) {
        self.clock=clock;self.capture=capture;self.transcribe=transcribe
    }

    func prepare(session:SessionID,farField:Bool,vocabulary:RecognitionVocabulary) async throws -> AsyncThrowingStream<RecognitionResult,Error> {
        let worker=try AudioConversion.cohereRecording()
        let input=AsyncThrowingStream<AudioSamples,Error>.makeStream(bufferingPolicy:.bufferingOldest(32))
        let result=AsyncThrowingStream<RecognitionResult,Error>.makeStream(bufferingPolicy:.bufferingNewest(1))
        rawPeak.reset()
        finalizer = CohereFinalizer(transcribe: transcribe)
        active=session;samples=input.continuation;output=result.continuation
        segment=SegmentID();preview=Preview(nextSample:Self.firstPreviewSamples)
        collection=Task { [weak self] in
            var pcm:[Float]=[]
            do {
                for try await frame in input.stream {
                    try Task.checkCancellation()
                    if let channel=frame.channels.first,!channel.isEmpty {
                        self?.onLevel?((channel.reduce(Float(0)) {$0+$1*$1}/Float(channel.count)).squareRoot())
                    }
                    let converted=try await worker.convertMonoFloatSamples(frame)
                    guard pcm.count+converted.count<=Self.maximumSamples else {throw SessionFailure.recordingLimit}
                    pcm.append(contentsOf:converted)
                    self?.schedulePreview(pcm,session:session)
                }
                try Task.checkCancellation()
                pcm.append(contentsOf:try await worker.finishMonoFloatSamples())
                return pcm
            } catch {
                result.continuation.finish(throwing:(error as? SessionFailure) ?? .audioDevice)
                throw error
            }
        }
        return result.stream
    }

    private func schedulePreview(_ pcm:[Float],session:SessionID) {
        guard active==session,accepting.isOpen,previewTask==nil,let finalizer else {return}
        // Nanoは仮表示にも同じモデルを使う。先読み中は二重起動しない。
        finalizer.advance(pcm)
        guard !finalizer.isBusy else {return}
        if finalizer.consumed > preview.startSample {
            preview.startSample = finalizer.consumed
            preview.nextSample = finalizer.consumed + Self.firstPreviewSamples
            preview.prefix = finalizer.prefix
        }
        guard pcm.count>=preview.nextSample else {return}
        let limit=preview.startSample+Self.previewWindowSamples
        let end=min(pcm.count,limit)
        let audio=Array(pcm[preview.startSample..<end])
        preview.nextSample=min(end+Self.previewIntervalSamples,limit)
        previewTask=Task { [weak self,transcribe] in
            defer {self?.previewTask=nil}
            guard !Task.isCancelled else {return}
            let text=try? await transcribe(audio)
            guard !Task.isCancelled,let self,self.active==session,self.accepting.isOpen else {return}
            if let text,!text.isEmpty {
                let snapshot=CohereFinalizer.join(self.preview.prefix, text)
                if snapshot != self.preview.latest,snapshot.count<=RetentionLimits.recordingCharacters {
                    self.preview.latest=snapshot
                    let range=AudioRange(0,Double(end)/Double(Self.sampleRate))
                    self.output?.yield(.init(session:session,segment:self.segment,range:range,text:snapshot,isFinal:false,emittedAt:self.clock.elapsed))
                }
            }
            if end==limit {
                // 次の推論窓に進んでも、前の窓の文字は確定まで同じ編集区間に残す。
                self.preview.prefix=self.preview.latest
                self.preview.startSample=end
                self.preview.nextSample=end+Self.firstPreviewSamples
            }
        }
    }

    func startCapture(bufferSize:SpeechBufferSize) throws {
        guard let samples else {throw SessionFailure.audioDevice}
        try capture.start(bufferSize:bufferSize,gate:accepting,samples:samples,peak:rawPeak)
    }

    func closeInput() {
        accepting.set(false)
        previewTask?.cancel()
    }

    func stopCapture() async {
        closeInput()
        capture.stop()
        samples?.finish();samples=nil
    }

    func finalize() async throws {
        guard let session=active,let output,let collection,let finalizer else {return}
        defer {output.finish()}
        let pcm=try await collection.value
        // 同じモデル上で仮表示と確定の推論を重ねない。
        await previewTask?.value
        try Task.checkCancellation()
        guard active==session,pcm.count>=160 else {return}
        let text=try await finalizer.finish(pcm)
        try Task.checkCancellation()
        guard active==session,!text.isEmpty || !preview.latest.isEmpty else {return}
        guard text.count<=RetentionLimits.recordingCharacters else {throw SessionFailure.recognition}
        let range=AudioRange(0,Double(pcm.count)/Double(Self.sampleRate))
        output.yield(.init(session:session,segment:segment,range:range,text:text,isFinal:true,emittedAt:clock.elapsed))
    }

    func cancel() async {
        active=nil;closeInput()
        collection?.cancel()
        await finalizer?.cancel();finalizer=nil
        samples?.finish();output?.finish()
        _=await collection?.result
        await previewTask?.value
        collection=nil;samples=nil;output=nil
        preview=Preview(nextSample:Self.firstPreviewSamples)
    }
}
