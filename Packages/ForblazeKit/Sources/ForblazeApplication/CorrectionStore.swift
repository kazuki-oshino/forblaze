import Foundation
import ForblazeCore

public struct CorrectionCandidate: Equatable, Sendable {
    public let rule: DictionaryRule
    public let count: Int
    public let lastCorrectedAt: Date

    public init(rule: DictionaryRule, count: Int, lastCorrectedAt: Date) {
        self.rule = rule
        self.count = count
        self.lastCorrectedAt = lastCorrectedAt
    }
}

public protocol CorrectionStore: Sendable {
    func candidates() async throws -> [CorrectionCandidate]
    func record(_ rule: DictionaryRule, session: SessionID) async throws -> CorrectionCandidate?
    func accept(_ rule: DictionaryRule) async throws
    func dismiss(_ rule: DictionaryRule) async throws
    func resetLearning() async throws
}
