import Foundation
import Synchronization
import Testing
import ForblazeCore
@testable import ForblazeApplication
@testable import ForblazeMacOS

// Chrome の段落付き編集欄。AXValue の段落区切りは AXSelectedTextRange の長さに含まれない。
// 最後の空段落だけは <br> があり、最初の入力まで範囲側にも改行が残る。
private final class ParagraphAccess: FocusAccessibilityAccess {
    struct Field {
        let prefix: String
        var paragraph: String
        let suffix: String
        var selection: NSRange
        var selections: [NSRange] = []
        var posts = 0

        var value: String { prefix + "\n" + paragraph + suffix }
        var indexed: String { prefix + (paragraph.isEmpty ? "\n" : paragraph) + suffix }
        var range: NSRange { NSRange(location: selection.location - prefix.utf16.count, length: selection.length) }
    }

    let field: Mutex<Field>
    init(prefix: String, paragraph: String, suffix: String) {
        field = Mutex(Field(prefix: prefix, paragraph: paragraph, suffix: suffix,
                            selection: NSRange(location: (prefix + paragraph).utf16.count, length: 0)))
    }

    func application(process: Int32) -> Int { 1 }
    func focusedElement(in app: Int) -> Int? { 1 }
    func capability(of element: Int) -> TargetCapability { .editable }
    func elementsEqual(_ lhs: Int, _ rhs: Int) -> Bool { lhs == rhs }
    func manualAccessibility(in app: Int) -> ManualAccessibilityState { .unsupported }
    func enableManualAccessibility(in app: Int) -> Bool { false }
    func canSelectText(in element: Int) -> Bool { true }

    func textState(of element: Int) -> AccessibleTextState? {
        field.withLock { field in
            let selected = (field.indexed as NSString).substring(with: field.selection)
            return AccessibleTextState(value: field.value, selection: field.selection, selectedText: selected)
                .aligned(to: field.indexed)
        }
    }

    func select(_ range: NSRange, in element: Int) -> Bool {
        field.withLock { field in
            field.selections.append(range)
            guard range.location >= field.prefix.utf16.count, NSMaxRange(range) <= field.indexed.utf16.count else { return false }
            field.selection = range
            return true
        }
    }

    func insert(_ text: String) -> Bool {
        field.withLock { field in
            guard let range = Range(field.range, in: field.paragraph) else { return false }
            field.posts += 1
            field.paragraph.replaceSubrange(range, with: text)
            field.selection = NSRange(location: field.selection.location + text.utf16.count, length: 0)
            return true
        }
    }
}

@MainActor private final class ParagraphPoster: TextEventPoster {
    let access: ParagraphAccess
    init(_ access: ParagraphAccess) { self.access = access }
    func post(_ stroke: TextStroke, to target: Int32?) -> Bool {
        guard case .unicode(let text) = stroke, target == 1 else { return false }
        return access.insert(text)
    }
}

struct ParagraphInputTests {
    private actor EmptyDictionary: DictionaryStore {
        func load() -> DictionarySnapshot { .init(samples: "", personal: "") }
        func save(_ text: String) {}
    }

