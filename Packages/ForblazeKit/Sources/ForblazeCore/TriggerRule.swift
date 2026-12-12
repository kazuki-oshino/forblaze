public struct KeyInput: Sendable {
    public enum Kind: Sendable { case down, up }
    public let kind: Kind
    public let code: UInt16
    public let modifiers: UInt64
    public let isRepeat: Bool
    public let revision: BindingRevision
    public init(_ kind: Kind, _ code: UInt16 = TriggerBinding.defaultBinding.keyCode, modifiers: UInt64 = 0, isRepeat: Bool = false, revision: BindingRevision = .init(1)) {
        self.kind = kind; self.code = code; self.modifiers = modifiers; self.isRepeat = isRepeat; self.revision = revision
    }
}
public enum KeyDecision: Equatable, Sendable { case pass, consume, toggle, voice, speak }
public struct TriggerRule: Sendable {
    // KeyEventDecoder が正規化した macOS の修飾キー。
    private static let shift: UInt64 = 1 << 17
    private static let option: UInt64 = 1 << 19
    public var binding: TriggerBinding?
    public var revision: BindingRevision
    public var enabled = true
    public private(set) var consumed: Set<UInt16> = []
    public init(binding: TriggerBinding? = .defaultBinding, revision: BindingRevision = .init(1)) {
        self.binding = binding; self.revision = revision
    }
    public mutating func reset() { consumed.removeAll() }
    public mutating func handle(_ input: KeyInput) -> KeyDecision {
        if consumed.contains(input.code) {
            if input.kind == .up { consumed.remove(input.code) }
            return .consume
        }
        guard enabled, let binding, binding.isValid, input.revision == revision,
              input.code == binding.keyCode, input.kind == .down, !input.isRepeat else { return .pass }
        let decision: KeyDecision
        switch input.modifiers {
        case 0: decision = .toggle
        case Self.shift where binding.supportsModeShortcuts: decision = .voice
        case Self.option where binding.supportsModeShortcuts: decision = .speak
        default: return .pass
        }
        consumed.insert(input.code)
        return decision
    }
}
