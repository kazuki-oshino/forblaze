import Testing
import ApplicationServices
import ForblazeCore
import ForblazeApplication
import ForblazeTestSupport
@testable import ForblazeMacOS
private actor DelayedFocusProbe: FocusProbe {
    private(set) var calls=0
    let started=ControlledGate<Bool>()
    let replies=ControlledGate<FocusTarget>()
    func read(process:Int32) async -> FocusTarget {calls += 1;await started.send(true);return await replies.next()}
}
@MainActor private final class NoFocusClock:SessionClock {
    func sleep(for duration:Duration) async throws {throw CancellationError()}
}
private actor ScriptedFocusProbe:FocusProbe {
    private let replies:[FocusTarget]
    private(set) var calls=0
    init(_ replies:[FocusTarget]) {self.replies=replies}
    func read(process:Int32) async -> FocusTarget {
        defer {calls += 1}
        return replies[min(calls,replies.count-1)]
    }
}
private actor SlowRetryProbe:FocusProbe {
    let retryStarted=ControlledGate<Bool>()
    let reply=ControlledGate<FocusTarget>()
    let valid=FocusTarget(id:.init(process:1,element:1),capability:.editable)
    private var calls=0
    func read(process:Int32) async -> FocusTarget {
        calls += 1
        switch calls {
        case 1:return valid
        case 2:return .init(id:nil,capability:.unavailable)
        case 3:await retryStarted.send(true);return await reply.next()
        default:return .init(id:nil,capability:.unavailable)
        }
    }
}
@MainActor private final class RecordingFocusClock:SessionClock {
    private let clock=MonotonicSessionClock()
    private(set) var waits:[Duration]=[]
    var elapsed:Duration {clock.elapsed}
    func sleep(for duration:Duration) async throws {
        waits.append(duration)
        try await clock.sleep(for:duration)
    }
}
@MainActor struct FocusServiceTests {
    @Test func transientLossKeepsTheSameTargetEpochForPollingAndSending() async {
        let valid=FocusTarget(id:.init(process:1,element:1),capability:.editable)
        let missing=FocusTarget(id:nil,capability:.unavailable)
        let probe=ScriptedFocusProbe([valid,missing,valid])
        let focus=AXFocusService(probe:probe,process:{1},clock:MonotonicSessionClock())
        let initial=await focus.prepare()
        var changes:[FocusSnapshot]=[]
        focus.onChange={changes.append($0)}
        focus.start()
        let checked=await focus.read()
        #expect(checked.target==valid && checked.epoch==initial.epoch)
        #expect(await probe.calls>=3 && changes.isEmpty)
        await focus.stop()
    }

    @Test func deadlineRejectsAnAXReplyThatHasNotReturned() async {
        let probe=SlowRetryProbe()
        let clock=RecordingFocusClock()
        let focus=AXFocusService(probe:probe,process:{1},clock:clock)
        let initial=await focus.prepare()
        var changes:[FocusSnapshot]=[]
        focus.onChange={changes.append($0)}
        focus.start()
        let reading=Task {await focus.read()}
        _=await probe.retryStarted.next()
        let started=ContinuousClock.now
        let expired=await reading.value
        let budget=clock.waits.first ?? .zero
        #expect(budget > .milliseconds(450) && budget <= .milliseconds(500))
        #expect(started.duration(to:.now) < .seconds(1))
        #expect(expired.inputIssue == .unavailable && expired.epoch != initial.epoch)
        await probe.reply.send(probe.valid)
        await focus.stop()
        #expect(!changes.contains {$0.target.permitsInput})
    }

    @Test func recoveryRejectsADifferentElementAndExplicitChangesInvalidateWaitingReads() async {
        let valid=FocusTarget(id:.init(process:1,element:1),capability:.editable)
        let other=FocusTarget(id:.init(process:1,element:2),capability:.editable)
        let probe=ScriptedFocusProbe([valid,.init(id:nil,capability:.unavailable),other])
        let focus=AXFocusService(probe:probe,process:{1},clock:MonotonicSessionClock())
        let initial=await focus.prepare()
        focus.start()
        let checked=await focus.read()
        #expect(checked.target==other && checked.epoch != initial.epoch)
        await focus.stop()

        let slow=SlowRetryProbe(),interrupted=AXFocusService(probe:slow,process:{1},clock:MonotonicSessionClock())
        _=await interrupted.prepare()
        interrupted.start()
        let reading=Task {await interrupted.read()}
        _=await slow.retryStarted.next()
        interrupted.invalidate()
        #expect(await reading.value.inputIssue == .changed)
        await slow.reply.send(valid)
        await interrupted.stop()
    }