    @MainActor @Test(arguments: ["", "既存の文🙂"])
    func repeatedPreviewsAndFinalsStayInTheSecondParagraph(initial: String) async throws {
        let prefix = "前の段落🙂", suffix = initial.isEmpty ? "" : "後続の原文"
        let access = ParagraphAccess(prefix: prefix, paragraph: initial, suffix: suffix)
        let clock = MonotonicSessionClock()
        let focus = AXFocusService(probe: NativeFocusProbe(access: access, waitForEdit: {}), process: { 1 }, clock: clock)
        let sink = CGEventTextSink(focus: focus, poster: ParagraphPoster(access), clock: clock)
        let input = LiveInputSession(focus: focus, dictionary: EmptyDictionary(), sink: sink, clock: clock)
        input.defersPublicationUntilStop = { true }
        var failures: [SessionFailure] = []
        input.onFailure = { _, reason in failures.append(reason) }
        var expected = initial
        for turn in 0..<5 {
            let id = SessionID(), segment = SegmentID()
            var state = SessionState()
            _ = state.handle(.toggle(id)); input.update(state)
            let epoch = try await input.prepare(session: id)
            _ = state.handle(.prepared(id, epoch)); input.update(state)
            try #require(input.previewsInField)
            if turn < 3 {
                for preview in ["こ", "こんに"] {
                    input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: preview, isFinal: false))
                    await input.drain()
                    try #require(input.previewsInField)
                    #expect(access.field.withLock { $0.value } == prefix + "\n" + expected + preview + suffix)
                }
            }
            _ = state.handle(.toggle(SessionID())); input.update(state)
            let final = "確定\(turn)。"
            input.receive(.init(session: id, segment: segment, range: .init(0, 2), text: final, isFinal: true))
            try await input.publishFinalText()
            await input.drain()
            try #require(failures.isEmpty)
            if turn < 3 {
                #expect(access.field.withLock { $0.selections.last } == NSRange(location: (prefix + expected).utf16.count, length: 3))
            }
            expected += final
            #expect(access.field.withLock { $0.value } == prefix + "\n" + expected + suffix)
            await input.close()
        }
        #expect(access.field.withLock { $0.posts } == 11)
    }

    @Test func rangeCoordinatesKeepActualLineBreaksAndEmoji() throws {
        let value = "前🙂\n本\n文\n末尾"
        let raw = AccessibleTextState(value: value, selection: NSRange(location: 6, length: 2), selectedText: "末尾")
        let aligned = try #require(raw.aligned(to: "前🙂本\n文末尾"))
        #expect(aligned.value == value)
        #expect(aligned.selection == NSRange(location: 8, length: 2))
        #expect(aligned.nativeRange(for: aligned.selection) == raw.selection)
        #expect(raw.aligned(to: value) == raw)
        #expect(raw.aligned(to: "前🙂本\n別末尾") == nil)
        #expect(raw.aligned(to: "前🙂本\n文") == nil)
        #expect(aligned.nativeRange(for: NSRange(location: 4, length: 5)) == nil)
    }

    @Test func anUnindexedBreakCannotBeIncludedInASelection() {
        let state = AccessibleTextState(value: "前\n後", selection: .init(location: 0, length: 2), selectedText: "前後")
        #expect(state.aligned(to: "前後") == nil)
    }

    @Test func paragraphBoundaryRequiresAnExactReadback() throws {
        let state = AccessibleTextState(value: "前\n後", selection: .init(location: 1, length: 0), selectedText: "")
        let change = LocalizedTextReplacement(expectedTail: "", replacement: "仮", preservedSuffix: "",
                                              dictationBounds: .init(before: "前", after: "\n後"))
        let plan = try LocalizedTextPlan(change: change, state: state)
        let actual = AccessibleTextState(value: "前\n仮後", selection: .init(location: 2, length: 0), selectedText: "")
        let changed = AccessibleTextState(value: "前\n仮別", selection: actual.selection, selectedText: "")
        #expect(plan.boundaryChange(for: change, actual: actual) == nil)
        let edited = try #require(changed.aligned(to: "前仮別"))
        #expect(plan.boundaryChange(for: change, actual: edited) == nil)
        let aligned = try #require(actual.aligned(to: "前仮後"))
        #expect(plan.boundaryChange(for: change, actual: aligned)?.kind == .nextParagraph)
    }

    @Test(arguments: [
        ("本文", "\n", "本文後"),                      // 段落末の通常の改行
        ("本文\n", "\n続き", "本文\n後続き"),          // 文中の空行
        ("本文\n\n", "\n", "本文\n後"),              // 改行が二つ消えた
        ("本文\n\n", "\n", "変更\n\n後"),            // 発行中に本文が変わった
        ("本文\n\n", "\n", "本文\n\n後\n")           // 改行がそのまま残った
    ])
    func onlyATrailingPlaceholderCanDisappear(before: String, after: String, readback: String) throws {
        let state = AccessibleTextState(value: before + after, selection: .init(location: before.utf16.count, length: 0), selectedText: "")
        let change = LocalizedTextReplacement(expectedTail: "", replacement: "後", preservedSuffix: "",
                                              dictationBounds: .init(before: before, after: after))
        let plan = try LocalizedTextPlan(change: change, state: state)
        let actual = AccessibleTextState(value: readback, selection: plan.replaced.selection, selectedText: "")
        #expect(plan.boundaryChange(for: change, actual: actual) == nil)
    }
}
