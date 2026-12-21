import Testing
import ForblazeCore
import ForblazeApplication
import ForblazeTestSupport

@MainActor private final class CorrectionFocus: FocusService {
    let stopped = ControlledGate<Bool>()
    var onChange: ((FocusSnapshot) -> Void)?
    var field: DictationTextBounds? = .init(before: "前🙂", after: "後")
    var reads = 0
    var onRead: (() -> Void)?
    var active = false
    var target = FocusTarget(id: .init(process: 1, element: 1), capability: .editable)
    func read() async -> FocusSnapshot { .init(target: target, epoch: .init(7)) }
    func dictationBounds(in context: InjectionContext) async -> DictationTextBounds? {
        reads += 1
        onRead?()
        return field
    }
    func start() { active = true }
    func stop() async {
        guard active else { return }
        active = false
        await stopped.send(true)
    }
}

@MainActor private final class CorrectionClock: SessionClock {
    var elapsed = Duration.zero
    var tick: (Duration) -> Void = { _ in }
    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        elapsed += duration
        tick(elapsed)
        try Task.checkCancellation()
    }
}

@MainActor private final class CorrectionFixture {
    struct Correction: Equatable {
        let session: SessionID
        let original: String
        let changed: String
    }
    let clock = CorrectionClock(), focus = CorrectionFocus(), speech = FakeSpeech(), sink = QueueSink()
    let input: LiveInputSession
    let session: SessionCoordinator
    var corrections: [Correction] = []
    init() {
        input = LiveInputSession(focus: focus, dictionary: LiveDictionary(), sink: sink, clock: clock)
        input.defersPublicationUntilStop = { true }
        session = SessionCoordinator(speech: speech, clock: FakeClock(), input: input)
        input.onCorrection = { [weak self] id, original, changed in
            self?.corrections.append(.init(session: id, original: original, changed: changed))
        }
    }

    @discardableResult
    func record(recovery: Bool = false, verified: Bool = true) async throws -> SessionID {
        session.toggle()
        await session.awaitPreparation()
        let id = try #require(session.state.session)
        if recovery { session.send(.finishForRecovery(nil)) } else { session.toggle() }
        if verified { focus.field = .init(before: "前🙂正字です", after: "後") }
        speech.stream.continuation.yield(.init(session: id, segment: SegmentID(), range: .init(0, 1), text: "誤字です", isFinal: true))
        speech.stream.continuation.finish()
        await session.awaitFinalization()
        await session.awaitCleanup()
        _ = await focus.stopped.next()
        return id
    }
}

@MainActor struct CorrectionObservationTests {
    @Test func onlyTheStableManualEditInsideThePublishedRangeIsDeliveredOnce() async throws {
        let f = CorrectionFixture()
        var lastEdit: Duration?
        f.clock.tick = { [unowned f] time in
            #expect(f.input.context == nil)
            if time < .seconds(1) {
                f.input.manualEdit()
                f.focus.field = .init(before: "前🙂s", after: "です後")
            } else if time < .seconds(3) {
                f.focus.field = .init(before: "前🙂", after: "です後", selected: "せいじ")
            } else if lastEdit == nil {
                f.input.manualEdit()
                f.focus.field = .init(before: "前🙂政治", after: "です後")
                lastEdit = time
            }
        }
        let id = try await f.record()
        #expect(f.corrections == [.init(session: id, original: "正字です", changed: "政治です")])
        let changedAt = try #require(lastEdit)
        #expect(f.clock.elapsed - changedAt >= .milliseconds(1500))
        #expect(f.clock.elapsed < .seconds(6))
        #expect(f.sink.calls.count == 1)
        #expect(f.session.state.phase == .idle && f.session.state.lastError == nil)
    }

    @Test(arguments: [false, true])
    func ignoresAReadReturningAfterCancellationOrExpiry(expired: Bool) async throws {
        let f = CorrectionFixture()
        var interrupted = false
        f.clock.tick = { [unowned f] _ in
            if f.focus.onRead == nil {
                f.input.manualEdit()
                f.focus.field = .init(before: "前🙂政治です", after: "後")
                f.focus.onRead = { [unowned f] in
                    guard f.clock.elapsed >= .milliseconds(1500) else { return }
                    interrupted = true
                    if expired { f.clock.elapsed = .seconds(15) }
                    else { f.input.cancelCorrectionObservation() }
                }
            }
        }
        try await f.record()
        #expect(interrupted && f.corrections.isEmpty)
    }

    enum Ineligible: CaseIterable { case disabled, selected, unverified, unavailable, failed, recovery, finalOnly, apple }
    @Test(arguments: Ineligible.allCases)
    func ineligibleRecordingsDoNotStartObservation(_ reason: Ineligible) async throws {
        let f = CorrectionFixture()
        switch reason {
        case .disabled: f.input.onCorrection = nil
        case .selected: f.focus.field = .init(before: "前🙂", after: "後", selected: "旧")
        case .unavailable: f.focus.field = nil
        case .failed: f.sink.partial = true
        case .finalOnly: f.focus.target = .init(id: .init(process: 1, element: 1), capability: .finalOnly("chat"))
        case .apple: f.input.defersPublicationUntilStop = { false }
        case .unverified, .recovery: break
        }
        try await f.record(recovery: reason == .recovery, verified: reason != .unverified)
        #expect(f.corrections.isEmpty)
        #expect(f.clock.elapsed == .zero)
        if reason == .disabled { #expect(f.focus.reads == 1) }
    }

    enum End: CaseIterable { case cancel, disable, focus, prefix, suffix, noManualInput, unavailable, timeout, interruption, newSession }
    @Test(arguments: End.allCases)
    func cancelsPendingEditsWithoutWriting(_ end: End) async throws {
        let f = CorrectionFixture()
        var started = false
        f.clock.tick = { [unowned f] time in
            if !started {
                started = true
                if end != .noManualInput && end != .timeout { f.input.manualEdit() }
                if end != .timeout { f.focus.field = .init(before: "前🙂政治です", after: "後") }
            } else if time >= .seconds(1) {
                switch end {
                case .cancel: f.input.cancelCorrectionObservation()
                case .disable: f.input.onCorrection = nil
                case .focus: f.focus.onChange?(.init(target: .init(id: nil, capability: .protected), epoch: .init(8)))
                case .prefix: f.focus.field = .init(before: "別🙂政治です", after: "後")
                case .suffix: f.focus.field = .init(before: "前🙂政治です", after: "外")
                case .unavailable: f.focus.field = nil
                case .interruption: InterruptionCoordinator(session: f.session, trigger: FakeTrigger()).handle(.permissionsLost)
                case .newSession:
                    var next = SessionState()
                    _ = next.handle(.toggle(SessionID()))
                    f.input.update(next)
                case .timeout, .noManualInput: break
                }
            }
        }
        try await f.record()
        #expect(started)
        #expect(f.corrections.isEmpty)
        #expect(f.sink.calls.count == 1)
        if end == .timeout { #expect(f.clock.elapsed == .seconds(15)) }
        else { #expect(f.clock.elapsed < .seconds(2)) }
    }
}
