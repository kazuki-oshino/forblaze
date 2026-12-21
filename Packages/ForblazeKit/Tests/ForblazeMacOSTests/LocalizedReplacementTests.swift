import AppKit
import Foundation
import Testing
import Synchronization
import ForblazeCore
@testable import ForblazeApplication
@testable import ForblazeMacOS

private final class RangeAccess:FocusAccessibilityAccess {
    enum ReadbackLag:CaseIterable {case snapshot,range,selectedText}
    struct State {
        var text:AccessibleTextState
        var focused=1
        var capability=TargetCapability.editable
        var settable=true
        var readable=true
        var selectionWorks=true
        var wrongSelection=false
        var capabilityReads=0
        var selections:[NSRange]=[]
        var posts=0
        var postDelay=0
        var postCaretLag=false
        var consumesEmptyLine=false
        var authorized=true
        var revokeAfterSelection=false
        var changeFocusAfterSelection=false
        var revokeAfterPost=false
        var mutateAfterPost=false
        var selectionReadbackDelay=0
        var restorationReadbackDelay=0
        var readbackLag=ReadbackLag.snapshot
        var pendingReadback:AccessibleTextState?
        var pendingReadbackCount=0
        var interruptSelectionWithMissingText:Bool?
        var missedFocus=false
        var missedText=false
    }
    let state:Mutex<State>
    init(text:String,caret:Int) {state=Mutex(.init(text:.init(value:text,selection:NSRange(location:caret,length:0),selectedText:"")))}
    func application(process:Int32)->Int {0}
    func focusedElement(in app:Int)->Int? {
        state.withLock {
            if $0.missedFocus {$0.missedFocus=false;return nil}
            return $0.focused
        }
    }
    func capability(of element:Int)->TargetCapability {state.withLock {$0.capabilityReads += 1;return $0.capability}}
    func elementsEqual(_ lhs:Int,_ rhs:Int)->Bool {lhs==rhs}
    func manualAccessibility(in app:Int)->ManualAccessibilityState {.unsupported}
    func enableManualAccessibility(in app:Int)->Bool {false}
    func canSelectText(in element:Int)->Bool {state.withLock {$0.settable}}
    func rexPrompt(of element: Int) -> RexPrompt? { state.withLock { RexPrompt.parse($0.text.value) } }
    func textState(of element:Int)->AccessibleTextState? {
        state.withLock {value in
            if value.missedText {value.missedText=false;return nil}
            guard value.readable else {return nil}
            if value.pendingReadbackCount>0 {
                value.pendingReadbackCount -= 1
                return value.pendingReadback
            }
            return value.text
        }
    }
    func select(_ range:NSRange,in element:Int)->Bool {
        state.withLock {value in
            value.selections.append(range)
            guard value.selectionWorks else {return false}
            let range=value.wrongSelection ? NSRange(location:0,length:0):range
            let before=value.text
            value.text = .init(value:value.text.value,selection:range,selectedText:(value.text.value as NSString).substring(with:range))
            value.pendingReadbackCount=value.selections.count==1 ? value.selectionReadbackDelay:value.restorationReadbackDelay
            switch value.readbackLag {
            case .snapshot:value.pendingReadback=before
            case .range:value.pendingReadback = .init(value:before.value,selection:before.selection,selectedText:value.text.selectedText)
            case .selectedText:value.pendingReadback = .init(value:before.value,selection:range,selectedText:before.selectedText)
            }
            if value.revokeAfterSelection {value.authorized=false}
            if value.changeFocusAfterSelection {value.focused=2}
            if value.selections.count==1,let missingText=value.interruptSelectionWithMissingText {
                value.missedFocus = !missingText
                value.missedText = missingText
            }
            return true
        }
    }
    func post(_ replacement:String) -> Bool {
        state.withLock {value in
            value.posts += 1
            value.pendingReadback = value.text
            value.pendingReadbackCount = value.postDelay
            let original = value.text.value as NSString
            var range = value.text.selection
            if value.consumesEmptyLine, original.hasSuffix("\n") {
                // ChatGPT の空行では、カーソルの前後どちらに見えても最後の <br> が文字に置き換わる。
                range = NSRange(location: original.length - 1, length: 1)
            }
            let text = original.replacingCharacters(in: range, with: replacement)
            value.text = .init(value:text,selection:NSRange(location:range.location+replacement.utf16.count,length:0),selectedText:"")
            if value.postCaretLag, let previous = value.pendingReadback {
                value.pendingReadback = .init(value:text, selection:previous.selection, selectedText:previous.selectedText)
            }
            if value.revokeAfterPost {value.authorized=false}
            if value.mutateAfterPost {value.text = .init(value:"外部の編集",selection:NSRange(location:5,length:0),selectedText:"")}
            return true
        }
    }
}
private final class LastMomentFocusProbe:FocusProbe {
    let process=Mutex(Int32(1))
    func read(process:Int32) async -> FocusTarget {.init(id:.init(process:1,element:1),capability:.editable)}
    func replace(_ change:LocalizedTextReplacement,target:TargetID,authorize:@escaping @Sendable () async -> Bool,
                 emit:@escaping @Sendable () async -> Bool) async -> LocalizedReplacementOutcome {
        guard await authorize() else {return .stopped(issued:false)}
        // AXの照合が成功した直後、MainActorへ発行を返す前に前面アプリが変わる。
        process.withLock {$0=2}
        return await emit() ? .applied:.stopped(issued:false)
    }
}

