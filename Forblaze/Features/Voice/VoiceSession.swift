import Foundation
import Observation
import ForblazeApplication

@MainActor protocol VoiceAudio: AnyObject {
    func record(to file: URL) throws
    var isRecording: Bool { get }
    func stop()
    func selection() async throws -> String
    func edit(_ file: URL, options: VoiceOptions, output: URL) async throws -> (text: String, undoCount: Int)
    func synthesize(_ text: String, options: VoiceOptions, output: URL) async throws
    func play(_ file: URL) async throws
}

@MainActor @Observable final class VoiceSession {
    enum Phase { case idle, recording, editing, creating, previewing, selecting, reading, speaking }
    enum Track: String, CaseIterable { case original = "元の録音", edited = "編集後", generated = "合成音声" }
    private(set) var phase: Phase = .idle { didSet { onChange?() } }
    private(set) var message: String?
    private(set) var tracks: [Track: URL] = [:]
    var text = ""
    private(set) var undoCount = 0
    var track: Track = .original
    private let audio: any VoiceAudio
    let settings: VoiceSettings
    var canStart: () -> Bool = { true }
    init(audio: any VoiceAudio, settings: VoiceSettings) {
        self.audio = audio
        self.settings = settings
    }
    var onChange: (() -> Void)?
    private var workspace: VoiceWorkspace?
    private var task: Task<Void, Never>?
    private(set) var startedAt = Date()
    var hasContent: Bool { phase != .idle || !tracks.isEmpty || message != nil }
    var isSpeak: Bool { phase == .selecting || phase == .reading || phase == .speaking }

    func toggleVoice() {
        if phase == .recording {
            stop()
            process()
            return
        }
        guard phase == .idle, canStart() else { return }
        guard tracks.isEmpty else {
            message = "残したい音声を保存し、このパネルを閉じてから録音してください。"
            onChange?()
            return
        }
        do {
            let files = try VoiceWorkspace()
            let original = files.file("録音")
            try audio.record(to: original)
            workspace = files
            tracks = [.original: original]
            track = .original
            startedAt = Date()
            message = nil
            phase = .recording
            task = Task { [weak self] in
                let end = ContinuousClock.now.advanced(by: .seconds(600))
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    if !self.audio.isRecording {
                        self.stop()
                        self.message = "録音が中断されました。元の録音を確認してください。"
                        self.onChange?()
                        return
                    }
                    if ContinuousClock.now >= end { self.toggleVoice(); return }
                }
            }
        } catch {
            audio.stop()
            message = error.localizedDescription
            onChange?()
        }
    }

    func process() {
        guard phase == .idle, canStart(), let files = workspace, let original = tracks[.original] else { return }
        let options = settings.options
        run(.editing) { [self] in
            let edited = files.file("編集後")
            let result = try await audio.edit(original, options: options, output: edited)
            try Task.checkCancellation()
            tracks[.edited] = edited
            tracks[.generated] = nil
            track = .edited
            text = result.text
            undoCount = result.undoCount
            if options.synthesize {
                phase = .creating
                try await generate(text, options: options, files: files)
            }
        }
    }

    func regenerate() {
        guard phase == .idle, canStart(), let files = workspace else { return }
        let options = settings.options
        let script = text
        run(.creating) { [self] in try await generate(script, options: options, files: files) }
    }

    private func generate(_ script: String, options: VoiceOptions, files: VoiceWorkspace) async throws {
        let file = files.file("合成音声")
        try await audio.synthesize(script, options: options, output: file)
        try Task.checkCancellation()
        tracks[.generated] = file
        track = .generated
    }

    func toggleSpeak() {
        if isSpeak { stop(); return }
        guard phase == .idle, canStart() else { return }
        let options = settings.options
        run(.selecting) { [self] in
            let selected = try await audio.selection()
            try Task.checkCancellation()
            let files = try VoiceWorkspace()
            defer { withExtendedLifetime(files) {} }
            let file = files.file("読み上げ")
            phase = .reading
            try await audio.synthesize(selected, options: options, output: file)
            try Task.checkCancellation()
            phase = .speaking
            try await audio.play(file)
        }
    }

    func preview() {
        if phase == .previewing { stop(); return }
        guard phase == .idle, canStart(), let file = tracks[track] else { return }
        run(.previewing) { [audio] in try await audio.play(file) }
    }

    private func run(_ next: Phase, operation: @escaping @MainActor () async throws -> Void) {
        message = nil
        phase = next
        task = Task {
            do {
                try Task.checkCancellation()
                try await operation()
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
            guard !Task.isCancelled else { return }
            phase = .idle
        }
    }

    func stop() {
        task?.cancel()
        audio.stop()
        phase = .idle
    }

    func dismiss() {
        stop()
        workspace = nil
        tracks = [:]
        text = ""
        undoCount = 0
        message = nil
        onChange?()
    }

    func wait() async { await task?.value }
}

/// 閉じるまで、またはキャンセルされた作業がファイルを手放すまで保持する。
private final class VoiceWorkspace {
    let directory = FileManager.default.temporaryDirectory.appending(path: "forblaze-voice-" + UUID().uuidString)
    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }
    func file(_ name: String) -> URL { directory.appending(path: name + "-" + UUID().uuidString + ".wav") }
    deinit { try? FileManager.default.removeItem(at: directory) }
}
