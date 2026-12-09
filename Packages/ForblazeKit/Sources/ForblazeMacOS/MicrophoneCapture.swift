import AVFoundation
import ForblazeCore

@MainActor protocol MicrophoneCapturing: AnyObject {
    var isRunning: Bool {get}
    func start(bufferSize:SpeechBufferSize,gate:AudioGate,
               samples:AsyncThrowingStream<AudioSamples,Error>.Continuation,peak:StreamQueuePeak) throws
    func stop()
}

@MainActor final class MicrophoneCapture: MicrophoneCapturing {
    private var engine:AVAudioEngine?
    var isRunning:Bool {engine?.isRunning == true}

    func start(bufferSize:SpeechBufferSize,gate:AudioGate,
               samples:AsyncThrowingStream<AudioSamples,Error>.Continuation,peak:StreamQueuePeak) throws {
        let engine=AVAudioEngine()
        let node=engine.inputNode
        // 入力デバイスがなくても出力側には既定フォーマットが返る。
        let input=node.inputFormat(forBus:0),format=node.outputFormat(forBus:0)
        guard input.sampleRate.isFinite,input.sampleRate>0,input.channelCount>0,
              format.sampleRate.isFinite,format.sampleRate>0,format.channelCount>0,format.commonFormat == .pcmFormatFloat32
        else {throw SessionFailure.audioDevice}
        gate.set(true)
        node.installTap(onBus:0,bufferSize:AVAudioFrameCount(bufferSize.rawValue),format:format,
                        block:AudioTapBridge.callback(gate:gate,samples:samples,peak:peak))
        self.engine=engine
        engine.prepare()
        try engine.start()
    }

    func stop() {
        guard let engine else {return}
        engine.inputNode.removeTap(onBus:0)
        engine.stop()
        engine.reset()
        self.engine=nil
    }
}