@MainActor private final class RangePoster: TextEventPoster {
    let access: RangeAccess
    let board: NSPasteboard
    var calls: [TextStroke] = []
    init(access: RangeAccess, board: NSPasteboard) { self.access = access; self.board = board }
    var targets: [Int32?] = []
    var rejectPost = false
    func post(_ stroke: TextStroke, to target: Int32?) -> Bool {
        targets.append(target)
        calls.append(stroke)
        guard !rejectPost else { return false }
        switch stroke {
        case .unicode(let text): return access.post(text)
        case .paste: return board.string(forType: .string).map(access.post) ?? false
        case .backspace:
            access.state.withLock { state in
                let text = state.text
                if text.selection.length == 0, let caret = Range(text.selection, in: text.value)?.lowerBound,
                   caret > text.value.startIndex {
                    let removed = text.value.index(before: caret)..<caret
                    state.text = .init(value: text.value, selection: NSRange(removed, in: text.value), selectedText: String(text.value[removed]))
                }
            }
            return access.post("")
        }
    }
}

struct LocalizedReplacementTests {
    enum CorrectionTarget: CaseIterable { case original, otherField, secure, otherApp }
    @MainActor @Test(arguments: CorrectionTarget.allCases)
    func observesTheSameAXFieldAfterAnUnchangedFinal(_ target: CorrectionTarget) async throws {
        final class Clock: SessionClock {
            var elapsed = Duration.zero
            func sleep(for duration: Duration) async throws { elapsed += duration }
        }
        actor Dictionary: DictionaryStore {
            func load() -> DictionarySnapshot { .init(samples: "", personal: "誤字 => 正字") }
            func save(_ text: String) {}
        }
        let access = RangeAccess(text: "前🙂後", caret: 3)
        var process: Int32 = 1
        let focus = AXFocusService(probe: NativeFocusProbe(access: access), process: { process }, clock: MonotonicSessionClock())
        let board = NSPasteboard.withUniqueName()
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, clock: MonotonicSessionClock(), pasteboard: board)
        let input = LiveInputSession(focus: focus, dictionary: Dictionary(), sink: sink, clock: Clock())
        input.defersPublicationUntilStop = { true }
        var changes: [String] = []
        input.onCorrection = { _, before, after in changes += [before, after] }
        var state = SessionState()
        let id = SessionID(), segment = SegmentID()
        _ = state.handle(.toggle(id)); input.update(state)
        let epoch = try await input.prepare(session: id)
        _ = state.handle(.prepared(id, epoch)); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: "誤字", isFinal: false))
        await input.drain()
        _ = state.handle(.toggle(SessionID())); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: "誤字", isFinal: true))
        try await input.publishFinalText()
        await input.drain()
        _ = state.handle(.finalized(id)); input.update(state)
        let (stopped, finish) = AsyncStream<Void>.makeStream()
        let previous = focus.onChange
        focus.onChange = { snapshot in
            previous?(snapshot)
            if snapshot.invalidation != nil { finish.finish() }
        }
        await input.close()
        input.manualEdit()
        access.state.withLock {
            $0.text = .init(value: "前🙂政治後", selection: NSRange(location: 5, length: 0), selectedText: "")
            if target == .otherField { $0.focused = 2 }
            if target == .secure { $0.capability = .protected }
        }
        if target == .otherApp { process = 2 }
        for await _ in stopped {}
        #expect(changes == (target == .original ? ["正字", "政治"] : []))
        #expect(poster.calls == [.unicode("正字")])
        #expect(access.state.withLock { $0.selections.isEmpty && $0.text.value == "前🙂政治後" })
    }

    @Test func rexRecognizesVisibleAgentPrompts() {
        let codex = "\n\n  GPT-6.3-Astra medium fast · forblaze · main · Ready · Context 0% used · weekly 99% left\n ⚠ 3 warnings · f2 to view"
        let claude = "\n────────────\n  Opus 5.5 │ 5h          0% │ 7d          0%\n  ⏵⏵ auto mode on (shift+tab to cycle)"
        #expect(RexPrompt.parse("› Ask Codex to do anything" + codex)?.text == "")
        #expect(RexPrompt.parse("❯\u{a0}Try \"write a test for spec_loop_test.go\"" + claude)?.text == "")
        let draft = RexPrompt(agent: .claude, text: "音声入力の確定文")
        #expect(draft.matches(RexPrompt.parse("❯\u{a0}音声入力の確定文" + claude)))
        #expect(!draft.matches(RexPrompt.parse("❯\u{a0}手入力" + claude)))
        #expect(!draft.matches(RexPrompt.parse("› 音声入力の確定文" + codex)))
        #expect(RexPrompt.parse("› 入力テストの確定文" + codex)?.text == "入力テストの確定文")
        #expect(RexPrompt.parse("› 入力テストの確定文" + codex + "\n❯ ") == nil)
        #expect(RexPrompt.parse("❯ git status\n  main") == nil)
    }

    @MainActor @Test(arguments: ["› ", "❯\u{a0}"])
    func rexPreviewsAndCorrectsWithoutSelecting(marker: String) async throws {
        let before = marker, after = marker == "› " ? "\n  gpt-5.5 high · ~/work" : "\n──────────────\n  ? for shortcuts"
        let access = RangeAccess(text: before + after, caret: before.utf16.count)
        access.state.withLock { $0.settable = false }
        let clock = MonotonicSessionClock()
        let focus = AXFocusService(probe: NativeFocusProbe(access: access), process: { 1 }, clock: clock)
        let board = NSPasteboard.withUniqueName()
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, clock: clock, pasteboard: board)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = LiveInputSession(focus: focus, dictionary: FileDictionaryStore(directory: directory), sink: sink, clock: clock)
        input.defersPublicationUntilStop = { true }
        input.rexPreviewEnabled = { true }
        let id = SessionID(), segment = SegmentID()
        var state = SessionState()
        _ = state.handle(.toggle(id)); input.update(state)
        let epoch = try await input.prepare(session: id)
        _ = state.handle(.prepared(id, epoch)); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: "途中結果", isFinal: false))
        await input.drain()
        try #require(input.previewsInField)
        #expect(poster.calls == [.unicode("途中結果")])
        _ = state.handle(.toggle(SessionID())); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 2), text: "途中確定", isFinal: true))
        try await input.publishFinalText()
        await input.drain()
        #expect(poster.calls == [.unicode("途中結果"), .backspace, .backspace, .unicode("確定")])
        #expect(access.state.withLock { $0.text.value == before + "途中確定" + after })
        #expect(access.state.withLock { $0.selections.isEmpty })
        await input.close()
    }

    @MainActor @Test(arguments: [false, true])
    func coherePreviewsOnlyWithVerifiedRangeAndCommitsOnce(selectable: Bool) async throws {
        let before = "前の文🙂", after = "後ろの文"
        let access = RangeAccess(text: before + after, caret: before.utf16.count)
        access.state.withLock { $0.settable = selectable }
        let clock = MonotonicSessionClock()
        let focus = AXFocusService(probe: NativeFocusProbe(access: access), process: { 1 }, clock: clock)
        let board = NSPasteboard.withUniqueName()
        _ = board.setString("元のコピー", forType: .string)
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, clock: clock, pasteboard: board)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = LiveInputSession(focus: focus, dictionary: FileDictionaryStore(directory: directory), sink: sink, clock: clock)
        input.defersPublicationUntilStop = { true }
        let id = SessionID(), segment = SegmentID()
        var state = SessionState()
        _ = state.handle(.toggle(id)); input.update(state)
        let epoch = try await input.prepare(session: id)
        _ = state.handle(.prepared(id, epoch)); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: "途中結果", isFinal: false))
        await input.drain()
        #expect(poster.calls == (selectable ? [.unicode("途中結果")] : []))
        #expect(access.state.withLock { $0.text.value } == before + (selectable ? "途中結果" : "") + after)
        poster.calls.removeAll()

        _ = state.handle(.toggle(SessionID())); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: "停止直後の途中結果", isFinal: false))
        let final = "停止後に読み直した、録音全体の確定文です。"
        input.receive(.init(session: id, segment: segment, range: .init(0, 2), text: final, isFinal: true))
        try await input.publishFinalText()
        await input.drain()
        #expect(poster.calls == [.paste(1)])
        #expect(access.state.withLock { $0.text.value == before + final + after })
        #expect(access.state.withLock { $0.selections } == (selectable ? [.init(location: before.utf16.count, length: 4)] : []))
        #expect(board.string(forType: .string) == "元のコピー")
        await input.close()
    }

    enum ClipboardCase: CaseIterable {
        case unavailable, copiedAgain, revoked, appChanged, fieldChanged, caretMoved, postFailed, readbackTimeout, pasteOnly, short
    }
    @MainActor @Test(arguments: ClipboardCase.allCases)
    func missingClipboardTextOnlyAllowsOneVerifiedUnicodeEdit(_ scenario: ClipboardCase) async throws {
        final class MissingText: NSObject, NSPasteboardItemDataProvider {
            var onRequest: (NSPasteboard?) -> Void = { _ in }
            func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                onRequest(board)
            }
        }
        let before = "前🙂", after = "後", draft = scenario == .pasteOnly ? "" : "途中結果"
        let final = scenario == .short ? "短い確定文" : "停止後に一度だけ入力する長い確定文です。🇯🇵"
        let access = RangeAccess(text: before + draft + after, caret: (before + draft).utf16.count)
        if scenario == .readbackTimeout { access.state.withLock { $0.postDelay = 100 } }
        var process: Int32 = 1
        let focus = AXFocusService(probe: NativeFocusProbe(access: access, waitForEdit: {}), process: { process }, clock: MonotonicSessionClock())
        let snapshot = await focus.prepare()
        let context = InjectionContext(session: SessionID(), epoch: snapshot.epoch, target: try #require(snapshot.target.id), finalTextOnly: scenario == .pasteOnly)
        let board = NSPasteboard.withUniqueName(), provider = MissingText(), item = NSPasteboardItem()
        defer { withExtendedLifetime(provider) { board.releaseGlobally() } }
        provider.onRequest = { board in
            if scenario == .short { Issue.record("短い置換でコピー元にデータを要求した") }
            if scenario == .appChanged { process = 2 }
            if scenario == .fieldChanged { access.state.withLock { $0.focused = 2 } }
            if scenario == .caretMoved {
                access.state.withLock { $0.text = .init(value: $0.text.value, selection: .init(location: 0, length: 0), selectedText: "") }
            }
            if scenario == .revoked { access.state.withLock { $0.authorized = false } }
            if scenario == .copiedAgain {
                board?.clearContents()
                board?.setString("新しいコピー", forType: .string)
            }
        }
        item.setDataProvider(provider, forTypes: [.string])
        item.setData(Data([1,2,3]), forType: .png)
        try #require(board.writeObjects([item]))
        let original = board.changeCount
        let poster = RangePoster(access: access, board: board)
        poster.rejectPost = scenario == .postFailed
        let sink = CGEventTextSink(focus: focus, poster: poster, pasteboard: board)
        let change = LocalizedTextReplacement(expectedTail: draft, replacement: final, preservedSuffix: "", dictationBounds: .init(before: before, after: after))
        let edit = TextEdit(deleteCount: draft.count, insertion: final, localized: scenario == .pasteOnly ? nil : change)
        let result = await sink.send(edit, context: context, permit: { access.state.withLock { $0.authorized } })
        let completed = scenario == .unavailable || scenario == .short
        let issued = completed || scenario == .readbackTimeout
        let attempted = issued || scenario == .postFailed
        #expect(result.inserted == (issued ? final : ""))
        #expect(result.completed == completed)
        #expect(poster.calls == (attempted ? [.unicode(final)] : []))
        #expect(poster.targets == (attempted ? [1] : []))
        #expect(access.state.withLock { $0.text.value } == before + (issued ? final : draft) + after)
        if scenario == .copiedAgain {
            #expect(board.string(forType: .string) == "新しいコピー")
        } else {
            #expect(board.changeCount == original)
            #expect(board.data(forType: .png) == Data([1,2,3]))
        }
        await focus.stop()
    }

    enum InlineChange: CaseIterable { case append, correction, movedCaret, manualEdit, sent, selectionLost, same, delayed, caretLag, sentSame }

    @MainActor @Test(arguments: InlineChange.allCases)
    func cohereChecksTheWholeDraftEvenForAppends(change: InlineChange) async throws {
        let access = RangeAccess(text: "", caret: 0)
        let clock = MonotonicSessionClock()
        let focus = AXFocusService(probe: NativeFocusProbe(access: access, waitForEdit: {}), process: { 1 }, clock: clock)
        let board = NSPasteboard.withUniqueName(), directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, clock: clock, pasteboard: board)
        let input = LiveInputSession(focus: focus, dictionary: FileDictionaryStore(directory: directory), sink: sink, clock: clock)
        input.defersPublicationUntilStop = { true }
        var state = SessionState()
        let id = SessionID(), segment = SegmentID()
        _ = state.handle(.toggle(id)); input.update(state)
        let epoch = try await input.prepare(session: id)
        _ = state.handle(.prepared(id, epoch)); input.update(state)
        func receive(_ text: String, final: Bool = false) {
            input.receive(.init(session: id, segment: segment, range: .init(0, 2), text: text, isFinal: final))
        }
        var failed = false
        input.onFailure = { _, _ in failed = true }
        let draft = "明日🙂会議"
        receive("明日🙂"); await input.drain()
        receive(draft); await input.drain()
        #expect(poster.calls == [.unicode("明日🙂"), .unicode("会議")])
        #expect(access.state.withLock { $0.selections.isEmpty && $0.text.value == draft })
        poster.calls.removeAll()
        let final = change == .correction ? "明日🙂お休み" : (change == .same || change == .sentSame) ? draft : draft + "です。"
        access.state.withLock { value in
            switch change {
            case .movedCaret: value.text = .init(value: draft, selection: .init(location: 0, length: 0), selectedText: "")
            case .manualEdit: value.text = .init(value: "今日🙂会議", selection: value.text.selection, selectedText: "")
            case .sent, .sentSame: value.text = .init(value: "", selection: .init(location: 0, length: 0), selectedText: "")
            case .selectionLost: value.settable = false
            case .delayed: value.postDelay = 9
            case .caretLag: value.postDelay = 4; value.postCaretLag = true
            default: break
            }
        }
        let previous = access.state.withLock { $0.text }
        _ = state.handle(.toggle(SessionID())); input.update(state)
        receive(final, final: true)
        try await input.publishFinalText()
        await input.drain()
        switch change {
        case .append, .delayed, .caretLag, .correction, .same:
            #expect(!failed)
            #expect(access.state.withLock { $0.text.value } == final)
            #expect(poster.calls == (change == .same ? [] : [.unicode(change == .correction ? "お休み" : "です。")]))
        default:
            #expect(failed)
            #expect(poster.calls.isEmpty)
            #expect(access.state.withLock { $0.text.matches(previous) && $0.selections.isEmpty })
        }
        await input.close()
    }

    @MainActor @Test(arguments: [false, true])
    func selectedTextIsKeptUntilFinalAndCheckedAgain(changed: Bool) async throws {
        let access = RangeAccess(text: "前元の文後", caret: 1)
        access.state.withLock { $0.text = .init(value: $0.text.value, selection: .init(location: 1, length: 3), selectedText: "元の文") }
        let clock = MonotonicSessionClock()
        let focus = AXFocusService(probe: NativeFocusProbe(access: access, waitForEdit: {}), process: { 1 }, clock: clock)
        let board = NSPasteboard.withUniqueName(), directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, clock: clock, pasteboard: board)
        let input = LiveInputSession(focus: focus, dictionary: FileDictionaryStore(directory: directory), sink: sink, clock: clock)
        input.defersPublicationUntilStop = { true }
        let id = SessionID(), segment = SegmentID()
        var state = SessionState()
        _ = state.handle(.toggle(id)); input.update(state)
        let epoch = try await input.prepare(session: id)
        _ = state.handle(.prepared(id, epoch)); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 1), text: "途中", isFinal: false))
        await input.drain()
        #expect(poster.calls.isEmpty)
        if changed {
            access.state.withLock { $0.text = .init(value: "前手修正後", selection: $0.text.selection, selectedText: "手修正") }
        }
        _ = state.handle(.toggle(SessionID())); input.update(state)
        input.receive(.init(session: id, segment: segment, range: .init(0, 2), text: "確定", isFinal: true))
        try await input.publishFinalText()
        await input.drain()
        #expect(poster.calls.count == (changed ? 0 : 1))
        #expect(access.state.withLock { $0.text.value } == (changed ? "前手修正後" : "前確定後"))
        await input.close()
    }

    @MainActor @Test(arguments: [false, true])
    func emptyParagraphCanLoseItsPlaceholderWithoutLosingTheDraft(placeholder: Bool) async throws {
        let access = RangeAccess(text: "\n", caret: 0)
        access.state.withLock { $0.consumesEmptyLine = placeholder }
        let clock = MonotonicSessionClock()
        let focus = AXFocusService(probe: NativeFocusProbe(access: access, waitForEdit: {}), process: { 1 }, clock: clock)
        let snapshot = await focus.prepare()
        let context = InjectionContext(session: SessionID(), epoch: snapshot.epoch, target: try #require(snapshot.target.id))
        let board = NSPasteboard.withUniqueName()
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, clock: clock, pasteboard: board)
        let bounds = try #require(await focus.dictationBounds(in: context))
        let queue = InjectionQueue(sink: sink, clock: clock, context: context, allows: { true }, dictationBounds: bounds)
        var failed = false
        queue.onFailure = { _ in failed = true }
        for text in ["途中", "途中結果", "確定した文章"] {
            queue.enqueue(EditableTextSnapshot(text: text, closesEditing: text == "確定した文章"))
            await queue.drain()
            #expect(access.state.withLock { $0.text.value } == text + (placeholder ? "" : "\n"))
        }
        #expect(!failed && queue.editablePlanner.closed)
        #expect(poster.targets == [1,1,1])
        #expect(poster.calls == [.unicode("途中"), .unicode("結果"), .unicode("確定した文章")])
        await focus.stop()
    }

    @MainActor @Test(arguments: [0, 1], [1, 2, 4])
    func finalBlankLineKeepsAllRealBreaks(caretOffset: Int, breaks: Int) async throws {
        let prefix = "既存の文🙂\n次の行。" + String(repeating: "\n", count: breaks)
        let access = RangeAccess(text: prefix + "\n", caret: prefix.utf16.count + caretOffset)
        access.state.withLock { $0.consumesEmptyLine = true }
        let clock = MonotonicSessionClock()
        let focus = AXFocusService(probe: NativeFocusProbe(access: access, waitForEdit: {}), process: { 1 }, clock: clock)
        let snapshot = await focus.prepare()
        let context = InjectionContext(session: SessionID(), epoch: snapshot.epoch, target: try #require(snapshot.target.id))
        let board = NSPasteboard.withUniqueName()
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, clock: clock, pasteboard: board)
        let bounds = try #require(await focus.dictationBounds(in: context))
        let queue = InjectionQueue(sink: sink, clock: clock, context: context, allows: { true }, dictationBounds: bounds)
        var failures: [SessionFailure] = []
        queue.onFailure = { failures.append($0) }
        for text in ["後", "あと", "あとで確定。"] {
            queue.enqueue(EditableTextSnapshot(text: text, closesEditing: text == "あとで確定。"))
            await queue.drain()
            let actual = access.state.withLock { $0.text }
            #expect(actual.value == prefix + text)
            #expect(actual.selection == NSRange(location: (prefix + text).utf16.count, length: 0))
        }
        #expect(failures.isEmpty && queue.editablePlanner.closed)
        #expect(poster.calls == [.unicode("後"), .unicode("あと"), .unicode("で確定。")])
        await focus.stop()
    }

    @MainActor @Test(arguments: [false, true], [false, true])
    func finalRevisionReplacesOnlyTheDictatedOccurrence(movedCaret: Bool, punctuation: Bool) async throws {
        let preview = "録音の途中に表示された仮の文章です。"
        let final = "停止後に認識した、内容の違う長い確定文です。"
        let before = String(repeating: "既存の段落🙂", count: 80) + preview
        let after = "後ろにある元の文章"
        let access = RangeAccess(text: before + after, caret: before.utf16.count)
        let focus = AXFocusService(probe: NativeFocusProbe(access: access, waitForEdit: {}), process: { 1 }, clock: MonotonicSessionClock())
        let snapshot = await focus.prepare()
        let context = InjectionContext(session: SessionID(), epoch: snapshot.epoch, target: try #require(snapshot.target.id))
        let board = NSPasteboard.withUniqueName()
        _ = board.setString("元のコピー", forType: .string)
        let poster = RangePoster(access: access, board: board)
        let sink = CGEventTextSink(focus: focus, poster: poster, pasteboard: board)
        let queue = InjectionQueue(sink: sink, clock: MonotonicSessionClock(), context: context, allows: { true })
        let id = SegmentID()
        let committed = "前の発話🇯🇵"
        if punctuation {
            queue.enqueue(EditableTextSnapshot(text: committed, isRecognitionFinal: true))
            await queue.drain()
            #expect(queue.discardIssuedPrefix(committed))
            queue.enqueue(EditableTextSnapshot(text: preview))
        } else {
            queue.enqueue(SegmentText(id: SegmentID(), range: .init(0,1), text: committed, isFinal: true))
            await queue.drain()
            queue.enqueue(SegmentText(id: id, range: .init(1,2), text: preview, isFinal: false))
        }
        await queue.drain()
        poster.calls.removeAll()
        if movedCaret {
            access.state.withLock {
                $0.text = .init(value: $0.text.value, selection: NSRange(location: before.utf16.count, length: 0), selectedText: "")
            }
        }
        if punctuation {
            queue.enqueue(EditableTextSnapshot(text: final, isRecognitionFinal: true))
        } else {
            queue.enqueue(SegmentText(id: id, range: .init(1,2), text: final, isFinal: true))
        }
        await queue.drain()
        #expect(poster.calls == (movedCaret ? [] : [.paste(context.target.process)]))
        #expect(access.state.withLock { $0.text.value } == before + committed + (movedCaret ? preview : final) + after)
        #expect(board.string(forType: .string) == "元のコピー")
        await focus.stop()
    }

    @MainActor @Test(arguments:[true,false])
    func temporaryAXFailureAfterSelectingStillPublishesTheReplacementOnce(missingText:Bool) async throws {
        let (access,change)=fixture()
        access.state.withLock {$0.interruptSelectionWithMissingText=missingText}
        let focus=AXFocusService(probe:NativeFocusProbe(access:access),process:{1},clock:MonotonicSessionClock())
        let initial=await focus.prepare()
        let context=InjectionContext(session:SessionID(),epoch:initial.epoch,target:try #require(initial.target.id))
        let result=await focus.replaceReporting(change,context:context,permit:{true},emit:{access.post(change.replacement)})
        #expect(result.outcome == .applied)
        #expect(access.state.withLock {$0.posts==1 && $0.selections.count==2})
        await focus.stop()
    }

    @Test func reportsTheStageAndWaitCountWithoutTreatingSelectionAsPublication() async throws {
        for restoring in [false,true] {
            let (access,change)=fixture()
            access.state.withLock {if restoring {$0.restorationReadbackDelay=100} else {$0.selectionReadbackDelay=100}}
            let probe=NativeFocusProbe(access:access,waitForEdit:{})
            let target=try #require(await probe.read(process:1).id)
            let report=await probe.replaceReporting(change,target:target,authorize:{true},emit:{access.post(change.replacement)})
            #expect(report.outcome == .stopped(issued:restoring))
            #expect(report.diagnostic.stage == (restoring ? .restorationReadback:.selectionReadback))
            #expect(report.diagnostic.reason == .timeout && report.diagnostic.waits==5)
            #expect(report.diagnostic.issued==restoring)
        }
    }
    @Test(arguments: [
        ("別の前置き仮の文後ろ", nil as Int?, "dictationPrefixMismatch"),
        ("前置き仮の文別の末尾", nil, "dictationSuffixMismatch"),
        ("短い", nil, "dictationBoundsOverlap"),
        ("前置き🙂仮の文後ろ", 100, "dictationSelectionInvalid"),
    ])
    func dictationRangeFailureReportsRejectedCondition(text: String, caret: Int?, reason: String) async throws {
        let access = RangeAccess(text: text, caret: caret ?? text.utf16.count)
        let probe = NativeFocusProbe(access: access, waitForEdit: {})
        let target = try #require(await probe.read(process: 1).id)
        let change = LocalizedTextReplacement(expectedTail: "仮の文", replacement: "確定文", preservedSuffix: "",
                                              dictationBounds: .init(before: "前置き", after: "後ろ"))
        let report = await probe.replaceReporting(change, target: target, authorize: { true }, emit: { access.post("確定文") })
        #expect(report.outcome == .stopped(issued: false))
        #expect(report.diagnostic.stage == .validation && report.diagnostic.waits == 5)
        #expect(String(describing: report.diagnostic.reason) == reason)
        #expect(access.state.withLock { $0.selections.isEmpty && $0.posts == 0 })
    }

    private let suffix=String(repeating:"残す文章",count:22)
    private func fixture()->(RangeAccess,LocalizedTextReplacement) {
        let text="既存の文章：前半、"+suffix+"元からある後ろの文"
        return (RangeAccess(text:text,caret:("既存の文章：前半、"+suffix).utf16.count),
                .init(expectedTail:"、"+suffix,replacement:"。",preservedSuffix:suffix))
    }
    private func run(_ access:RangeAccess,_ change:LocalizedTextReplacement,emit:Bool=true) async throws -> LocalizedReplacementOutcome {
        let probe=NativeFocusProbe(access:access,waitForAccessibility:{},waitForEdit:{})
        let target=try #require(await probe.read(process:1).id)
        return await probe.replace(change,target:target,authorize:{access.state.withLock {$0.authorized}},emit:{emit ? access.post(change.replacement):true})
    }
    @Test(arguments: [false, true])
    func reportsAnEmptyFieldBeforeOrAfterIssuingTheReplacement(afterIssue: Bool) async throws {
        let (access, change) = fixture()
        @Sendable func clearField() {
            access.state.withLock { $0.text = .init(value: "", selection: .init(location: 0, length: 0), selectedText: "") }
        }
        if !afterIssue { clearField() }
        let probe = NativeFocusProbe(access: access, waitForEdit: {})
        let target = try #require(await probe.read(process: 1).id)
        let report = await probe.replaceReporting(change, target: target, authorize: { true }, emit: {
            clearField()
            return true
        })
        #expect(report.outcome == .stopped(issued: afterIssue))
        #expect(report.diagnostic.reason == .fieldCleared)
    }

    @Test func changesOnlyTheMiddleAndRestoresTheOriginalInputPosition() async throws {
        let (access,change)=fixture()
        #expect(try await run(access,change) == .applied)
        let result=access.state.withLock {$0}
        #expect(result.text.value=="既存の文章：前半。"+suffix+"元からある後ろの文")
        #expect(result.text.selection==NSRange(location:("既存の文章：前半。"+suffix).utf16.count,length:0))
        #expect(result.posts==1 && result.selections.count==2 && result.selections.first?.length==1)
        #expect(result.capabilityReads>=6 && result.capabilityReads<15)
    }
    @Test func unsupportedFieldsDoNotChangeSelectionOrPostAnything() async throws {
        for unreadable in [false,true] {
            let (access,change)=fixture()
            access.state.withLock {if unreadable {$0.readable=false} else {$0.settable=false}}
            #expect(try await run(access,change) == .unavailable)
            #expect(access.state.withLock {$0.posts==0 && $0.selections.isEmpty})
        }
    }
    @Test func changedTextOrSelectionRejectsTheEditInsteadOfFallingBack() async throws {
        for selection in [false,true] {
            let (access,change)=fixture()
            access.state.withLock {$0.text = selection ? .init(value:$0.text.value,selection:NSRange(location:0,length:1),selectedText:"既"):.init(value:"違う文",selection:NSRange(location:3,length:0),selectedText:"")}
            #expect(try await run(access,change) == .stopped(issued:false))
            #expect(access.state.withLock {$0.posts==0 && $0.selections.isEmpty})
        }
    }
    @Test func cancellationTargetChangeAndWrongSelectionNeverPostOrRestore() async throws {
        for mode in 0..<4 {
            let (access,change)=fixture()
            access.state.withLock {
                $0.revokeAfterSelection=mode==0;$0.changeFocusAfterSelection=mode==1
                $0.wrongSelection=mode==2;$0.selectionWorks=mode != 3
            }
            #expect(try await run(access,change) == .stopped(issued:false))
            #expect(access.state.withLock {$0.posts==0 && $0.selections.count==1})
        }
    }
    @Test func cancellationOrExternalEditingAfterPublicationNeverMovesTheCaret() async throws {
        for cancel in [false,true] {
            let (access,change)=fixture()
            access.state.withLock {$0.revokeAfterPost=cancel;$0.mutateAfterPost = !cancel}
            #expect(try await run(access,change) == .stopped(issued:true))
            #expect(access.state.withLock {$0.posts==1 && $0.selections.count==1})
        }
    }
    @Test func unacknowledgedKeyEventStopsAfterBoundedReadbackWithoutRetyping() async throws {
        let (access,change)=fixture()
        #expect(try await run(access,change,emit:false) == .stopped(issued:true))
        #expect(access.state.withLock {$0.posts==0 && $0.selections.count==1 && $0.capabilityReads<15})
    }
    @Test func precedingInputMayFinishBeforeAnySelectionIsChanged() async throws {
        let (access,change)=fixture(),expected=access.state.withLock {$0.text}
        access.state.withLock {$0.text = .init(value:"既存の文章：",selection:NSRange(location:6,length:0),selectedText:"")}
        let waits=Mutex(0)
        let probe=NativeFocusProbe(access:access,waitForEdit:{
            waits.withLock {$0 += 1}
            access.state.withLock {$0.text=expected}
        })
        let target=try #require(await probe.read(process:1).id)
        let outcome=await probe.replace(change,target:target,authorize:{true},emit:{access.post(change.replacement)})
        #expect(outcome == .applied && waits.withLock {$0}==1)
        #expect(access.state.withLock {$0.posts==1 && $0.selections.count==2})
    }
    @Test func selectionReadbackMayLagBeforeTheReplacementIsIssued() async throws {
        for lag in RangeAccess.ReadbackLag.allCases {
            for delayedReads in [1,5] {
                let (access,change)=fixture(),waits=Mutex(0)
                access.state.withLock {$0.selectionReadbackDelay=delayedReads;$0.readbackLag=lag}
                let probe=NativeFocusProbe(access:access,waitForEdit:{waits.withLock {$0 += 1}})
                let target=try #require(await probe.read(process:1).id)
                let outcome=await probe.replace(change,target:target,authorize:{true},emit:{
                    #expect(access.state.withLock {$0.pendingReadbackCount==0})
                    return access.post(change.replacement)
                })
                #expect(outcome == .applied && waits.withLock {$0}==delayedReads)
                #expect(access.state.withLock {$0.posts==1 && $0.selections.count==2 && $0.text.selection.length==0})
                #expect(access.state.withLock {$0.text.value}=="既存の文章：前半。"+suffix+"元からある後ろの文")
            }
        }
    }
    @Test func restorationReadbackMayLagAfterTheReplacementIsIssued() async throws {
        for delayedReads in [1,5] {
            let (access,change)=fixture(),waits=Mutex(0),original=access.state.withLock {$0.text}
            access.state.withLock {$0.restorationReadbackDelay=delayedReads}
            let probe=NativeFocusProbe(access:access,waitForEdit:{waits.withLock {$0 += 1}})
            let target=try #require(await probe.read(process:1).id)
            let outcome=await probe.replace(change,target:target,authorize:{true},emit:{access.post(change.replacement)})
            #expect(outcome == .applied && waits.withLock {$0}==delayedReads)
            #expect(access.state.withLock {$0.posts==1 && $0.selections.count==2 && $0.text.selection==original.selection})
        }
    }
    @Test func selectionReadbackTimeoutNeverRepeatsSelectionOrTextPublication() async throws {
        for restoring in [false,true] {
            let (access,change)=fixture(),waits=Mutex(0)
            access.state.withLock {if restoring {$0.restorationReadbackDelay=100} else {$0.selectionReadbackDelay=100}}
            let probe=NativeFocusProbe(access:access,waitForEdit:{waits.withLock {$0 += 1}})
            let target=try #require(await probe.read(process:1).id)
            let outcome=await probe.replace(change,target:target,authorize:{true},emit:{access.post(change.replacement)})
            #expect(outcome == .stopped(issued:restoring) && waits.withLock {$0}==5)
            #expect(access.state.withLock {$0.posts==(restoring ? 1:0) && $0.selections.count==(restoring ? 2:1)})
        }
    }
    @Test func changedStateDuringSelectionReadbackStopsWithoutAnotherEdit() async throws {
        for restoring in [false,true] {
            for changeKind in 0..<7 {
                let (access,change)=fixture(),waits=Mutex(0)
                access.state.withLock {if restoring {$0.restorationReadbackDelay=1} else {$0.selectionReadbackDelay=1}}
                let probe=NativeFocusProbe(access:access,waitForEdit:{
                    waits.withLock {$0 += 1}
                    access.state.withLock {value in
                        switch changeKind {
                        case 0:value.authorized=false
                        case 1:value.focused=2
                        case 2:value.capability = .protected
                        case 3:value.readable=false
                        case 4:value.text = .init(value:"外部の編集",selection:NSRange(location:5,length:0),selectedText:"")
                        case 5:value.text = .init(value:value.text.value,selection:NSRange(location:0,length:1),selectedText:"既")
                        default:value.text = .init(value:value.text.value,selection:value.text.selection,selectedText:"別の選択")
                        }
                    }
                })
                let target=try #require(await probe.read(process:1).id)
                let outcome=await probe.replace(change,target:target,authorize:{access.state.withLock {$0.authorized}},emit:{access.post(change.replacement)})
                #expect(outcome == .stopped(issued:restoring) && waits.withLock {$0}==1)
                #expect(access.state.withLock {$0.posts==(restoring ? 1:0) && $0.selections.count==(restoring ? 2:1)})
            }
        }
    }
    @Test func cancellationDuringSelectionReadbackNeverResumesEditing() async throws {
        for restoring in [false,true] {
            for throwing in [false,true] {
                let (access,change)=fixture(),waits=Mutex(0)
                access.state.withLock {if restoring {$0.restorationReadbackDelay=1} else {$0.selectionReadbackDelay=1}}
                let probe=NativeFocusProbe(access:access,waitForEdit:{
                    waits.withLock {$0 += 1}
                    if throwing {throw CancellationError()}
                    withUnsafeCurrentTask {$0?.cancel()}
                })
                let target=try #require(await probe.read(process:1).id)
                let task=Task {await probe.replace(change,target:target,authorize:{true},emit:{access.post(change.replacement)})}
                let outcome=await task.value
                #expect(outcome == .stopped(issued:restoring) && waits.withLock {$0}==1)
                #expect(access.state.withLock {$0.posts==(restoring ? 1:0) && $0.selections.count==(restoring ? 2:1)})
            }
        }
    }
    @Test func changedCapabilityBeforeSelectionRejectsProtectedAndDisabledFields() async throws {
        for capability in [TargetCapability.protected,.noneditable,.unavailable] {
            let (access,change)=fixture(),probe=NativeFocusProbe(access:access,waitForEdit:{})
            let target=try #require(await probe.read(process:1).id)
            access.state.withLock {$0.capability=capability}
            let outcome=await probe.replace(change,target:target,authorize:{true},emit:{access.post(change.replacement)})
            #expect(outcome == .stopped(issued:false) && access.state.withLock {$0.posts==0 && $0.selections.isEmpty})
        }
    }
    @MainActor @Test func focusServiceConnectsEpochChecksAndTheRangeTransaction() async throws {
        let (access,change)=fixture(),probe=NativeFocusProbe(access:access,waitForEdit:{})
        let focus=AXFocusService(probe:probe,process:{1},clock:MonotonicSessionClock())
        let snapshot=await focus.read(),target=try #require(snapshot.target.id)
        let context=InjectionContext(session:SessionID(),epoch:snapshot.epoch,target:target)
        let result=await focus.replace(change,context:context,permit:{true},emit:{access.post(change.replacement)})
        #expect(result == .applied)
        focus.invalidate()
        let rejected=await focus.replace(change,context:context,permit:{true},emit:{access.post(change.replacement)})
        #expect(rejected == .stopped(issued:false) && access.state.withLock {$0.posts==1})
        await focus.stop()
    }
    @MainActor @Test func appChangeAfterAXVerificationStillRejectsTheFinalKeyEvent() async throws {
        let probe=LastMomentFocusProbe(),focus=AXFocusService(probe:probe,process:{probe.process.withLock {$0}},clock:MonotonicSessionClock())
        let snapshot=await focus.read(),target=try #require(snapshot.target.id)
        var posts=0
        let outcome=await focus.replace(fixture().1,context:.init(session:SessionID(),epoch:snapshot.epoch,target:target),permit:{true},emit:{posts += 1;return true})
        #expect(outcome == .stopped(issued:false) && posts==0)
        await focus.stop()
    }
    @Test func utf16PlanPreservesEmojiAndRejectsAnInteriorGraphemeBoundary() throws {
        let tail=String(repeating:"👨‍👩‍👧‍👦が🇯🇵",count:12),before="元の文🙂"
        for (old,new) in [("、",""),("","。"),("👨‍👩‍👧‍👦","🙂")] {
            let original=before+old+tail+"後ろ"
            let plan=try LocalizedTextPlan(change:.init(expectedTail:old+tail,replacement:new,preservedSuffix:tail),state:.init(value:original,selection:NSRange(location:(before+old+tail).utf16.count,length:0),selectedText:""))
            #expect(plan.restored.value==before+new+tail+"後ろ")
            #expect(plan.restored.selection.location==(before+new+tail).utf16.count)
        }
        let split="か\u{3099}"+tail
        #expect((try? LocalizedTextPlan(change:.init(expectedTail:"\u{3099}"+tail,replacement:"。",preservedSuffix:tail),state:.init(value:split,selection:NSRange(location:split.utf16.count,length:0),selectedText:"")))==nil)
        let maximum=String(repeating:"あ",count:LocalizedTextPlan.maximumUTF16-tail.utf16.count)+tail
        #expect((try? LocalizedTextPlan(change:.init(expectedTail:tail,replacement:"追加",preservedSuffix:tail),state:.init(value:maximum,selection:NSRange(location:maximum.utf16.count,length:0),selectedText:"")))==nil)
    }
}
