import Testing
import AppKit
import ForblazeCore
import ForblazeApplication

private actor LearningDictionary: DictionaryEditingStore, CorrectionStore {
    private var text = ""
    private var candidate: CorrectionCandidate?
    func readText() -> String { text }
    func saveText(_ text: String, replacing original: String) { self.text = text }
    func candidates() -> [CorrectionCandidate] { candidate.map { [$0] } ?? [] }
    func record(_ rule: DictionaryRule, session: SessionID) -> CorrectionCandidate? {
        let count = (candidate?.count ?? 0) + 1
        candidate = .init(rule: rule, count: count, lastCorrectedAt: Date())
        return count == 2 ? candidate : nil
    }
    func accept(_ rule: DictionaryRule) throws {
        guard candidate?.rule == rule else { throw DictionaryFailure.changed }
        text += "\(rule.source) => \(rule.replacement)\n"
        candidate = nil
    }
    func dismiss(_ rule: DictionaryRule) { candidate = nil }
    func resetLearning() { candidate = nil }
}

@MainActor struct CorrectionLearningTests {
    let rule = DictionaryRule(source: "残り火", replacement: "Nokoribi")

    @Test func proposesOnlyAWordAndWaitsForApproval() async {
        let store = LearningDictionary()
        let model = DictionaryEditorModel(store: store)
        await model.load()
        #expect(await model.recordCorrection(.init(), from: "使用", to: "仕様") == nil)
        #expect(await store.candidates().isEmpty)
        #expect(await model.recordCorrection(.init(), from: "残り火を確認", to: "Nokoribiを確認") == nil)
        #expect(model.candidates.first?.count == 1)
        let proposal = await model.recordCorrection(.init(), from: "残り火が好き", to: "Nokoribiが好き")
        #expect(proposal?.rule == rule)
        #expect(model.candidates.first?.count == 2)
        #expect(await store.readText() == "")
        await model.updateLearning(.accept(rule))
        #expect(model.candidates.isEmpty && model.savedRules == [rule])
        #expect(await store.readText() == "残り火 => Nokoribi\n")
    }

    @Test func pendingEditorTextIsNeverDiscardedByAProposal() async {
        let store = LearningDictionary()
        let model = DictionaryEditorModel(store: store)
        _ = await store.record(rule, session: .init())
        await model.load()
        model.text = "作業中 => Draft"
        await model.updateLearning(.accept(rule))
        #expect(model.learningError != nil && model.text == "作業中 => Draft")
        #expect(await store.readText() == "")
        #expect(model.candidates.map(\.rule) == [rule])
    }

    @Test func dismissalResetAndStaleApprovalDoNotRegisterWords() async {
        let store = LearningDictionary()
        let model = DictionaryEditorModel(store: store)
        _ = await store.record(rule,session:.init())
        await model.load()
        #expect(model.candidates.map(\.rule) == [rule])
        await model.updateLearning(.dismiss(rule))
        #expect(await store.candidates().isEmpty)
        await model.updateLearning(.accept(rule))
        #expect(model.learningError != nil)
        _ = await store.record(rule,session:.init())
        await model.updateLearning(.reset)
        #expect(await store.candidates().isEmpty)
        #expect(await store.readText() == "")
    }
}


@MainActor struct CorrectionProposalTests {
    @Test func savingErrorIsVisibleWithoutTakingFocus() {
        _ = NSApplication.shared
        let controller = CorrectionProposalController()
        defer { controller.hide() }
        controller.showError("変更を保存できませんでした。")
        #expect(controller.panel.isVisible && !controller.panel.canBecomeKey)
    }

    @Test func proposalDoesNotTakeFocusAndExpiresWithoutAccepting() async throws {
        _ = NSApplication.shared
        let controller = CorrectionProposalController()
        defer { controller.hide() }
        let candidate = CorrectionCandidate(rule: .init(source: "コーデックス", replacement: "Codex"), count: 2, lastCorrectedAt: Date())
        controller.show(candidate, duration: .milliseconds(50)) { _ in Issue.record("操作せずに登録または見送りが実行された") }
        #expect(controller.panel.isVisible && !controller.panel.canBecomeKey && !controller.panel.canBecomeMain)
        let deadline = ContinuousClock.now + .seconds(2)
        while controller.panel.isVisible && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.panel.isVisible)
    }
}
