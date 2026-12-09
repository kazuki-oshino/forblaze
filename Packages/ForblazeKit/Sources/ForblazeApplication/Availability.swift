public enum PermissionKind: String, CaseIterable, Sendable { case inputMonitoring, accessibility, microphone, speech }
public enum PermissionStatus: String, Sendable { case unknown, denied, granted, restricted }
public enum ModelStatus: String, Sendable { case unknown, unsupported, missing, downloading, preparing, installed, failed }
public enum EventTapStatus: String, Sendable { case unknown, available, failed }
public struct Availability: Equatable, Sendable {
    public var permissions: [PermissionKind: PermissionStatus]
    public var model: ModelStatus
    public var eventTap: EventTapStatus
    public var speechEngine: SpeechEngine
    public init(permissions:[PermissionKind:PermissionStatus]=[:],model:ModelStatus = .unknown,eventTap:EventTapStatus = .unknown,speechEngine:SpeechEngine = .apple) {
        self.permissions=permissions;self.model=model;self.eventTap=eventTap;self.speechEngine=speechEngine
    }
    public var requiredPermissions:[PermissionKind] {
        PermissionKind.allCases.filter {speechEngine.usesAppleSpeech || $0 != .speech}
    }
    public var canStart: Bool { blockers.isEmpty }
    public var blockers: [String] {
        var reasons = requiredPermissions.filter { permissions[$0] != .granted }.map(\.rawValue)
        let modelAvailable=model == .installed || (speechEngine == .apple && (model == .missing || model == .downloading))
        if !modelAvailable {reasons.append("model")}
        if eventTap != .available { reasons.append("eventTap") }
        return reasons
    }
}
@MainActor public protocol PermissionService: AnyObject {
    func snapshot() async -> Availability
    func request(_ kind:PermissionKind) async -> Bool
}
