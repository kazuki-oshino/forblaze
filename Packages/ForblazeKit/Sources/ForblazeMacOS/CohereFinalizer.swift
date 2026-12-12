import ForblazeCore

/// 録音ごとに一つ。無音の中央までの認識を先に済ませ、停止時には未処理の音声だけを渡す。
/// 元のPCMは呼び出し側に残し、先読みが失敗したら全文認識に戻す。
@MainActor final class CohereFinalizer {
    private static let rate = AudioConversion.cohereSampleRate
    private static let frame = rate / 50        // 20 ms
    private static let pause = rate / 2         // 500 ms
    private static let minimum = rate * 12
    private let transcribe: @Sendable ([Float]) async throws -> String
    private var work: Task<Void, Never>?
    private var scanned = 0
    private var quiet = 0
    private var failed = false
    private(set) var consumed = 0
    private(set) var prefix = ""
    var isBusy: Bool { work != nil }

    init(transcribe: @escaping @Sendable ([Float]) async throws -> String) {
        self.transcribe = transcribe
    }

    func advance(_ pcm: [Float]) {
        guard !failed, !isBusy, !Task.isCancelled else { return }
        scanned = max(scanned, consumed + Self.minimum)
        while scanned + Self.frame <= pcm.count {
            let next = scanned + Self.frame
            let energy = pcm[scanned..<next].reduce(Float.zero) { $0 + $1 * $1 }
            quiet = energy <= Float(Self.frame) * 0.00001 ? quiet + Self.frame : 0
            scanned = next
            guard quiet >= Self.pause else { continue }
            let end = scanned - Self.pause / 2
            quiet = 0
            let audio = Array(pcm[consumed..<end])
            work = Task { [weak self, transcribe] in
                let text = try? await transcribe(audio)
                guard let self else { return }
                defer { self.work = nil }
                guard !Task.isCancelled, let text, !text.isEmpty else {
                    self.failed = true
                    return
                }
                let combined = Self.join(self.prefix, text)
                guard combined.count <= RetentionLimits.recordingCharacters else {
                    self.failed = true
                    return
                }
                self.prefix = combined
                self.consumed = end
            }
            return
        }
    }

    func finish(_ pcm: [Float]) async throws -> String {
        if let work {
            await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        }
        try Task.checkCancellation()
        guard !failed, consumed > 0, consumed <= pcm.count else { return try await transcribe(pcm) }
        let tail = pcm[consumed...]
        if tail.allSatisfy({ abs($0) < 0.001 }) { return prefix }
        do {
            let text = try await transcribe(Array(tail))
            try Task.checkCancellation()
            let result = Self.join(prefix, text)
            if !text.isEmpty, result.count <= RetentionLimits.recordingCharacters { return result }
        } catch {
            try Task.checkCancellation()
        }
        return try await transcribe(pcm)
    }

    func cancel() async {
        work?.cancel()
        await work?.value
    }

    static func join(_ first: String, _ second: String) -> String {
        func isWord(_ character: Character?) -> Bool {
            guard let character else {return false}
            return character.isASCII && (character.isLetter || character.isNumber)
        }
        let separator = isWord(first.last) && isWord(second.first) ? " " : ""
        return first + separator + second
    }
}
