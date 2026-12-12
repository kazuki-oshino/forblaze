import AVFoundation
import Darwin
import ForblazeApplication
import Foundation

enum VoiceRenderError: LocalizedError {
    case empty, reference, calmReference, unavailable, failed, truncated, timedOut, output

    var errorDescription: String? {
        switch self {
        case .empty: "読み上げる文章がありません。"
        case .reference: "自分の声を録音した120秒以内のWAVファイルを選んでください。"
        case .calmReference: "内蔵の声の見本を読み込めません。別の声を選ぶか、アプリを再インストールしてください。"
        case .unavailable: "同梱のspeech.cppを起動できません。"
        case .failed: "音声処理に失敗しました。初回はモデルのダウンロードに通信と空き容量が必要です。"
        case .truncated: "音声処理の上限に達しました。文章や録音を短くしてください。"
        case .timedOut: "音声処理が時間内に終わりませんでした。もう一度お試しください。"
        case .output: "音声ファイルを作成できませんでした。"
        }
    }
}

public struct VoiceRenderer: Sendable {
    private let executable: URL?
    private let calmReference: URL?

    public init(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "speech"),
                calmReference: URL? = Bundle.main.url(forResource: "voice-calm", withExtension: "wav")) {
        self.executable = executable
        self.calmReference = calmReference
    }

    @concurrent public func synthesize(text: String, voice: VoicePreset, reference: URL?, output: URL) async throws {
        // v5-MF に一文ずつ渡して、後半の文が短く発音されるのを抑える。
        let script = voice == .quick ? text.replacingOccurrences(of: "。", with: "。\n") : text
        let lines = script.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty, !text.utf8.contains(0) else { throw VoiceRenderError.empty }

        let arguments: [String]
        switch voice {
        case .quick:
            // v5-MF は短い操作説明を連続して読ませたとき、標準の尺で語尾が欠ける場合がある。
            arguments = ["irodori-tts-v5-mf", "--voice", "none", "--instructions", "聞き取りやすく自然に",
                         "--duration-scale", "1.1"]
        case .calmFast, .personal:
            let sample = voice == .calmFast ? calmReference : reference
            guard let sample, Self.isWave(sample, maximumSeconds: 120) else {
                throw voice == .calmFast ? VoiceRenderError.calmReference : VoiceRenderError.reference
            }
            arguments = ["irodori-tts-v5-mf", "--add-voice", "me=" + sample.path, "--voice", "me",
                         "--instructions", "自然な話し方で"]
        case .calm:
            arguments = Self.narration("落ち着いた柔らかい女性の声", style: "穏やかに、ゆっくりと")
        case .bright:
            arguments = Self.narration("明るく澄んだ女性の声", style: "笑顔で軽快に、はきはきと")
        case .deep:
            arguments = Self.narration("落ち着いた低い男性の声", style: "丁寧に、聞き取りやすく")
        }
        let input = Data((lines.joined(separator: "\n") + "\n").utf8)
        try await render(["tts"] + arguments + ["--seed", "42"], stdin: input, output: output)
    }

    private static func narration(_ caption: String, style: String) -> [String] {
        ["irodori-tts-v5", "--voice", "none", "--voice-caption", caption, "--instructions", style]
    }

    public func enhance(input: URL, output: URL) async throws {
        try await render(["enhance", "re-use", input.path], output: output)
    }

    public func transcribe(input: URL, model: URL?) async throws -> Data {
        let data = try await run(["asr", model?.path ?? "cohere-transcribe-2.0-nano",
                                  "--language", "ja", "--timestamps", "--format", "json", input.path])
        guard !data.isEmpty else { throw VoiceRenderError.failed }
        return data
    }

    private static func isWave(_ url: URL, maximumSeconds: Double = .infinity) -> Bool {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 12), header.starts(with: "RIFF".utf8),
              header.suffix(4).elementsEqual("WAVE".utf8),
              let audio = try? AVAudioFile(forReading: url) else { return false }
        return audio.length > 0 && Double(audio.length) <= maximumSeconds * audio.fileFormat.sampleRate
    }

    @concurrent private func render(_ arguments: [String], stdin: Data? = nil, output: URL) async throws {
        let temporary = output.deletingLastPathComponent().appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try await run(arguments + ["-o", temporary.path], stdin: stdin)
        try Task.checkCancellation()
        guard Self.isWave(temporary) else { throw VoiceRenderError.output }
        do { try FileManager.default.moveItem(at: temporary, to: output) }
        catch { throw VoiceRenderError.output }
    }

    private func run(_ arguments: [String], stdin: Data? = nil) async throws -> Data {
        guard let executable else { throw VoiceRenderError.unavailable }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await Self.execute(executable, arguments, stdin: stdin) }
            group.addTask {
                try await Task.sleep(for: .seconds(1800))
                throw VoiceRenderError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private static func execute(_ executable: URL, _ arguments: [String], stdin: Data?) async throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let input = Pipe(), output = stdin == nil ? Pipe() : nil
        process.standardError = FileHandle.nullDevice
        process.standardInput = input
        process.standardOutput = output ?? FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw VoiceRenderError.failed
        }
        do { try process.run() }
        catch { throw VoiceRenderError.unavailable }

        // モデルの取得中は標準入力の書き込みも待たされるため、協調スレッドを占有しない。
        let result: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let writer = input.fileHandleForWriting
                    do {
                        if let stdin { try writer.write(contentsOf: stdin) }
                        try writer.close()
                        let bytes = try output?.fileHandleForReading.readToEnd() ?? Data()
                        process.waitUntilExit()
                        continuation.resume(returning: bytes)
                    } catch {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        process.waitUntilExit()
                        continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        try Task.checkCancellation()
        switch process.terminationStatus {
        case 0:
            guard let result else { throw VoiceRenderError.failed }
            return result
        case 3: throw VoiceRenderError.truncated
        default: throw VoiceRenderError.failed
        }
    }
}
