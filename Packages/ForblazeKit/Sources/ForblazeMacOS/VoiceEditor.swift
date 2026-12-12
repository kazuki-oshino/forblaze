import AVFoundation
import Foundation

public struct VoiceEditResult: Sendable {
    public let text: String
    public let undoCount: Int
}

public enum VoiceEditor {
    private enum Failure: LocalizedError {
        case transcript, empty, audio

        var errorDescription: String? {
            switch self {
            case .transcript: "発話の位置を確認できません。元の録音を確認してください。"
            case .empty: "編集後に発話が残りません。録音内容と「今のなし」の設定を確認してください。"
            case .audio: "音声を編集できませんでした。元の録音を確認してください。"
            }
        }
    }

    private struct Transcript: Decodable {
        struct Token: Decodable {
            let text: String
            let start: Double
            let end: Double
        }

        let stop: String
        let text: String
        let tokens: [Token]

        func validate(duration: Double) throws {
            guard stop == "complete" else { throw Failure.transcript }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.empty }
            guard !tokens.isEmpty, tokens.map(\.text).joined() == text else { throw Failure.transcript }
            var previousEnd = 0.0
            for token in tokens {
                guard token.start >= previousEnd, token.end > token.start,
                      token.end <= duration + 0.08 else { throw Failure.transcript }
                previousEnd = token.end
            }
        }

        // Nano では「あ、今のなし、左上…」が一つの segment になる。句読点で区切られた合図だけを拾う。
        func cueEnd(at start: Int) -> Int? {
            var phrase = ""
            for i in start..<min(tokens.count, start + 8) {
                phrase += tokens[i].text
                if let mark = phrase.last, "。！？!?、，,".contains(mark) {
                    if phrase == "あ、" { continue }
                    phrase.removeLast()
                } else if i + 1 < tokens.count { continue }
                return phrase == "今のなし" || phrase == "あ、今のなし" ? i + 1 : nil
            }
            return nil
        }

        func retained(undo: Bool) -> (indices: [Int], count: Int) {
            guard undo else { return (Array(tokens.indices), 0) }
            var sentences: [Range<Int>] = []
            var index = 0, count = 0
            while index < tokens.count {
                if !sentences.isEmpty, let end = cueEnd(at: index) {
                    sentences.removeLast()
                    count += 1
                    index = end
                    continue
                }
                let first = index
                repeat {
                    index += 1
                    guard let mark = tokens[index - 1].text.last else { continue }
                    if "。！？!?".contains(mark) { break }
                    if "、，,".contains(mark), cueEnd(at: index) != nil { break }
                } while index < tokens.count
                sentences.append(first..<index)
            }
            return (sentences.flatMap { $0 }, count)
        }
    }

    @concurrent public static func edit(input: URL, transcript: Data, undo: Bool,
                                        shortenPauses: Bool, output: URL) async throws -> VoiceEditResult {
        try Task.checkCancellation()
        guard let result = try? JSONDecoder().decode(Transcript.self, from: transcript) else { throw Failure.transcript }
        guard !FileManager.default.fileExists(atPath: output.path),
              let source = try? AVAudioFile(forReading: input, commonFormat: .pcmFormatInt16, interleaved: false),
              source.processingFormat.channelCount == 1, source.length > 0 else { throw Failure.audio }
        let rate = source.processingFormat.sampleRate
        let duration = Double(source.length) / rate
        try result.validate(duration: duration)
        let (indices, count) = result.retained(undo: undo)
        guard let first = indices.first, let last = indices.last else { throw Failure.empty }
        let tokens = result.tokens
        let text = indices.map { tokens[$0].text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.empty }

        // 合図と訂正が近いときは隣の発話との中点まで、離れていれば前後 120 ms まで残す。
        func left(_ i: Int) -> Double {
            i == 0 ? 0 : max(tokens[i].start - 0.12, (tokens[i - 1].end + tokens[i].start) / 2)
        }
        func right(_ i: Int) -> Double {
            i + 1 == tokens.count ? duration : min(tokens[i].end + 0.12, (tokens[i].end + tokens[i + 1].start) / 2)
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 16_384),
              let samples = buffer.int16ChannelData?[0] else { throw Failure.audio }
        do {
            let file = try AVAudioFile(forWriting: output, settings: source.processingFormat.settings,
                                       commonFormat: .pcmFormatInt16, interleaved: false)
            defer { file.close() }
            func frames(_ seconds: Double) -> Int64 { min(source.length, Int64((seconds * rate).rounded())) }
            func read(_ from: Double, _ to: Double, checkingSilence: Bool = false) throws -> Bool {
                var remaining = frames(to) - frames(from)
                source.framePosition = frames(from)
                while remaining > 0 {
                    try Task.checkCancellation()
                    let amount = AVAudioFrameCount(min(remaining, Int64(buffer.frameCapacity)))
                    try source.read(into: buffer, frameCount: amount)
                    let received = buffer.frameLength
                    guard received > 0 else { throw Failure.audio }
                    if checkingSilence {
                        // 認識から漏れた音声を切らないよう、PCM に音があれば区間ごと残す。
                        if UnsafeBufferPointer(start: samples, count: Int(received)).contains(where: { $0.magnitude > 500 }) {
                            return false
                        }
                    } else {
                        try file.write(from: buffer)
                    }
                    remaining -= Int64(received)
                }
                return true
            }
            var start = left(first)
            for (a, b) in zip(indices, indices.dropFirst()) {
                if b != a + 1 {
                    _ = try read(start, right(a))
                    start = left(b)
                } else if shortenPauses, tokens[b].start - tokens[a].end > 1,
                          try read(tokens[a].end + 0.2, tokens[b].start - 0.2, checkingSilence: true) {
                    _ = try read(start, tokens[a].end + 0.2)
                    start = tokens[b].start - 0.2
                }
            }
            _ = try read(start, right(last))
            guard file.framePosition > 0 else { throw Failure.empty }
        } catch is CancellationError { throw CancellationError() }
          catch let error as Failure { throw error }
          catch { throw Failure.audio }
        return VoiceEditResult(text: text, undoCount: count)
    }
}
