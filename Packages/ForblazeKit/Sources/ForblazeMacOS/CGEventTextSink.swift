import AppKit
import CoreGraphics
import ForblazeCore
import ForblazeApplication
enum TextStroke:Equatable {case backspace,unicode(String),paste(Int32)}
@MainActor protocol TextEventPoster:AnyObject {func post(_ stroke:TextStroke, to target:Int32?) -> Bool}
@MainActor private final class NativeTextEventPoster:TextEventPoster {
    func post(_ stroke:TextStroke, to target:Int32?) -> Bool {
        let code:CGKeyCode
        switch stroke {case .backspace:code=51;case .unicode:code=0;case .paste:code=9}
        guard let down=CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true),
              let up=CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:false) else {return false}
        for event in [down,up] {
            event.flags=[];event.setIntegerValueField(.eventSourceUserData,value:InjectionMarker.value)
            if case .unicode(let text)=stroke {
                var units=Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength:units.count,unicodeString:&units)
            }
        }
        if case .paste(let process)=stroke {
            down.flags = .maskCommand;up.flags = .maskCommand
            down.postToPid(process);up.postToPid(process)
        } else if let target {
            down.postToPid(target);up.postToPid(target)
        } else {
            down.post(tap:.cgSessionEventTap);up.post(tap:.cgSessionEventTap)
        }
        return true
    }
}
enum UnicodeChunks {
    static func split(_ text:String,maximumUTF16:Int=16) -> [String]? {
        guard maximumUTF16>0 else {return nil}
        var chunks:[String]=[],current="",units=0
        for character in text {
            let value=String(character),count=value.utf16.count
            guard count<=maximumUTF16 else {return nil}
            if units+count>maximumUTF16 {chunks.append(current);current="";units=0}
            current += value;units += count
        }
        if !current.isEmpty {chunks.append(current)}
        return chunks
    }
}
@MainActor public final class CGEventTextSink:TextSink {
    private let focus:any FocusService
    private let poster:any TextEventPoster
    private let clock:any SessionClock
    private let pasteboard:NSPasteboard
    private var costContext:InjectionContext?
    private var costs=LocalizedEditCosts()
    private var insertionStartUTF16: Int?
    public convenience init(focus:any FocusService,clock:any SessionClock=MonotonicSessionClock()) {
        self.init(focus:focus,poster:NativeTextEventPoster(),clock:clock)
    }
    init(focus:any FocusService,poster:any TextEventPoster,clock:any SessionClock=MonotonicSessionClock(),pasteboard:NSPasteboard = .general) {
        self.focus=focus;self.poster=poster;self.clock=clock;self.pasteboard=pasteboard
    }
    public func send(_ edit:TextEdit,context:InjectionContext,permit:@escaping @MainActor ()->Bool) async -> TextAcknowledgment {
        let axFocus=focus as? AXFocusService
        let firstEdit = costContext?.session != context.session || costContext?.epoch != context.epoch || costContext?.target != context.target
        if firstEdit {
            costContext=context;costs=LocalizedEditCosts()
            insertionStartUTF16 = nil
        }
        guard edit.deleteCount>=0 else {return .init(deleted:0,inserted:"",completed:false)}
        var deleted=0,inserted=""
        var timing=TextIssueTiming()
        var localizedDiagnostic:LocalizedEditDiagnostic?
        func acknowledgment(_ completed:Bool)->TextAcknowledgment {.init(deleted:deleted,inserted:inserted,completed:completed,timing:timing,localizedDiagnostic:localizedDiagnostic)}
        func ready() async -> TargetCapability? {
            guard permit(),!Task.isCancelled else {return nil}
            let start=clock.elapsed
            let target=await focus.read()
            timing.focus += clock.elapsed-start
            guard permit(),!Task.isCancelled,target.epoch==context.epoch,target.target.id==context.target,target.target.permitsInput else {return nil}
            return target.target.capability
        }
        func current() -> Bool {
            permit() && !Task.isCancelled && axFocus?.isCurrent(context) != false
        }
        func post(_ stroke:TextStroke)->Bool {
            guard current() else {return false}
            let target = context.rexPrompt == nil && edit.localized?.dictationBounds == nil ? nil : context.target.process
            let start=clock.elapsed,result=poster.post(stroke, to: target)
            timing.eventPost += clock.elapsed-start;return result
        }
        func yield() async {
            let start=clock.elapsed;await Task.yield();timing.cooperativeYield += clock.elapsed-start
        }
        if context.finalTextOnly {
            // 範囲を照合できない入力欄には確定文を一度だけ貼り付ける。
            guard edit.deleteCount==0 else {return acknowledgment(false)}
            guard !edit.insertion.isEmpty else {return acknowledgment(true)}
            guard current() else { return acknowledgment(false) }
            let snapshot = clipboardSnapshot()
            guard await ready() != nil, case .staged(let restore) = stageForPaste(edit.insertion, snapshot: snapshot) else {
                return acknowledgment(false)
            }
            defer { restore() }
            guard post(.paste(context.target.process)) else { return acknowledgment(false) }
            inserted = edit.insertion
            try? await clock.sleep(for: .milliseconds(150))
            return acknowledgment(true)
        }
        if let prompt = context.rexPrompt {
            guard edit.deleteCount <= prompt.text.count, !edit.insertion.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
            }), await ready() == .editable, prompt.matches(await focus.rexPrompt(in: context)) else {
                return acknowledgment(false)
            }
        }
        var candidate = context.rexPrompt == nil ? edit.localized : nil
        if let revision = context.finalRevision, let start = insertionStartUTF16 {
            candidate = .init(expectedTail: revision.expectedTail,
                              replacement: edit.localized?.replacement ?? edit.insertion,
                              preservedSuffix: edit.localized?.preservedSuffix ?? "",
                              expectedCaretUTF16: start + revision.caretOffsetUTF16)
        } else if let change = candidate, change.dictationBounds == nil, !costs.shouldAttempt(change) {
            localizedDiagnostic = .init(stage:.validation,reason:costs.hasEvidence ? .unfavorableCost:.unmeasuredCost,fallbackAllowed:true,attempted:false)
            candidate = nil
        }
        if let change = candidate, change.expectedTail.count == edit.deleteCount,
           (change.replacement+change.preservedSuffix).utf16.elementsEqual(edit.insertion.utf16),
           let replacer=focus as? any LocalizedTextReplacing {
            let start=clock.elapsed
            // コピー元の応答待ちに入力欄や選択範囲が変わり得るため、読み出しはAX照合の前に済ませる。
            guard current() else { return acknowledgment(false) }
            let snapshot = change.replacement.utf16.count > 16 ? clipboardSnapshot() : nil
            var restoreClipboard: (() -> Void)?
            let report=await replacer.replaceReporting(change,context:context,permit:permit,emit:{
                guard permit(), !Task.isCancelled, edit.deleteCount > 0 || !edit.insertion.isEmpty else { return false }
                if let snapshot {
                    switch self.stageForPaste(change.replacement, snapshot: snapshot) {
                    case .staged(let restore):
                        restoreClipboard = restore
                        return post(.paste(context.target.process))
                    case .cannotSave:
                        // 退避できないコピーは触らず、AXで照合した音声入力範囲にだけ全文を一度送る。
                        guard axFocus != nil, change.dictationBounds != nil else { return false }
                        return post(.unicode(change.replacement))
                    case .failed: return false
                    }
                }
                return post(change.replacement.isEmpty ? .backspace : .unicode(change.replacement))
            })
            // 本文の読み戻しに成功すれば、入力先は貼り付け内容を取得済み。
            if restoreClipboard != nil, report.outcome == .stopped(issued: true) {
                try? await clock.sleep(for: .milliseconds(150))
            }
            restoreClipboard?()
            localizedDiagnostic=report.diagnostic
            if report.outcome == .applied, change.expectedCaretUTF16 == nil {costs.recordLocalized(milliseconds:milliseconds(clock.elapsed-start))}
            timing.rangeEdit += max(.zero,clock.elapsed-start-timing.eventPost)
            switch report.outcome {
            case .unavailable:break
            case .applied,.stopped(issued:true):
                return .init(deleted:edit.deleteCount,inserted:edit.insertion,completed:report.outcome == .applied,timing:timing,preservedSuffixCount:change.preservedSuffix.count,localizedDiagnostic:localizedDiagnostic,boundaryChange:report.boundaryChange)
            case .stopped(issued:false):return acknowledgment(false)
            }
        }
        guard edit.localized?.dictationBounds == nil else { return acknowledgment(false) }
        guard let chunks=UnicodeChunks.split(edit.insertion) else {return acknowledgment(false)}
        let ordinaryStart=clock.elapsed
        let recoveringFocus=edit.deleteCount+chunks.count>1 ? axFocus:nil
        guard permit(), !Task.isCancelled else { return acknowledgment(false) }
        let snapshotFocus = firstEdit ? axFocus : recoveringFocus
        let original = await snapshotFocus?.captureTextState(context: context)
        if firstEdit { insertionStartUTF16 = original?.selection.location }
        recoveringFocus?.ordinaryEditProgress={
            guard deleted>0 || !inserted.isEmpty else {return nil}
            return OrdinaryEditProgress(original:original,deleted:deleted,inserted:inserted)
        }
        defer {recoveringFocus?.ordinaryEditProgress=nil}
        for _ in 0..<edit.deleteCount {
            guard await ready() == .editable,post(.backspace) else {return acknowledgment(false)}
            deleted += 1;await yield()
        }
        for chunk in chunks {
            guard await ready() == .editable,post(.unicode(chunk)) else {return acknowledgment(false)}
            inserted += chunk;await yield()
        }
        if let prompt = context.rexPrompt {
            let expected = RexPrompt(agent: prompt.agent, text: String(prompt.text.dropLast(deleted)) + inserted)
            // ターミナルの再描画を待つ。照合できなくてもキーの再送はしない。
            for attempt in 0...15 {
                guard permit(), !Task.isCancelled, await ready() == .editable else { return acknowledgment(false) }
                if expected.matches(await focus.rexPrompt(in: context)) { return acknowledgment(true) }
                guard attempt < 15 else { return acknowledgment(false) }
                try? await clock.sleep(for: .milliseconds(20))
            }
        }
        costs.recordOrdinary(milliseconds:milliseconds(clock.elapsed-ordinaryStart),strokes:edit.deleteCount+chunks.count)
        return acknowledgment(true)
    }
    private struct ClipboardSnapshot {
        let changeCount: Int
        let items: [NSPasteboardItem]?
    }
    private func clipboardSnapshot() -> ClipboardSnapshot {
        let changeCount = pasteboard.changeCount
        let unavailable = ClipboardSnapshot(changeCount: changeCount, items: nil)
        guard let items = pasteboard.pasteboardItems else { return unavailable }
        var saved: [NSPasteboardItem] = []
        for item in items {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else { return unavailable }
            }
            saved.append(copy)
        }
        return .init(changeCount: changeCount, items: saved)
    }
    private enum PastePreparation {
        case staged(() -> Void), cannotSave, failed
    }
    private func stageForPaste(_ text: String, snapshot: ClipboardSnapshot) -> PastePreparation {
        guard pasteboard.changeCount == snapshot.changeCount else { return .failed }
        guard let saved = snapshot.items else { return .cannotSave }
        pasteboard.clearContents()
        let staged=pasteboard.setString(text,forType:.string)
        let stagedChange=pasteboard.changeCount
        let restore = { [pasteboard] in
            if pasteboard.changeCount==stagedChange {
                pasteboard.clearContents()
                if !saved.isEmpty {_=pasteboard.writeObjects(saved)}
            }
        }
        guard staged else { restore(); return .failed }
        return .staged(restore)
    }
    private func milliseconds(_ duration:Duration)->Double {
        Double(duration.components.seconds)*1000+Double(duration.components.attoseconds)/1_000_000_000_000_000
    }
}
