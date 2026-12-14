import ForblazeCore

/// 録音ごとに一つ。無音の中央までの認識を先に済ませ、停止時には未処理の音声だけを渡す。
/// 元のPCMは呼び出し側に残し、先読みが失敗したら全文認識に戻す。
@MainActor final class CohereFinalizer {
    private static let rate = AudioConversion.cohereSampleRate
    private static let frame = rate / 50        // 20 ms
    private static let pause = rate / 2         // 500 ms
    var onPrefix: ((_ text: String, _ end: Double) -> Void)?
    private static let beforeCut = rate * 7 / 2    // 区切り前の3.5秒
    private static let afterResume = rate * 3 / 2  // 発話再開後の1.5秒
    private static let resumeLimit = rate * 3
    private let transcribe: @Sendable ([Float]) async throws -> String
    private var work: Task<Void, Never>?
    private var scanned = 0
    private var quiet = 0
    private var failed = false
    private var contextSearch: Int?
    private var boundaryContext: String?
    private(set) var consumed = 0
    private(set) var prefix = ""
    var isBusy: Bool { work != nil }

    init(transcribe: @escaping @Sendable ([Float]) async throws -> String) {
        self.transcribe = transcribe
    }

    func advance(_ pcm: [Float]) {
        guard !failed, !isBusy, !Task.isCancelled else { return }
        if let contextSearch {
            checkBoundary(pcm, from: contextSearch)
            if isBusy { return }
        }
        let minimum = Self.rate * (onPrefix == nil ? 12 : 6)
        scanned = max(scanned, consumed + minimum)
        while scanned + Self.frame <= pcm.count {
            let next = scanned + Self.frame
            quiet = Self.isQuiet(pcm[scanned..<next]) ? quiet + Self.frame : 0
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
                let combined = Self.join(self.prefix, text, context: self.boundaryContext)
                guard combined.count <= RetentionLimits.recordingCharacters else {
                    self.failed = true
                    return
                }
                self.prefix = combined
                self.consumed = end
                self.onPrefix?(combined, Double(end) / Double(Self.rate))
                self.boundaryContext = nil
                self.contextSearch = CohereBoundary.canCheck(text) ? self.scanned : nil
            }
            return
        }
    }

    private static func isQuiet(_ frame: ArraySlice<Float>) -> Bool {
        frame.reduce(Float.zero) { $0 + $1 * $1 } <= Float(frame.count) * 0.00001
    }

    // 続きの発話があれば区切りをまたいで一度だけ認識する。停止後は追加の推論を始めない。
    private func checkBoundary(_ pcm: [Float], from offset: Int) {
        var start = offset
        let limit = consumed + Self.resumeLimit
        while start < limit, start + Self.frame <= pcm.count,
              Self.isQuiet(pcm[start..<(start + Self.frame)]) {
            start += Self.frame
        }
        guard start < limit else { contextSearch = nil; return }
        contextSearch = start
        let end = start + Self.afterResume
        guard end <= pcm.count else { return }
        contextSearch = nil
        let audio = Array(pcm[max(0, consumed - Self.beforeCut)..<end])
        work = Task { [weak self, transcribe] in
            let text = try? await transcribe(audio)
            guard let self else { return }
            defer { self.work = nil }
            if !Task.isCancelled { self.boundaryContext = text }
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
            let result = Self.join(prefix, text, context: boundaryContext)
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

    nonisolated static func join(_ first: String, _ second: String, context: String? = nil) -> String {
        if let context, let mark = CohereBoundary.replacement(first, second, context: context) {
            return String(first.dropLast()) + mark.text + second
        }
        func isWord(_ character: Character?) -> Bool {
            guard let character else {return false}
            return character.isASCII && (character.isLetter || character.isNumber)
        }
        let separator = isWord(first.last) && isWord(second.first) ? " " : ""
        return first + separator + second
    }
}
