import ForblazeCore
import Testing
@testable import ForblazeMacOS

private actor BoundaryProbe {
    private(set) var sizes: [Int] = []

    func recognize(_ audio: [Float], left: String, right: String, context: String?) throws -> String {
        sizes.append(audio.count)
        if !audio.contains(0.2) { return left }
        if !audio.contains(0.1) { return right }
        guard let context else { throw SessionFailure.recognition }
        return context
    }
}

@MainActor struct CohereBoundaryTests {
    private let head = [Float](repeating: 0.1, count: 13 * 16_000) + [Float](repeating: 0, count: 9_600)
    private let tail = [Float](repeating: 0.2, count: 5 * 16_000)

    private func advance(_ finalizer: CohereFinalizer, _ audio: [Float]) async throws {
        finalizer.advance(audio)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while finalizer.isBusy, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(!finalizer.isBusy)
    }

    @Test func rexPublishesPausedSpeechAndKeepsTheNextPhrase() async throws {
        let audio = [Float](repeating: 0.1, count: 6 * 16_000)
        let pause = [Float](repeating: 0, count: 8_000)
        let finalizer = CohereFinalizer { $0.contains(0.2) ? "続き" : "確定" }
        try await advance(finalizer, audio + pause)
        #expect(finalizer.prefix.isEmpty)
        var updates: [String] = []
        let rex = CohereFinalizer { $0.contains(0.2) ? "続き" : "確定" }
        rex.onPrefix = { text, end in
            #expect(end == 6.25)
            updates.append(text)
        }
        try await advance(rex, audio)
        #expect(rex.prefix.isEmpty)
        try await advance(rex, audio + pause)
        #expect(updates == ["確定"])
        #expect(try await rex.finish(audio + pause + tail) == "確定続き")
    }

    @Test func usesFollowingSpeechBeforeStopWithoutChangingEitherTranscript() async throws {
        let probe = BoundaryProbe()
        let finalizer = CohereFinalizer {
            try await probe.recognize($0, left: "最初の文。昨日お伝えした通り。", right: "今月の予定を変更します。",
                                      context: "昨日お伝えした通り、今月の予定を調整します。")
        }
        try await advance(finalizer, head)
        let cut = finalizer.consumed
        let recording = head + tail
        try await advance(finalizer, recording)
        try await advance(finalizer, recording)
        #expect(await probe.sizes.count == 2)
        #expect(finalizer.consumed == cut)
        #expect(try await finalizer.finish(recording) == "最初の文。昨日お伝えした通り、今月の予定を変更します。")
        let sizes = await probe.sizes
        #expect(sizes.count == 3)
        #expect(sizes.first == cut && sizes.last == recording.count - cut)
    }

    @Test(arguments: [
        ("明日の会議で使う。", "資料を先に共有します。", "明日の会議で使う資料を先に共有します。", ""),
        ("今後の予定については?", "来週の会議で相談します。", "今後の予定については、来週の会議で相談します。", "、"),
        ("この件は解決しました。", "次は予算を確認します。", "この件は解決しました。次は予算を確認します。", "。"),
        ("準備はできましたか？", "それでは始めます。", "準備はできましたか?それでは始めます。", "？"),
        ("昨日お伝えした通り。", "今月の予定を変更します。", "昨日の連絡通り、今月の予定を変更します。", "。"),
        ("昨日お伝えした通り。", "今月の予定を変更します。", "昨日お伝えした通り、来年の予定を変更します。", "。"),
        ("昨日お伝えした通り。", "今月の予定を変更します。", "お伝えした通り、今月の予定。お伝えした通り。今月の予定。", "。")
    ])
    func changesOnlyAnUnambiguousBoundary(left: String, right: String, context: String, mark: String) async throws {
        let probe = BoundaryProbe()
        let finalizer = CohereFinalizer {
            try await probe.recognize($0, left: left, right: right, context: context)
        }
        try await advance(finalizer, head)
        try await advance(finalizer, head + tail)
        #expect(try await finalizer.finish(head + tail) == String(left.dropLast()) + mark + right)
    }

