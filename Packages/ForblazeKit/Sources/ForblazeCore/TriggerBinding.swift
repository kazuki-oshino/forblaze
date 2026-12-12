public struct TriggerBinding: Codable, Equatable, Sendable {
    public let version: Int
    public let keyCode: UInt16
    public let modifiers: UInt64
    public init(version: Int = 1, keyCode: UInt16, modifiers: UInt64 = 0) {
        self.version = version; self.keyCode = keyCode; self.modifiers = modifiers
    }
    public static let functionKeyCodes: [UInt16] = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90
    ]
    public static let defaultBinding = TriggerBinding(keyCode: 64) // F17
    public static let allowedKeyCodes = Set(functionKeyCodes + [53, 71, 114, 115, 116, 119, 121])
    public var supportsModeShortcuts: Bool { Self.functionKeyCodes.contains(keyCode) }
    public var isValid: Bool { version == 1 && modifiers == 0 && Self.allowedKeyCodes.contains(keyCode) }
}

public struct BindingRevision: Equatable, Sendable {
    public let value: UInt64
    public init(_ value: UInt64) { self.value = value }
}
public enum StoredBinding: Equatable, Sendable {
    case missing, valid(TriggerBinding), invalid
}
