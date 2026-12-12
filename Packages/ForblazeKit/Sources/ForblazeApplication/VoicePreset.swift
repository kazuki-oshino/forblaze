public enum VoicePreset: String, CaseIterable, Codable, Sendable {
    case quick, calm, calmFast, bright, deep, personal

    public var title: String {
        switch self {
        case .quick: "標準（高速）"
        case .calm: "穏やかな声"
        case .calmFast: "穏やかな声（高速）"
        case .bright: "明るい声"
        case .deep: "低い声"
        case .personal: "自分の声"
        }
    }
}
