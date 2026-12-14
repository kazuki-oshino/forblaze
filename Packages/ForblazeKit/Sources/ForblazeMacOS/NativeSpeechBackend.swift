import Foundation
import AVFoundation
import Speech
import CoreMedia
import Synchronization
import ForblazeCore
import ForblazeApplication
@MainActor final class NativeSpeechBackend:SpeechBackend {
    private struct Prepared {
        let module:DictationTranscriber
        let analyzer:SpeechAnalyzer
        let format:AVAudioFormat
    }
    private let preparation:SpeechPreparationController<Bool,Prepared>
    func maintainPreparation(enabled:Bool,farField:Bool) {
        guard enabled else {preparation.invalidate();return}
        preparation.request(key:farField) {
            let module=ApplePermissionService.module(farField:farField)
            // 未導入の資源を背景でダウンロードしたり、権限を要求したりしない。
            guard await AssetInventory.status(forModules:[module]) == .installed,
                  let format=await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:[module]) else {throw SessionFailure.preparation}
            try Task.checkCancellation()
            let analyzer=SpeechAnalyzer(modules:[module],options:.init(priority:.userInitiated,modelRetention:.lingering))
            do {
                try await analyzer.prepareToAnalyze(in:format)
                try Task.checkCancellation()
                return Prepared(module:module,analyzer:analyzer,format:format)
            } catch {await analyzer.cancelAndFinishNow();throw error}
        }
    }
    func closePreparation() async {await preparation.close()}
    private let clock:any SessionClock
    private let diagnostics:DiagnosticRecorder?
    private let fullTranscribe:(@Sendable ([Float]) async throws -> String)?
    var publishesPrefixes = false
    private let parallelPreview:Bool
    private var fullSegment=SegmentID()
    private var fullAudio:[Float]=[]
    private var finalizer: CohereFinalizer?
    private var preview:ApplePreviewTranscript?
    private var fastPreview:FastApplePreview?
    private var dictationCancellation:Task<Void,Never>?
    var previewSource:ApplePreviewTranscript.Source? {preview?.source}
    private var latency=SpeechLatencyTracker()
    private var latencySession:SessionID?
    init(clock:any SessionClock=MonotonicSessionClock(),diagnostics:DiagnosticRecorder?=nil,
         capture:any MicrophoneCapturing=MicrophoneCapture(),
         fullTranscribe:(@Sendable ([Float]) async throws -> String)?=nil,parallelPreview:Bool=false) {
        self.clock=clock;self.diagnostics=diagnostics;self.capture=capture;self.fullTranscribe=fullTranscribe
        self.parallelPreview=parallelPreview
        preparation=SpeechPreparationController(release:{ @MainActor resource in await resource.analyzer.cancelAndFinishNow() })
    }
    var onObservation:((SpeechObservation)->Void)?
    var onLevel: ((Float) -> Void)?
    var onProgress: ((Double) -> Void)?
    private var progressTask:Task<Void,Never>?
    private let accepting=AudioGate()
    private let capture:any MicrophoneCapturing
    private var analyzer:SpeechAnalyzer?
    private var transcriber:DictationTranscriber?
    private var audioInput:AsyncStream<AnalyzerInput>.Continuation?
    private var samples:AsyncThrowingStream<AudioSamples,Error>.Continuation?
    private var resultOutput:AsyncThrowingStream<RecognitionResult,Error>.Continuation?
    private var conversionTask:Task<[Float],Never>?
    private var resultsTask:Task<Void,Never>?
    private let rawPeak=StreamQueuePeak(capacity:32)
    private let inputPeak=StreamQueuePeak(capacity:32)
    private let outputPeak=StreamQueuePeak(capacity:32)
    var finalizationLimit:Duration {.seconds(fullTranscribe == nil ? 5 : 180)}
    var resourceSnapshot:SpeechResourceSnapshot? {
        .init(rawAudioPeak:rawPeak.value,analyzerInputPeak:inputPeak.value,recognitionPeak:outputPeak.value,
              audioStreams:(samples == nil ? 0 : 1)+(audioInput == nil ? 0 : 1)+(fastPreview?.audioStreams ?? 0),
              resultStreams:resultOutput == nil ? 0 : 1,captureRunning:capture.isRunning)
    }
    private var active:SessionID?
    func prepare(session:SessionID,farField:Bool,vocabulary:RecognitionVocabulary) async throws -> AsyncThrowingStream<RecognitionResult,Error> {
        rawPeak.reset();inputPeak.reset();outputPeak.reset()
        latency=SpeechLatencyTracker();latencySession=session
        active=session
        fullSegment=SegmentID();fullAudio=[]
        finalizer = fullTranscribe.map { CohereFinalizer(transcribe: $0) }
        preview=fullTranscribe == nil ? nil : ApplePreviewTranscript(segment:fullSegment, acceptsPrefixes: publishesPrefixes)
        if publishesPrefixes {
            finalizer?.onPrefix = { [weak self] text, end in
                guard let self, self.active == session, self.accepting.isOpen,
                      let value = self.preview?.confirm(text, through: end, session: session, at: self.clock.elapsed) else { return }
                self.resultOutput?.yield(value)
            }
        }
        let prepared=preparation.take(key:farField)
        let module=prepared?.module ?? ApplePermissionService.module(farField:farField);transcriber=module
        // takeした資源も、後続の準備失敗時には通常のcancelが解放する。
        self.analyzer=prepared?.analyzer
        func check() throws {try Task.checkCancellation();guard active==session else {throw CancellationError()}}
        guard await DictationTranscriber.supportedLocale(equivalentTo:Locale(identifier:"ja-JP")) != nil else {throw SessionFailure.preparation}
        try check()
        switch await AssetInventory.status(forModules:[module]) {
        case .unsupported:throw SessionFailure.preparation
        case .supported,.downloading:
            if let request=try await AssetInventory.assetInstallationRequest(supporting:[module]) {
                try check()
                onProgress?(0)
                progressTask=Task { [weak self] in
                    while !Task.isCancelled {
                        self?.onProgress?(request.progress.fractionCompleted)
                        do {try await ContinuousClock().sleep(for:.milliseconds(200))} catch {return}
                    }
                }
                try await request.downloadAndInstall()
                progressTask?.cancel();await progressTask?.value;progressTask=nil;onProgress?(1)
            }
        case .installed:break
        @unknown default:throw SessionFailure.preparation
        }
        try check()
        let format:AVAudioFormat
        if let prepared {format=prepared.format}
        else if let available=await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:[module]) {format=available}
        else {throw SessionFailure.audioDevice}
        try check()
        if parallelPreview,preview != nil {
            var segments=RecognitionSegments(session:session)
            fastPreview=FastApplePreview(vocabulary:vocabulary) { [weak self] result in
                try self?.receive(text:result.text,range:result.range,isFinal:result.isFinal,
                                  session:session,source:.fast,segments:&segments)
            }
        }
        let worker=try AudioConversion(target:AudioFormatDescription(format))
        let recorder=try fullTranscribe == nil ? nil : AudioConversion.cohereRecording()
        let input=AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy:.bufferingOldest(32));audioInput=input.continuation
        let raw=AsyncThrowingStream<AudioSamples,Error>.makeStream(bufferingPolicy:.bufferingOldest(32));samples=raw.continuation
        let output=AsyncThrowingStream<RecognitionResult,Error>.makeStream(bufferingPolicy:.bufferingNewest(32));resultOutput=output.continuation
        let analyzer=prepared?.analyzer ?? SpeechAnalyzer(modules:[module]);self.analyzer=analyzer
        let context=AnalysisContext()
        context.contextualStrings[.general]=vocabulary.terms
        try await analyzer.setContext(context)
        try check()
        resultsTask=Task { [self] in
            var segments=RecognitionSegments(session:session)
            do {
                for try await result in module.results {
                    guard !Task.isCancelled,active==session else {return}
                    try receive(text:result.text,range:result.range,isFinal:result.isFinal,
                                session:session,source:.dictation,segments:&segments)
                }
                onObservation?(.init(.resultsEnded))
                if fullTranscribe==nil {output.continuation.finish()}
            } catch {
                if !(error is SessionFailure),!Task.isCancelled {onObservation?(.init(.resultsFailed,errorCode:(error as NSError).code))}
                if fullTranscribe==nil {output.continuation.finish(throwing:SessionFailure.recognition)}
            }
        }
        conversionTask=Task { [weak self] in
            var pcm:[Float]=[]
            @MainActor func record(_ frames:[Float]) throws {
                guard pcm.count+frames.count<=AudioConversion.cohereMaximumSamples else {throw SessionFailure.recordingLimit}
                pcm.append(contentsOf:frames)
                if let self, self.active == session, self.accepting.isOpen { self.finalizer?.advance(pcm) }
            }
            func send(_ converted:AnalyzerInput) throws {
                try Task.checkCancellation()
                switch input.continuation.yield(converted) {
                case .enqueued(let remaining):self?.inputPeak.observe(remainingCapacity:remaining)
                case .dropped:
                    self?.inputPeak.observe(remainingCapacity:0)
                    guard recorder != nil else {throw SessionFailure.audioDevice}
                    // Appleの仮表示が追いつかない場合も、Cohere用の録音は続ける。
                    input.continuation.finish()
                case .terminated:if recorder==nil {throw CancellationError()}
                @unknown default:throw SessionFailure.audioDevice
                }
            }
            do {
                for try await frame in raw.stream {
                    try Task.checkCancellation()
                    let conversionStart=AudioHostClock.now
                    if let channel=frame.channels.first,!channel.isEmpty {
                        let level=(channel.reduce(Float(0)) {$0+$1*$1}/Float(channel.count)).squareRoot()
                        self?.onLevel?(level)
                    }
                    let converted=self?.previewSource == .fast ? nil : try await worker.convert(frame)
                    if let timing=frame.timing {
                        self?.latency.frame(captureStart:timing.captureStart,tapTime:timing.tapTime,duration:Double(frame.channels.first?.count ?? 0)/frame.sampleRate,conversionStart:conversionStart,conversionEnd:AudioHostClock.now,frameLength:frame.channels.first?.count,sampleRate:frame.sampleRate)
                    }
                    if let converted,self?.previewSource != .fast {try send(converted)}
                    if self?.previewSource != .dictation {self?.fastPreview?.feed(frame)}
                    if let recorder {try record(await recorder.convertMonoFloatSamples(frame))}
                }
                try Task.checkCancellation()
                // noDataNowで保留された末尾も渡してから、認識器へ音声の終端を通知する。
                if self?.previewSource != .fast {
                    for converted in try await worker.finish() {try send(converted)}
                }
                if let recorder {try record(await recorder.finishMonoFloatSamples())}
                input.continuation.finish()
                return pcm
            } catch {
                if !Task.isCancelled {self?.onObservation?(.init(.conversionFailed,errorCode:(error as NSError).code))}
                input.continuation.finish();output.continuation.finish(throwing:(error as? SessionFailure) ?? .audioDevice)
                return []
            }
        }
        try await analyzer.start(inputSequence:input.stream)
        try check()
        return output.stream
    }

    private func receive(text:AttributedString,range time:CMTimeRange,isFinal:Bool,session:SessionID,
                         source:ApplePreviewTranscript.Source,segments:inout RecognitionSegments) throws {
        let emittedAt=clock.elapsed,received=AudioHostClock.now
        guard active==session,let output=resultOutput else {return}
        guard previewSource == nil || previewSource==source else {return}
        guard text.characters.count<=RetentionLimits.segmentCharacters else {throw SessionFailure.recognition}
        let range=AudioRange(CMTimeGetSeconds(time.start),CMTimeGetSeconds(CMTimeRangeGetEnd(time)))
        let segment:SegmentID
        switch segments.resolve(session:session,range:range,isFinal:isFinal) {
        case .duplicate:onObservation?(.init(.duplicate,range:range,isFinal:isFinal));return
        case .invalid:onObservation?(.init(.rejectedRange,range:range,isFinal:isFinal));throw SessionFailure.recognition
        case .update(let id):segment=id;onObservation?(.init(.accepted,range:range,isFinal:isFinal))
        }
        let native=RecognitionResult(session:session,segment:segment,range:range,text:String(text.characters),isFinal:isFinal,emittedAt:emittedAt)
        let value:RecognitionResult
        if preview != nil {
            guard accepting.isOpen else {return}
            let previous=previewSource
            let next=parallelPreview ? preview?.append(native,from:source) : preview?.append(native)
            guard let next else {return}
            if parallelPreview,previous==nil {
                switch source {
                case .dictation:fastPreview?.cancel()
                case .fast:stopDictationPreview()
                }
            }
            value=next
        } else {value=native}
        if !text.characters.isEmpty {
            let ranges=text.runs.compactMap {run -> CMTimeRange? in run.audioTimeRange}
            let start=ranges.map {CMTimeGetSeconds($0.start)}.min()
            let end=ranges.map {CMTimeGetSeconds(CMTimeRangeGetEnd($0))}.max()
            latency.result(start:start,end:end,received:received,isFinal:isFinal)
        }
        switch output.yield(value) {
        case .enqueued(let remaining):outputPeak.observe(remainingCapacity:remaining)
        case .dropped:
            outputPeak.observe(remainingCapacity:0)
            onObservation?(.init(.outputOverflow))
            // 仮表示は常に全文のスナップショット。bufferingNewestで最新の結果を残す。
            if preview != nil {return}
            output.finish(throwing:SessionFailure.recognition)
            throw SessionFailure.recognition
        case .terminated:break
        @unknown default:break
        }
    }

    private func stopDictationPreview() {
        guard dictationCancellation==nil,let analyzer else {return}
        audioInput?.finish();audioInput=nil
        resultsTask?.cancel()
        dictationCancellation=Task {await analyzer.cancelAndFinishNow()}
    }

    func startCapture(bufferSize:SpeechBufferSize) throws {
        guard let samples else {throw SessionFailure.audioDevice}
        try capture.start(bufferSize:bufferSize,gate:accepting,samples:samples,peak:rawPeak)
    }
    func closeInput() {accepting.set(false);fastPreview?.cancel()}
    func stopCapture() async {
        closeInput()
        capture.stop()
        samples?.finish();samples=nil
        let session=active
        let audio=await conversionTask?.value ?? []
        if active==session {fullAudio=audio}
        conversionTask=nil
        audioInput?.finish();audioInput=nil
    }
    func finalize() async throws {
        if let finalizer {
            guard let session=active,let resultOutput else {return}
            defer {resultOutput.finish()}
            stopDictationPreview()
            // Appleの仮表示の終了を待たずに確定を始める。解放はcancelで待つ。
            try Task.checkCancellation()
            let audio=fullAudio
            guard active==session,audio.count>=160 else {return}
            let text=try await finalizer.finish(audio)
            try Task.checkCancellation()
            guard active==session else {return}
            guard text.count<=RetentionLimits.recordingCharacters else {throw SessionFailure.recognition}
            let range=AudioRange(0,Double(audio.count)/Double(AudioConversion.cohereSampleRate))
            resultOutput.yield(.init(session:session,segment:fullSegment,range:range,text:text,isFinal:true,emittedAt:clock.elapsed))
            return
        }
        do {try await analyzer?.finalizeAndFinishThroughEndOfInput()}
        catch {if !Task.isCancelled {onObservation?(.init(.finalizationFailed,errorCode:(error as NSError).code))};throw error}
        await resultsTask?.value
    }
    func cancel() async {
        active=nil;closeInput()
        await finalizer?.cancel();finalizer=nil
        progressTask?.cancel();await progressTask?.value;progressTask=nil
        conversionTask?.cancel();resultsTask?.cancel()
        samples?.finish();audioInput?.finish();resultOutput?.finish()
        if let dictationCancellation {await dictationCancellation.value}
        else {await analyzer?.cancelAndFinishNow()}
        await fastPreview?.waitForRelease()
        _=await conversionTask?.value;await resultsTask?.value
        conversionTask=nil;resultsTask=nil;analyzer=nil;transcriber=nil;resultOutput=nil
        audioInput=nil;samples=nil
        fullAudio=[];preview=nil;fastPreview=nil;dictationCancellation=nil
        if let session=latencySession {
            diagnostics?.submit(LatencyDiagnostic(session:session.value,stage:.speech,samples:[.init(sequence:0,values:latency.values)]))
            latencySession=nil;latency=SpeechLatencyTracker()
        }
    }
}
