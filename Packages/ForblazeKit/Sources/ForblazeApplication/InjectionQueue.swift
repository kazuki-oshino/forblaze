import ForblazeCore
public struct InjectionContext:Sendable {
    public let session:SessionID
    public let epoch:TargetEpoch
    public let target:TargetID
    public fileprivate(set) var finalRevision: (expectedTail: String, caretOffsetUTF16: Int)?
    public let finalTextOnly:Bool
    public internal(set) var rexPrompt: RexPrompt?
    public init(session:SessionID,epoch:TargetEpoch,target:TargetID,finalTextOnly:Bool=false) {
        self.session=session;self.epoch=epoch;self.target=target;self.finalTextOnly=finalTextOnly
    }
}
public struct TextAcknowledgment: Sendable {
    public let deleted:Int
    public let inserted:String
    public let completed:Bool
    public let timing:TextIssueTiming?
    /// 論理的な末尾更新には含むが、実際には削除・再入力せず残した文字数。
    public let preservedSuffixCount:Int
    public let localizedDiagnostic:LocalizedEditDiagnostic?
    public enum BoundaryChange: Sendable {
        case consumedEmptyLine, nextParagraph

        package func applying(to bounds: DictationTextBounds) -> DictationTextBounds? {
            guard bounds.selected.isEmpty else { return nil }
            switch self {
            case .consumedEmptyLine:
                // 末尾の空行を表す <br> の前後どちらにカーソルが見えても、実際の改行は全て残す。
                let prefix: String
                if bounds.after == "\n" {
                    prefix = bounds.before
                } else if bounds.after.isEmpty, bounds.before.last == "\n" {
                    prefix = String(bounds.before.dropLast())
                } else { return nil }
                guard prefix.isEmpty || prefix.last == "\n" else { return nil }
                return .init(before: prefix, after: "")
            case .nextParagraph:
                guard bounds.after.first == "\n" else { return nil }
                return .init(before: bounds.before + "\n", after: String(bounds.after.dropFirst()))
            }
        }
    }
    let boundaryChange: BoundaryChange?
    var injectionFailure: SessionFailure {
        guard let diagnostic = localizedDiagnostic else { return .injection }
        if diagnostic.reason == .fieldCleared { return .replacementUnconfirmed }
        if diagnostic.issued,
           diagnostic.stage == .replacementReadback, diagnostic.reason == .timeout {
            return .replacementUnconfirmed
        }
        return .injection
    }
    public init(deleted:Int,inserted:String,completed:Bool,timing:TextIssueTiming?=nil,preservedSuffixCount:Int=0,localizedDiagnostic:LocalizedEditDiagnostic?=nil,boundaryChange:BoundaryChange?=nil) {
        self.boundaryChange = boundaryChange
        self.deleted=deleted;self.inserted=inserted;self.completed=completed;self.timing=timing
        self.localizedDiagnostic=localizedDiagnostic
        self.preservedSuffixCount=max(0,min(preservedSuffixCount,deleted,inserted.count))
    }
}
public struct TextIssueTiming:Sendable {
    public var focus=Duration.zero
    public var eventPost=Duration.zero
    public var cooperativeYield=Duration.zero
    public var rangeEdit=Duration.zero
    public init() {}
}
@MainActor public protocol TextSink: AnyObject {
    /// 各小単位の発行直前にpermitを確認する。OS発行と編集成功は区別する。
    func send(_ edit:TextEdit,context:InjectionContext,permit:@escaping @MainActor ()->Bool) async -> TextAcknowledgment
}
@MainActor public final class InjectionQueue {
    private static let maximumPendingResults=32
    private enum Content {
        case segment(SegmentText),editable(EditableTextSnapshot)
        var id:SegmentID? {if case .segment(let value)=self {value.id} else {nil}}
        var isFinal:Bool {switch self {case .segment(let value):value.isFinal;case .editable(let value):value.closesEditing}}
        var flushesWaiting:Bool {switch self {case .segment(let value):value.isFinal;case .editable(let value):value.closesEditing || value.isRecognitionFinal}}
        var text:String {switch self {case .segment(let value):value.text;case .editable(let value):value.text}}
    }
    private struct Pending {
        let content:Content
        let enqueuedAt:Duration
        let receivedAt:Duration?
        let handoff:Duration?
        var firstPendingAt:Duration
        var changedAt:Duration
        var id:SegmentID? {content.id}
        var isFinal:Bool {content.isFinal}
    }
    private let sink:any TextSink
    private let clock:any SessionClock
    private let allows:()->Bool
    private let context:InjectionContext
    private let metrics:InputLatencyMetrics?
    private let policy:InputPresentationPolicy
    private(set) var dictationBounds: DictationTextBounds?
    private var previewsStopped = false
    public var onFailure:((SessionFailure)->Void)?
    public var onAcknowledgment:((TextAcknowledgment)->Void)?
    public private(set) var planner=InjectionPlanner()
    public private(set) var editablePlanner=EditableTextPlanner()
    private var pending:[Pending]=[]
    public var pendingCount:Int {pending.count}
    public init(sink:any TextSink,clock:any SessionClock,context:InjectionContext,allows:@escaping ()->Bool,diagnostics:DiagnosticRecorder?=nil,policy:InputPresentationPolicy = .direct,dictationBounds:DictationTextBounds? = nil) {
        self.dictationBounds = dictationBounds
        self.sink=sink;self.clock=clock;self.context=context;self.allows=allows
        self.policy=policy
        metrics=diagnostics.map {InputLatencyMetrics(diagnostics:$0,session:context.session)}
    }
    private var committedUTF16 = 0
    private var draining=false
    private var revision:UInt64=0
    private var worker:Task<Void,Never>?
    private var delay:Task<Void,Error>?
    private var waitingUntil:Duration?
    private var inFlight:Pending?
    private var lastIssueAt:Duration?
    var interruptedText:String {
        let outstanding=[inFlight].compactMap {$0}+pending
        if case .editable(let value)=outstanding.last?.content {return value.text}
        var segments:[SegmentText]=[]
        for item in outstanding {
            guard case .segment(let segment)=item.content else {continue}
            if segments.last?.id==segment.id {segments[segments.count-1]=segment}
            else {segments.append(segment)}
        }
        return segments.map(\.text).joined()
    }
    public func enqueue(_ result:SegmentText,receivedAt:Duration?=nil,handoff:Duration?=nil) {
        enqueue(.segment(result),receivedAt:receivedAt,handoff:handoff)
    }
    public func enqueue(_ result:EditableTextSnapshot,receivedAt:Duration?=nil,handoff:Duration?=nil) {
        enqueue(.editable(result),receivedAt:receivedAt,handoff:handoff)
    }
    // 発行中の一件は読み戻しまで終え、待機中の仮表示だけを捨てる。
    func stopPreviews() {
        previewsStopped = true
        pending.removeAll { !$0.isFinal }
        delay?.cancel()
    }
    private func enqueue(_ content:Content,receivedAt:Duration?,handoff:Duration?) {
        guard !previewsStopped || content.isFinal else {return}
        var result=Pending(content:content,enqueuedAt:clock.elapsed,receivedAt:receivedAt,handoff:handoff,firstPendingAt:clock.elapsed,changedAt:clock.elapsed)
        guard allows() else {pending.removeAll();return}
        if let last=pending.last,last.id==result.id {
            if last.isFinal,!result.isFinal {return}
            result.firstPendingAt=last.firstPendingAt
            if last.content.text==content.text {result.changedAt=last.changedAt}
            // 同じ区間の途中更新は最新の1件へまとめる。
            pending[pending.count-1]=result
        } else {
            // 確定結果は短い別区間へ分かれて一度に届くことがある。
            // 先行区間の確定が発行中または待機中なら、その後ろへ順に残す。
            if let previous=pending.last ?? inFlight,previous.id != result.id,!previous.isFinal {fail();return}
            guard pending.count<Self.maximumPendingResults else {fail();return}
            pending.append(result)
        }
        metrics?.received(at:receivedAt)
        if result.content.flushesWaiting {delay?.cancel()}
        else if policy == .balanced,let waitingUntil,let first=pending.first,clock.elapsed+waitDuration(for:first)<waitingUntil {delay?.cancel()}
        guard worker==nil else {return}
        let generation=revision
        worker=Task { [self] in
            while !Task.isCancelled,revision==generation,!pending.isEmpty {
                var waitStart:Duration?,deadline:Duration?,waitEnd:Duration?
                while !Task.isCancelled,revision==generation,allows(),let queued=pending.first {
                    let duration=waitDuration(for:queued)
                    guard duration > .zero else {break}
                    if waitStart==nil {waitStart=clock.elapsed}
                    deadline=clock.elapsed+duration;waitingUntil=deadline
                    let wait=Task {try await clock.sleep(for:duration)};delay=wait
                    do {try await wait.value} catch {}
                    waitEnd=clock.elapsed
                    delay=nil;waitingUntil=nil
                    if policy == .direct {break}
                }
                guard !Task.isCancelled,revision==generation,allows(),let value=pending.first else {break}
                pending.removeFirst();inFlight=value
                if let assessment=plan(value) {
                    let edit=assessment.edit
                    let acknowledgment:TextAcknowledgment
                    // 同じ文でも、確定時は入力欄に残っていることを照合してから区間を閉じる。
                    let verifyFinal = value.isFinal && (edit.localized?.dictationBounds != nil || context.rexPrompt != nil)
                    if !verifyFinal, edit.deleteCount==0,edit.insertion.isEmpty {
                        acknowledgment = .init(deleted:0,inserted:"",completed:true)
                    } else {
                        let startedAt=clock.elapsed
                        let previousIssueEnd=lastIssueAt
                        var destination = context
                        if let prompt = context.rexPrompt {
                            destination.rexPrompt = .init(agent: prompt.agent, text: editablePlanner.issued)
                        } else if dictationBounds == nil, value.content.flushesWaiting, edit.deleteCount > 0 {
                            let issued = value.id == nil ? editablePlanner.issued : planner.issued
                            destination.finalRevision = (String(issued.suffix(edit.deleteCount)), committedUTF16 + issued.utf16.count)
                        }
                        acknowledgment=await sink.send(edit,context:destination,permit:{ [weak self] in
                            guard let self else {return false}
                            return !Task.isCancelled && self.revision==generation && self.allows()
                        })
                        lastIssueAt=clock.elapsed
                        metrics?.record(enqueuedAt:value.enqueuedAt,receivedAt:value.receivedAt,handoff:value.handoff,startedAt:startedAt,finishedAt:clock.elapsed,
                                        previousIssueEnd:previousIssueEnd,waitStart:waitStart,deadline:deadline,waitEnd:waitEnd,
                                        deleted:acknowledgment.deleted-acknowledgment.preservedSuffixCount,inserted:acknowledgment.inserted.count-acknowledgment.preservedSuffixCount,completed:acknowledgment.completed,timing:acknowledgment.timing,isFinal:value.isFinal,preserved:acknowledgment.preservedSuffixCount,localized:acknowledgment.localizedDiagnostic,eligibility:destination.finalRevision != nil && acknowledgment.localizedDiagnostic?.attempted == true ? .eligible : assessment.eligibility)
                    }
                    // 取消直前までに発行済みの文字も、コピー用の記録へ反映する。
                    onAcknowledgment?(acknowledgment)
                    guard !Task.isCancelled,revision==generation,allows() else {break}
                    if acknowledgment.completed, let change = acknowledgment.boundaryChange {
                        // 最初の発行で確かめた段落境界だけを後続の仮表示と確定に引き継ぐ。
                        guard editablePlanner.issued.isEmpty, let bounds = dictationBounds,
                              let adjusted = change.applying(to: bounds) else { fail(); break }
                        dictationBounds = adjusted
                    }
                    switch value.content {
                    case .segment(let value):
                        if value.isFinal, acknowledgment.completed {
                            let retained = planner.issued.dropLast(acknowledgment.deleted)
                            committedUTF16 += retained.utf16.count + acknowledgment.inserted.utf16.count
                        }
                        planner.acknowledge(value,deleted:acknowledgment.deleted,inserted:acknowledgment.inserted,completed:acknowledgment.completed)
                    case .editable(let value):editablePlanner.acknowledge(value,deleted:acknowledgment.deleted,inserted:acknowledgment.inserted,completed:acknowledgment.completed)
                    }
                    if !acknowledgment.completed {
                        // 仮表示の遅延や非対応で録音を止めない。最後にもう一度本文を照合する。
                        if dictationBounds != nil || context.rexPrompt != nil, !value.isFinal {
                            stopPreviews()
                            inFlight=nil
                            continue
                        }
                        fail(value.content.flushesWaiting ? acknowledgment.injectionFailure : .injection)
                        break
                    }
                } else if case .segment(let segment)=value.content,segment.range.end>planner.finalizedEnd {fail();break}
                inFlight=nil
            }
            if revision==generation {pending.removeAll();inFlight=nil}
            worker=nil
        }
    }
    private func waitDuration(for value:Pending)->Duration {
        guard !value.content.flushesWaiting,!draining,let lastIssueAt,let edit=plan(value)?.edit,
              edit.deleteCount>0 || !edit.insertion.isEmpty else {return .zero}
        // 初回と確定は即時。訂正の安定待ちは最初の保留からの上限を共有する。
        let deadline=policy.deadline(lastIssue:lastIssueAt,firstPending:value.firstPendingAt,lastChange:value.changedAt,correction:edit.deleteCount>0)
        return max(.zero,deadline-clock.elapsed)
    }
    private func plan(_ value:Pending)->TextEditAssessment? {
        switch value.content {
        case .segment(let value):planner.planWithAssessment(value)
        case .editable(let value):editablePlanner.planWithAssessment(value, bounds:dictationBounds)
        }
    }
    private func fail(_ reason: SessionFailure = .injection) {invalidate();onFailure?(reason)}
    public func invalidate() {
        committedUTF16 = 0
        revision += 1;pending.removeAll();planner=InjectionPlanner();editablePlanner=EditableTextPlanner()
        delay?.cancel();worker?.cancel()
    }
    public func drain() async {
        draining=true;delay?.cancel()
        await worker?.value
        draining=false
    }
    public func discardIssuedPrefix(_ prefix:String)->Bool {
        guard worker==nil,pending.isEmpty,inFlight==nil,allows() else {return false}
        let removed = editablePlanner.issued.prefix(prefix.count)
        guard editablePlanner.discardIssuedPrefix(prefix) else { return false }
        committedUTF16 += removed.utf16.count
        return true
    }
    public func close() async {
        let task=worker;invalidate();await task?.value;worker=nil;delay=nil;inFlight=nil
        metrics?.flush()
    }
}