    @Test func cancelledPreparationCannotAcceptALateEditableReply() async {
        let probe=DelayedFocusProbe()
        let preparing=AXFocusService(probe:probe,process:{1},clock:NoFocusClock())
        let task=Task {await preparing.prepare()};_=await probe.started.next()
        task.cancel()
        await probe.replies.send(.init(id:.init(process:1,element:1),capability:.editable))
        #expect(await task.value.target.permitsInput==false)
        await preparing.stop()
    }

    @Test func preparationRejectsAppOrSpaceChangesEvenIfTheAppReturns() async {
        let probe=DelayedFocusProbe()
        var process:Int32=1
        let focus=AXFocusService(probe:probe,process:{process},clock:NoFocusClock())
        let task=Task {await focus.prepare()};_=await probe.started.next()
        process=2;focus.invalidate();process=1
        await probe.replies.send(.init(id:.init(process:1,element:1),capability:.editable))
        let snapshot=await task.value
        #expect(!snapshot.target.permitsInput && snapshot.invalidation == .changed)
        await focus.stop()
    }

    @Test func missingAXRoleIsUnknownWhileProtectedAndDisabledFieldsKeepTheirReason() {
        #expect(FocusCapability.classify(role:nil,subrole:nil,enabled:nil) == .unavailable)
        #expect(FocusCapability.classify(role:nil,subrole:kAXSecureTextFieldSubrole,enabled:false) == .protected)
        #expect(FocusCapability.classify(role:kAXTextAreaRole,subrole:nil,enabled:false) == .noneditable)
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true) == .noneditable)
        #expect(FocusCapability.classify(role:kAXTextAreaRole,subrole:nil,enabled:true) == .editable)
    }

    @Test func onlyTheMuseMessageComposerAllowsFinalTextOnAButton() {
        let muse="com.meta.endo",label="Message in テスト用チャット ファイルを添付 送信"
        let main="メッセージ ファイルを添付 メッセージを音声入力 送信"
        let mainTitle="メッセージ ファイルを添付 送信"
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true,bundleIdentifier:muse,labels:["",label]) == .finalOnly(label))
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true,bundleIdentifier:muse,labels:[main]) == .finalOnly(main))
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true,bundleIdentifier:muse,labels:[mainTitle]) == .finalOnly(mainTitle))
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true,bundleIdentifier:muse,labels:["メッセージ"]) == .noneditable)
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true,bundleIdentifier:muse,labels:["Message in テスト用チャット"]) == .noneditable)
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true,bundleIdentifier:muse,labels:["送信"]) == .noneditable)
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:true,bundleIdentifier:"example.other",labels:[label]) == .noneditable)
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:nil,enabled:false,bundleIdentifier:muse,labels:[label]) == .noneditable)
        #expect(FocusCapability.classify(role:kAXButtonRole,subrole:kAXSecureTextFieldSubrole,enabled:true,bundleIdentifier:muse,labels:[label]) == .protected)
    }

    @Test func knownAppOrSpaceChangeIsDifferentFromUnavailableAXResponse() async {
        let probe=DelayedFocusProbe(),focus=AXFocusService(probe:DelayedFocusProbe(),process:{1},clock:NoFocusClock())
        var change:FocusSnapshot?
        focus.onChange={change=$0}
        focus.invalidate()
        #expect(change?.invalidation == .changed)
        #expect(change?.target.permitsInput==false)
        let missing=AXFocusService(probe:probe,process:{1},clock:NoFocusClock())
        let task=Task {await missing.read()};_=await probe.started.next()
        await probe.replies.send(.init(id:nil,capability:.unavailable))
        let snapshot=await task.value
        #expect(snapshot.invalidation==nil && snapshot.target.inputIssue == .unavailable)
        await focus.stop();await missing.stop()
    }

    @Test func concurrentChecksShareOneAXQuery() async {
        let probe=DelayedFocusProbe()
        let actual=AXFocusService(probe:probe,process:{1},clock:NoFocusClock())
        let first=Task {await actual.read()};_=await probe.started.next()
        let second=Task(priority:.high) {await actual.read()}
        await Task.yield()
        let value=FocusTarget(id:.init(process:1,element:1),capability:.editable)
        await probe.replies.send(value);await probe.replies.send(value)
        let a=await first.value,b=await second.value
        #expect(a.target.permitsInput && b.target.permitsInput && a.epoch==b.epoch)
        #expect(await probe.calls==1)
        await actual.stop()
    }
    @Test func oldAXReplyCannotRestoreInvalidatedFocus() async {
        let probe=DelayedFocusProbe()
        // 別サービスの応答を混ぜず、問い合わせ中に世代を無効化する。
        let focus=AXFocusService(probe:probe,process:{1},clock:NoFocusClock())
        let task=Task {await focus.read()};_=await probe.started.next()
        focus.invalidate()
        await probe.replies.send(.init(id:.init(process:1,element:1),capability:.editable))
        let stale=await task.value
        #expect(!stale.target.permitsInput && stale.epoch.value==1)
        await focus.stop()
    }
}
