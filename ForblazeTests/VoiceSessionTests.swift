import AppKit
import Foundation
import Testing
import ForblazeApplication

@MainActor private final class TestVoiceAudio: VoiceAudio {
    var isRecording = false
    var startCount = 0
    var stops = 0
    var selectionText = "選んだ文章です。"
    var played: [URL] = []
    var synthesized: [String] = []
    var failSynthesis = false
    var delay = false
    func record(to file: URL) throws {
        try Data("sample".utf8).write(to: file)
        isRecording = true
        startCount += 1
    }
    func stop() { isRecording = false; stops += 1 }
    func selection() async throws -> String { selectionText }
    func edit(_ file: URL, options: VoiceOptions, output: URL) async throws -> (text: String, undoCount: Int) {
        try Data("edited".utf8).write(to: output)
        return ("言い直しました。", 1)
    }
    func synthesize(_ text: String, options: VoiceOptions, output: URL) async throws {
        synthesized.append(text)
        if delay { try await Task.sleep(for: .seconds(10)) }
        if failSynthesis { throw CocoaError(.fileWriteUnknown) }
        try Data("generated".utf8).write(to: output)
    }
    func play(_ file: URL) async throws { played.append(file) }
}

@MainActor struct VoiceSessionTests {
    @Test func recordingKeepsAlternativesUntilDismissal() async throws {
        let audio = TestVoiceAudio()
        let session = VoiceSession(audio: audio, settings: VoiceSettings())
        session.toggleVoice()
        #expect(session.phase == .recording)
        session.toggleSpeak()
        #expect(audio.isRecording && audio.played.isEmpty)
        session.toggleVoice()
        await session.wait()
        #expect(session.phase == .idle && !audio.isRecording)
        #expect(audio.synthesized == ["言い直しました。"])
        #expect(session.track == .generated && session.tracks.count == 3 && session.undoCount == 1)
        let original = try #require(session.tracks[.original])
        #expect(try Data(contentsOf: original) == Data("sample".utf8))
        session.toggleSpeak()
        await session.wait()
        #expect(audio.played.count == 1 && session.tracks[.original] == original)
        session.dismiss()
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(session.tracks.isEmpty && session.text.isEmpty)
    }
    @Test func speakNeverRecordsOrPublishesAFile() async {
        let audio = TestVoiceAudio()
        let session = VoiceSession(audio: audio, settings: VoiceSettings())
        session.toggleSpeak()
        await session.wait()
        #expect(audio.synthesized == [audio.selectionText] && audio.played.count == 1)
        #expect(audio.startCount == 0 && session.tracks.isEmpty && session.text.isEmpty)
        #expect(session.phase == .idle)
    }
    @Test func failureRetainsEditedRecordingAndMessage() async {
        let audio = TestVoiceAudio()
        audio.failSynthesis = true
        let session = VoiceSession(audio: audio, settings: VoiceSettings())
        session.toggleVoice()
        session.toggleVoice()
        await session.wait()
        #expect(session.phase == .idle && session.message != nil)
        #expect(session.track == .edited && session.tracks.count == 2)
    }
    @Test func busyDictationAndCancelledSpeechDoNotPlay() async {
        let audio = TestVoiceAudio()
        let session = VoiceSession(audio: audio, settings: VoiceSettings())
        session.canStart = { false }
        session.toggleVoice()
        session.toggleSpeak()
        #expect(audio.startCount == 0 && session.phase == .idle)
        session.canStart = { true }
        audio.delay = true
        session.toggleSpeak()
        #expect(session.phase == .selecting)
        session.toggleSpeak()
        await session.wait()
        #expect(session.phase == .idle && audio.played.isEmpty)
    }
}

extension VoiceSessionTests {
    @Test func recordingAndDictationNeverShareTheMicrophone() async {
        let audio = TestVoiceAudio()
        let voice = VoiceSession(audio: audio, settings: VoiceSettings())
        let trigger = TriggerFake()
        let graph = AppComposition(speech: SpeechFake(), clock: ClockFake(), trigger: trigger, store: StoreFake(), voice: voice)
        trigger.onVoice?(.init(1))
        await Task.yield()
        #expect(audio.isRecording)
        trigger.onToggle?(.init(1))
        #expect(graph.session.state.phase == .idle)
        voice.dismiss()
        trigger.onToggle?(.init(1))
        await graph.session.awaitPreparation()
        #expect(graph.session.state.phase == .listening)
        trigger.onSpeak?(.init(1))
        trigger.onVoice?(.init(1))
        await Task.yield()
        #expect(!audio.isRecording && audio.synthesized.isEmpty)
        await graph.session.finishAndWait()
        trigger.onVoice?(.init(0))
        graph.settings.beginCapture(isIdle: true)
        trigger.onSpeak?(.init(1))
        await Task.yield()
        #expect(audio.startCount == 1 && audio.played.isEmpty)
    }
}

extension VoiceSessionTests {
    @Test func voicePanelAcceptsScriptEditsWithoutBecomingMain() {
        let panel = VoicePanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        #expect(panel.canBecomeKey && !panel.canBecomeMain)
    }
}

extension VoiceSessionTests {
    @Test func originalVoiceOnlyAndRevisedScript() async throws {
        let audio = TestVoiceAudio()
        let settings = VoiceSettings()
        settings.options.synthesize = false
        let voice = VoiceSession(audio: audio, settings: settings)
        voice.toggleVoice()
        voice.toggleVoice()
        await voice.wait()
        let edited = try #require(voice.tracks[.edited])
        #expect(voice.track == .edited && audio.synthesized.isEmpty)
        voice.toggleVoice()
        #expect(audio.startCount == 1 && voice.tracks[.edited] == edited)
        voice.text = "新しい原稿です。"
        voice.regenerate()
        await voice.wait()
        #expect(voice.track == .generated && audio.synthesized == [voice.text])
        #expect(voice.tracks[.edited] == edited)
        voice.preview()
        await voice.wait()
        #expect(audio.played.last == voice.tracks[.generated])
        voice.dismiss()
    }
}
