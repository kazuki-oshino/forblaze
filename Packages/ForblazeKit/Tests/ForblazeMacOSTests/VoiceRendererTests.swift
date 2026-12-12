import Foundation
import Testing
import ForblazeApplication
@testable import ForblazeMacOS

struct VoiceRendererTests {
    private struct Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var executable: URL { directory.appending(path: "speech") }
        var audio: URL { directory.appending(path: "sample voice.wav") }
        var output: URL { directory.appending(path: "result.wav") }
        var renderer: VoiceRenderer { VoiceRenderer(executable: executable) }
        var arguments: [String] {
            get throws { try String(contentsOf: directory.appending(path: "args"), encoding: .utf8).components(separatedBy: "\n") }
        }

        init(script: String = #"""
            case "$1" in
                asr) printf '{"text":"結果","stop":"complete"}' ;;
                tts|enhance)
                    cat > "$base/stdin"
                    while [ "$1" != "-o" ]; do shift; done
                    cp "$base/sample voice.wav" "$2" ;;
            esac
            """#) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let wave = try #require(Data(base64Encoded: "UklGRkQAAABXQVZFZm10IBAAAAABAAEAgD4AAAB9AAACABAAZGF0YSAAAAACAAIAAgACAAIAAgACAAIAAgACAAIAAgACAAIAAgACAA=="))
            try wave.write(to: audio)
            let header = #"""
            #!/bin/sh
            set -eu
            base=${0%/*}
            printf '%s\n' "$@" > "$base/args"
            """#
            try (header + "\n" + script).write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test func fastCalmIsAvailableAlongsideOriginalCalm() throws {
        let preset = try #require(VoicePreset.allCases.first { $0.title == "穏やかな声（高速）" })
        #expect(preset != .calm)
        #expect(VoicePreset.calm.title == "穏やかな声")
    }

    @Test(arguments: VoicePreset.allCases)
    func synthesizesPrivateTextWithChosenVoice(_ voice: VoicePreset) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let calm = f.directory.appending(path: "bundled calm.wav")
        try FileManager.default.copyItem(at: f.audio, to: calm)
        let renderer = VoiceRenderer(executable: f.executable, calmReference: calm)
        try await renderer.synthesize(text: "\n--voice 非公開の文章\r\n\n次の行\n", voice: voice, reference: f.audio, output: f.output)
        let args = try f.arguments
        #expect(args.first == "tts")
        #expect(!args.joined().contains("非公開"))
        #expect(try String(contentsOf: f.directory.appending(path: "stdin"), encoding: .utf8) == "--voice 非公開の文章\n次の行\n")
        #expect(try Data(contentsOf: f.output) == Data(contentsOf: f.audio))
        let usesReference = voice == .personal || voice == .calmFast
        let fast = voice == .quick || usesReference
        #expect(args[1] == (fast ? "irodori-tts-v5-mf" : "irodori-tts-v5"))
        #expect(args.contains("--voice-caption") == !fast)
        #expect(args.contains("me=" + f.audio.path) == (voice == .personal))
        #expect(args.contains("me=" + calm.path) == (voice == .calmFast))
        #expect(args.contains("--instructions"))
        #expect(args.contains("--seed"))
        let key = try #require(args.firstIndex(of: "--voice"))
        #expect(args[key+1] == (usesReference ? "me" : "none"))
    }

    @Test func fastCalmNeedsNoPersonalRecording() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let renderer = VoiceRenderer(executable: f.executable, calmReference: f.audio)
        try await renderer.synthesize(text: "こんにちは", voice: .calmFast, reference: nil, output: f.output)
        let args = try f.arguments
        #expect(args.contains("me=" + f.audio.path))
        #expect(args.contains("自然な話し方で"))
    }

    @Test func unavailableCalmSampleDoesNotUsePersonalRecording() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        for reference in [nil, f.executable] {
            let renderer = VoiceRenderer(executable: f.executable, calmReference: reference)
            await #expect(throws: VoiceRenderError.calmReference) {
                try await renderer.synthesize(text: "こんにちは", voice: .calmFast, reference: f.audio, output: f.output)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.directory.appending(path: "args").path))
    }

    @Test func quickNarratesJapaneseSentencesSeparately() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let script = "左上のボタンを押します。写真を選ぶと地図に表示されます。"
        try await f.renderer.synthesize(text: script, voice: .quick, reference: nil, output: f.output)
        let lines = try String(contentsOf: f.directory.appending(path: "stdin"), encoding: .utf8)
        #expect(lines == "左上のボタンを押します。\n写真を選ぶと地図に表示されます。\n")
    }

    @Test func rejectsInvalidInputBeforeLaunching() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        for (text, voice, reference) in [(" \t\n", VoicePreset.quick, nil), ("声", .personal, nil), ("声", .personal, f.executable)] {
            await #expect(throws: VoiceRenderError.self) {
                try await f.renderer.synthesize(text: text, voice: voice, reference: reference, output: f.output)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.directory.appending(path: "args").path))
    }

    @Test func rejectsReferenceOverTwoMinutesBeforeLaunching() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        // 16 kHz モノラルの16 bit PCM。
        var sample = try Data(contentsOf: f.audio)
        let bytes = 121 * 16_000 * 2
        sample.count = 44 + bytes
        sample.replaceSubrange(4..<8, with: withUnsafeBytes(of: UInt32(36 + bytes).littleEndian, Array.init))
        sample.replaceSubrange(40..<44, with: withUnsafeBytes(of: UInt32(bytes).littleEndian, Array.init))
        try sample.write(to: f.audio)
        await #expect(throws: VoiceRenderError.reference) {
            try await f.renderer.synthesize(text: "こんにちは", voice: .personal, reference: f.audio, output: f.output)
        }
        #expect(!FileManager.default.fileExists(atPath: f.directory.appending(path: "args").path))
    }

    @Test(arguments: [true, false]) func usesSelectedOrDefaultModelForTimestamps(local: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = f.directory.appending(path: "local model.gguf")
        try Data([0]).write(to: model)
        let data = try await f.renderer.transcribe(input: f.audio, model: local ? model : nil)
        #expect(String(decoding: data, as: UTF8.self) == #"{"text":"結果","stop":"complete"}"#)
        let args = try f.arguments
        #expect(args.prefix(2) == ["asr", local ? model.path : "cohere-transcribe-2.0-nano"])
        #expect(args.contains("--timestamps"))
        #expect(args.contains(f.audio.path))
        #expect(args.contains("ja"))
        #expect(args.contains("json"))
    }

    @Test func enhancesIntoNewWave() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try await f.renderer.enhance(input: f.audio, output: f.output)
        let args = try f.arguments
        #expect(args.prefix(2) == ["enhance", "re-use"])
        #expect(args.contains(f.audio.path))
        #expect(try Data(contentsOf: f.output) == Data(contentsOf: f.audio))
    }

    @Test(arguments: ["exit 0", "exit 3", "exit 1"])
    func neverPublishesMissingOrTruncatedAudio(script: String) async throws {
        let f = try Fixture(script: #"""
        while [ "$1" != "-o" ]; do shift; done
        if [ "\#(script)" != "exit 0" ]; then cp "$base/sample voice.wav" "$2"; fi
        \#(script)
        """#)
        defer { f.cleanUp() }
        await #expect(throws: VoiceRenderError.self) { try await f.renderer.enhance(input: f.audio, output: f.output) }
        #expect(!FileManager.default.fileExists(atPath: f.output.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.directory.path).count == 3)
    }

    @Test func existingAudioIsUntouched() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let original = Data([1, 2, 3])
        try original.write(to: f.output)
        await #expect(throws: VoiceRenderError.self) { try await f.renderer.enhance(input: f.audio, output: f.output) }
        #expect(try Data(contentsOf: f.output) == original)
    }

    @Test func cannotPublishIncompleteInputAfterEarlyExit() async throws {
        let f = try Fixture(script: #"""
        while [ "$1" != "-o" ]; do shift; done
        cp "$base/sample voice.wav" "$2"
        """#)
        defer { f.cleanUp() }
        await #expect(throws: VoiceRenderError.self) {
            try await f.renderer.synthesize(text: String(repeating: "途中", count: 100_000),
                                            voice: .quick, reference: nil, output: f.output)
        }
        #expect(!FileManager.default.fileExists(atPath: f.output.path))
    }

    @Test(.timeLimit(.minutes(1))) func cancellationStopsRunningProcess() async throws {
        let f = try Fixture(script: "exec /bin/sleep 60")
        defer { f.cleanUp() }
        let task = Task { try await f.renderer.transcribe(input: f.audio, model: nil) }
        defer { task.cancel() }
        for _ in 0..<200 {
            if (try? f.arguments) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require((try? f.arguments) != nil)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
