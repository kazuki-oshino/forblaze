import Foundation
import Testing
import ForblazeApplication
import ForblazeCore
@testable import ForblazeMacOS

struct CorrectionStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let rule = DictionaryRule(source: "フォーブレイズ", replacement: "Forblaze")
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private var file: URL { directory.appendingPathComponent("corrections.json") }

    @Test func suggestsOnlyOnSecondDistinctSessionAndPersistsOnlyCorrectionData() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store: any CorrectionStore = FileDictionaryStore(directory: directory, now: { date })
        let first = SessionID(), second = SessionID()
        #expect(try await store.record(rule, session: first) == nil)
        #expect(try await store.record(rule, session: first) == nil)
        #expect(try await store.candidates() == [CorrectionCandidate(rule: rule, count: 1, lastCorrectedAt: date)])
        #expect(try await store.record(rule, session: second) == CorrectionCandidate(rule: rule, count: 2, lastCorrectedAt: date))
        #expect(try await store.record(rule, session: first) == nil)
        #expect(try await store.record(rule, session: SessionID()) == nil)
        let reopened = FileDictionaryStore(directory: directory, now: { date })
        #expect(try await reopened.candidates() == [CorrectionCandidate(rule: rule, count: 3, lastCorrectedAt: date)])
        #expect(try await reopened.load().rules.isEmpty)
        let data = try String(contentsOf: file, encoding: .utf8)
        #expect(!data.contains(first.value.uuidString))
        #expect(!data.contains(second.value.uuidString))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    @Test func approvalAppendsToCurrentDictionaryAndNextSnapshotAppliesIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        let original = "# 自分の用語\n辞書 => Dictionary"
        try await store.save(original)
        let before = try await store.load()
        await #expect(throws: DictionaryFailure.changed) { try await store.accept(rule) }
        _ = try await store.record(rule, session: SessionID())
        try await store.accept(rule)
        #expect(try await store.readText() == original + "\nフォーブレイズ => Forblaze\n")
        #expect(TextTransform(dictionary: before).apply(to: rule.source) == rule.source)
        #expect(TextTransform(dictionary: try await store.load()).apply(to: rule.source) == rule.replacement)
        #expect(try await store.candidates().isEmpty)
        await #expect(throws: DictionaryFailure.changed) { try await store.accept(rule) }
        await #expect(throws: DictionaryFailure.changed) { try await store.saveText("古い編集", replacing: original) }
        try await store.resetLearning()
        #expect(try await store.load().rules.contains(rule))
    }

    @Test func manualRegistrationAndSampleRulesTakePrecedence() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory, samples: "辞書 => Dictionary")
        _ = try await store.record(.init(source: "辞書", replacement: "Glossary"), session: SessionID())
        #expect(try await store.candidates().isEmpty)
        _ = try await store.record(rule, session: SessionID())
        let manual = "フォーブレイズ => forblaze"
        try await store.save(manual)
        await #expect(throws: DictionaryFailure.changed) { try await store.accept(rule) }
        #expect(try await store.readText() == manual)
        #expect(try await store.record(rule, session: SessionID()) == nil)
        #expect(try await store.candidates().isEmpty)
        try await store.save("")
        #expect(try await store.candidates().isEmpty)
    }

    @Test func ambiguousAndDismissedSourcesStaySuppressedUntilReset() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        let other = DictionaryRule(source: "コヒア", replacement: "Cohere")
        let first = SessionID()
        _ = try await store.record(rule, session: first)
        _ = try await store.record(other, session: first)
        _ = try await store.record(.init(source: rule.source, replacement: "Four Blaze"), session: SessionID())
        #expect(try await store.candidates().map(\.rule) == [other])
        try await store.dismiss(other)
        let reopened = FileDictionaryStore(directory: directory)
        for candidate in [rule, other] {
            #expect(try await reopened.record(candidate, session: SessionID()) == nil)
            await #expect(throws: DictionaryFailure.changed) { try await reopened.accept(candidate) }
        }
        #expect(try await reopened.candidates().isEmpty)
        try await reopened.resetLearning()
        _ = try await reopened.record(rule, session: first)
        #expect(try await reopened.candidates().map(\.rule) == [rule])
    }

    @Test func staleActionsAndExpiryCannotRestoreOldCorrections() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let day: TimeInterval = 86_400
        let first = FileDictionaryStore(directory: directory, now: { date })
        _ = try await first.record(rule, session: SessionID())
        let wrong = DictionaryRule(source: rule.source, replacement: "別の表記")
        await #expect(throws: DictionaryFailure.changed) { try await first.dismiss(wrong) }
        await #expect(throws: DictionaryFailure.changed) { try await first.accept(wrong) }
        let recent = FileDictionaryStore(directory: directory, now: { date.addingTimeInterval(29 * day) })
        #expect(try await recent.candidates().map(\.rule) == [rule])
        let expired = FileDictionaryStore(directory: directory, now: { date.addingTimeInterval(30 * day) })
        await #expect(throws: DictionaryFailure.changed) { try await expired.accept(rule) }
        #expect(try await expired.candidates().isEmpty)
        #expect(try await first.candidates().isEmpty)
        #expect(try await expired.record(rule, session: SessionID()) == nil)
    }

    @Test func failedDictionarySaveKeepsCandidateForRetry() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        _ = try await store.record(rule, session: SessionID())
        let full = String(repeating: "#", count: FileDictionaryStore.maximumBytes)
        try await store.save(full)
        await #expect(throws: DictionaryFailure.tooLarge) { try await store.accept(rule) }
        #expect(try await store.readText() == full)
        #expect(try await store.candidates().map(\.rule) == [rule])
        try await store.save("")
        try await store.accept(rule)
        #expect(try await store.load().rules == [rule])
    }

    @Test func invalidRulesCannotInsertDictionaryLines() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        for replacement in ["", "フォーブレイズ社", "一行目\n二行目 => 追加", "a => b", "前後に空白 "] {
            let invalid = DictionaryRule(source: rule.source, replacement: replacement)
            #expect(try await store.record(invalid, session: SessionID()) == nil)
            #expect(try await store.candidates().isEmpty)
        }
        #expect(try await store.load().rules.isEmpty)
    }

    @Test func keepsMostRecentCorrectionsWithinCapacity() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        for index in 0...128 {
            _ = try await store.record(.init(source: "用語\(index)", replacement: "Term"), session: SessionID())
        }
        let sources = try await store.candidates().map(\.rule.source)
        #expect(sources.count == 128)
        #expect(sources.first == "用語128")
        #expect(!sources.contains("用語0"))
    }

    @Test func fullDictionaryCannotSilentlyDropApprovedRule() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        _ = try await store.record(rule, session: SessionID())
        let full = (0..<RetentionLimits.dictionaryRules).map { "用語\($0) => Term" }.joined(separator: "\n")
        try await store.save(full)
        await #expect(throws: DictionaryFailure.tooLarge) { try await store.accept(rule) }
        #expect(try await store.readText() == full)
        #expect(try await store.candidates().map(\.rule) == [rule])
    }

    @Test func malformedOrOversizedLearningFileDoesNotDamageDictionaryAndCanBeReset() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        let manual = "コヒア => Cohere"
        try await store.save(manual)
        let invalid = Data("invalid json".utf8)
        try invalid.write(to: file)
        await #expect(throws: DictionaryFailure.read) { try await store.record(rule, session: SessionID()) }
        #expect(try Data(contentsOf: file) == invalid)
        try Data(repeating: 0, count: FileDictionaryStore.maximumBytes + 1).write(to: file)
        await #expect(throws: DictionaryFailure.tooLarge) { try await store.candidates() }
        try await store.resetLearning()
        #expect(try await store.candidates().isEmpty)
        #expect(try await store.readText() == manual)
    }

    @Test func doesNotFollowSymlinkForLearningData() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDictionaryStore(directory: directory)
        let original = try await store.readText()
        let destination = directory.appendingPathComponent("other.json")
        try Data("[]".utf8).write(to: destination)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: destination)
        await #expect(throws: DictionaryFailure.read) { try await store.record(rule, session: SessionID()) }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "[]")
        #expect(try await store.readText() == original)
    }
}