    @Test func missingContextKeepsTheFastResultWithoutRetryingTheWholeRecording() async throws {
        let probe = BoundaryProbe()
        let finalizer = CohereFinalizer {
            try await probe.recognize($0, left: "確認しました。", right: "次の話題です。", context: nil)
        }
        try await advance(finalizer, head)
        try await advance(finalizer, head + tail)
        #expect(try await finalizer.finish(head + tail) == "確認しました。次の話題です。")
        #expect(await probe.sizes.count == 3)
    }

    @Test func silenceAfterCutDoesNotTriggerASecondRecognition() async throws {
        let probe = BoundaryProbe()
        let finalizer = CohereFinalizer {
            try await probe.recognize($0, left: "確認しました。", right: "", context: nil)
        }
        try await advance(finalizer, head)
        let recording = head + [Float](repeating: 0, count: 5 * 16_000)
        try await advance(finalizer, recording)
        #expect(try await finalizer.finish(recording) == "確認しました。")
        #expect(await probe.sizes.count == 1)
    }

    @Test func stoppingBeforeEnoughSpeechDoesNotLaunchAContextRequest() async throws {
        let probe = BoundaryProbe()
        let finalizer = CohereFinalizer {
            try await probe.recognize($0, left: "確認しました。", right: "はい。", context: nil)
        }
        try await advance(finalizer, head)
        let recording = head + tail.prefix(8_000)
        try await advance(finalizer, recording)
        #expect(try await finalizer.finish(recording) == "確認しました。はい。")
        #expect(await probe.sizes.count == 2)
    }

    @Test func longPauseKeepsTheSentenceBreakWithoutAnExtraRequest() async throws {
        let probe = BoundaryProbe()
        let finalizer = CohereFinalizer {
            try await probe.recognize($0, left: "説明は以上です。", right: "次の議題です。",
                                      context: "説明は以上です、次の議題です。")
        }
        try await advance(finalizer, head)
        let recording = head + [Float](repeating: 0, count: 4 * 16_000) + tail
        try await advance(finalizer, recording)
        #expect(try await finalizer.finish(recording) == "説明は以上です。次の議題です。")
        #expect(await probe.sizes.count == 2)
    }

    @Test func stopWaitsForThePendingCheckBeforeUsingTheSameModelForTheTail() async throws {
        let release = AsyncStream<Void>.makeStream()
        let probe = BoundaryProbe()
        let finalizer = CohereFinalizer { audio in
            if audio.contains(0.1), audio.contains(0.2) {
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            return try await probe.recognize(audio, left: "資料を確認して。", right: "問題があれば教えてください。",
                                             context: "資料を確認して、問題があれば")
        }
        try await advance(finalizer, head)
        let recording = head + tail
        finalizer.advance(recording)
        try #require(finalizer.isBusy)
        let stopped = Task { try await finalizer.finish(recording) }
        await Task.yield()
        #expect(await probe.sizes.count == 1)
        release.continuation.yield(())
        #expect(try await stopped.value == "資料を確認して、問題があれば教えてください。")
        #expect(await probe.sizes.count == 3)
    }

    @Test func successiveCutsUseTheirOwnContextAndPreserveTheLastPeriod() async throws {
        let finalizer = CohereFinalizer { audio in
            if audio.contains(0.1) {
                return audio.contains(0.2) ? "明日の会議で使う資料を確認して" : "明日の会議で使う。"
            }
            if audio.contains(0.2) {
                return audio.contains(0.3) ? "資料を確認して、問題があれば" : "資料を確認して。"
            }
            return "問題があれば教えてください。"
        }
        try await advance(finalizer, head)
        let middle = head + [Float](repeating: 0, count: 12_800) + tail
        try await advance(finalizer, middle)
        let secondCut = middle + [Float](repeating: 0.2, count: 8 * 16_000) + [Float](repeating: 0, count: 9_600)
        try await advance(finalizer, secondCut)
        #expect(finalizer.prefix == "明日の会議で使う資料を確認して。")
        let recording = secondCut + [Float](repeating: 0.3, count: 4 * 16_000)
        try await advance(finalizer, recording)
        #expect(try await finalizer.finish(recording) == "明日の会議で使う資料を確認して、問題があれば教えてください。")
    }
}
