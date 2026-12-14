import ForblazeCore
public struct RexPrompt: Sendable {
    public enum Agent: Sendable { case codex, claude }
    public let agent: Agent
    public let text: String
    public init(agent: Agent, text: String) { self.agent = agent; self.text = text }
}

public struct FocusSnapshot: Equatable, Sendable {
    public let target: FocusTarget
    public let epoch: TargetEpoch
    public let invalidation: TargetIssue?
    public var inputIssue: TargetIssue? {invalidation ?? target.inputIssue}
    public init(target: FocusTarget, epoch: TargetEpoch, invalidation: TargetIssue?=nil) {
        self.target=target;self.epoch=epoch;self.invalidation=invalidation
    }
}
@MainActor public protocol FocusService: AnyObject {
    var onChange: ((FocusSnapshot)->Void)? {get set}
    func prepare() async -> FocusSnapshot
    func read() async -> FocusSnapshot
    func dictationBounds(in context: InjectionContext) async -> DictationTextBounds?
    func rexPrompt(in context: InjectionContext) async -> RexPrompt?
    func start()
    func stop() async
}
extension FocusService {
    public func rexPrompt(in context: InjectionContext) async -> RexPrompt? { nil }
    public func dictationBounds(in context: InjectionContext) async -> DictationTextBounds? { nil }
    public func prepare() async -> FocusSnapshot {await read()}
}
