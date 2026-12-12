import AVFoundation
import Foundation
import ForblazeApplication
import ForblazeMacOS

@MainActor final class MacVoiceAudio: VoiceAudio {
    private enum Failure: LocalizedError {
        case microphone, recording, playback
        var errorDescription: String? {
            switch self {
            case .microphone: "設定の「アクセス権」でマイクの使用を許可してください。"
            case .recording: "録音を開始できません。入力デバイスを確認してください。"
            case .playback: "音声を再生できません。出力デバイスを確認してください。"
            }
        }
    }

    private let renderer: VoiceRenderer
    private let recognitionModel: () -> URL?
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?

    init(renderer: VoiceRenderer = VoiceRenderer(), recognitionModel: @escaping () -> URL?) {
        self.renderer = renderer
        self.recognitionModel = recognitionModel
    }

    func record(to file: URL) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw Failure.microphone }
        let recorder = try AVAudioRecorder(url: file, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        guard recorder.record() else { throw Failure.recording }
        self.recorder = recorder
    }
    var isRecording: Bool { recorder?.isRecording == true }

    func stop() {
        recorder?.stop()
        recorder = nil
        player?.stop()
        player = nil
    }

    func selection() async throws -> String { try await ForblazeMacOS.TextSelection.read() }

    func edit(_ file: URL, options: VoiceOptions, output: URL) async throws -> (text: String, undoCount: Int) {
        let input = options.reduceNoise ? output.deletingLastPathComponent().appending(path: UUID().uuidString + ".wav") : file
        defer { if input != file { try? FileManager.default.removeItem(at: input) } }
        if options.reduceNoise { try await renderer.enhance(input: file, output: input) }
        let transcript = try await renderer.transcribe(input: input, model: recognitionModel())
        let result = try await VoiceEditor.edit(input: input, transcript: transcript, undo: options.undo,
                                                shortenPauses: options.shortenPauses, output: output)
        return (result.text, result.undoCount)
    }

    func synthesize(_ text: String, options: VoiceOptions, output: URL) async throws {
        try await renderer.synthesize(text: text, voice: options.preset, reference: options.reference, output: output)
    }

    func play(_ file: URL) async throws {
        let playback = try AVAudioPlayer(contentsOf: file)
        guard playback.play() else { throw Failure.playback }
        player = playback
        defer {
            playback.stop()
            if player === playback { player = nil }
        }
        while playback.isPlaying { try await Task.sleep(for: .milliseconds(75)) }
    }
}
