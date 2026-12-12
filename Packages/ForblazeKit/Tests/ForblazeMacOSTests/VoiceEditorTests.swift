import AVFoundation
import Foundation
import Testing
import ForblazeMacOS

struct VoiceEditorTests {
    private struct Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var input: URL { folder.appendingPathComponent("voice.wav") }
        var output: URL { folder.appendingPathComponent("edited.wav") }

        init(rate: Int = 16_000, middle: Int16 = 0) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                                                   channels: 1, interleaved: false))
            let file = try AVAudioFile(forWriting: input, settings: format.settings,
                                       commonFormat: .pcmFormatInt16, interleaved: false)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(rate)))
            buffer.frameLength = UInt32(rate)
            for value: Int16 in [1_000, middle, middle, -1_000, -1_000] {
                buffer.int16ChannelData![0].initialize(repeating: value, count: rate)
                try file.write(from: buffer)
            }
            file.close()
        }

        func samples() throws -> [Int16] {
            let file = try AVAudioFile(forReading: output, commonFormat: .pcmFormatInt16, interleaved: false)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length)))
            var samples: [Int16] = []
            while file.framePosition < file.length {
                try file.read(into: buffer)
                try #require(buffer.frameLength > 0)
                samples.append(contentsOf: UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
            }
            return samples
        }

        func transcript(_ words: [(String, Double, Double)], stop: String = "complete") throws -> Data {
            let tokens = words.map { ["text": $0.0, "start": $0.1, "end": $0.2] as [String: Any] }
            return try JSONSerialization.data(withJSONObject: [
                "stop": stop, "text": words.map(\.0).joined(), "tokens": tokens
            ])
        }

        func edit(_ words: [(String, Double, Double)], undo: Bool = true,
                  shorten: Bool = false) async throws -> VoiceEditResult {
            try await VoiceEditor.edit(input: input, transcript: transcript(words), undo: undo,
                                       shortenPauses: shorten, output: output)
        }
    }

    @Test(arguments: ["し、", "し。"], [16_000, 48_000])
    func removesOnlyRetakeAndKeepsCorrectionEvenInSameSegment(mark: String, rate: Int) async throws {
        let fixture = try Fixture(rate: rate)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let original = try Data(contentsOf: fixture.input)
        let result = try await fixture.edit([("右上のボタンを押します。", 0, 1.68), ("あ、", 1.92, 2.08),
                                             ("今", 2.24, 2.48), ("の", 2.48, 2.64), ("な", 2.64, 2.96),
                                             (mark, 2.96, 3.04), ("左上のボタンを押します。", 3.2, 4.9)])
        #expect(result.text == "左上のボタンを押します。")
        #expect(result.undoCount == 1)
        let samples = try fixture.samples()
        #expect((1.8...1.96).contains(Double(samples.count) / Double(rate)))
        #expect(samples.allSatisfy { $0 == -1_000 })
        #expect(try Data(contentsOf: fixture.input) == original)
    }

    @Test func undoAfterCommaKeepsEarlierSentences() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try await fixture.edit([("導入。", 0, 0.8), ("最初に、", 0.9, 1.2),
                                             ("右上を押して、", 1.2, 1.68), ("今のなし、", 1.84, 2.64),
                                             ("左上を押してください。", 2.8, 4.48)])
        #expect(result.text == "導入。左上を押してください。")
        #expect(result.undoCount == 1)
    }

    @Test func removesOnlyPreviousSentence() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try await fixture.edit([("導入。", 0, 1), ("誤り。", 1.2, 2), ("今のなし。", 2.1, 2.8), ("訂正。", 3, 5)])
        #expect(result.text == "導入。訂正。")
        #expect(result.undoCount == 1)
        let samples = try fixture.samples()
        #expect(samples.first == 1_000 && samples.last == -1_000)
        #expect(samples.count < 16_000 * 4)
    }

    @Test(arguments: [("今のなし。", false), ("今のなしという指示。", true), ("「今のなし」。", true)])
    func preservesOrdinaryMentionsAndDisabledUndo(args: (String, Bool)) async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try await fixture.edit([("例。", 0, 1), (args.0, 1, 3), ("次。", 3, 5)], undo: args.1)
        #expect(result.text == "例。" + args.0 + "次。")
        #expect(result.undoCount == 0)
        #expect(try fixture.samples().count == 5 * 16_000)
    }

    @Test(arguments: [Int16(0), 2_000])
    func shortensOnlyQuietGaps(middle: Int16) async throws {
        let fixture = try Fixture(middle: middle)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = try await fixture.edit([("前。", 0, 1), ("後。", 3, 5)], shorten: true)
        #expect(result.text == "前。後。")
        let samples = try fixture.samples()
        #expect(samples.count == (middle == 0 ? 54_400 : 80_000))
        #expect(samples.first == 1_000 && samples.last == -1_000)
    }

    @Test func rejectsIncompleteOrInvalidTimesWithoutTouchingRecording() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let original = try Data(contentsOf: fixture.input)
        for bad in try [Data(), fixture.transcript([]), fixture.transcript([("前", 0, 1)], stop: "limit"),
                        fixture.transcript([("前", 0, 2), ("後", 1, 4)]), fixture.transcript([("前", -1, 2)]),
                        fixture.transcript([("前", 0, 6)]), fixture.transcript([("前", 2, 1)])] {
            await #expect(throws: (any Error).self) {
                try await VoiceEditor.edit(input: fixture.input, transcript: bad, undo: true,
                                           shortenPauses: true, output: fixture.output)
            }
        }
        await #expect(throws: (any Error).self) {
            try await VoiceEditor.edit(input: fixture.input, transcript: fixture.transcript([("前", 0, 1)]),
                                       undo: true, shortenPauses: true, output: fixture.input)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        #expect(try Data(contentsOf: fixture.input) == original)
    }
}
