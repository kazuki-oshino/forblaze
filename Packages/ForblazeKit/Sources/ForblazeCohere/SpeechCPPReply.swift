import Foundation

struct SpeechCPPReply: Decodable, Sendable {
    let type: String
    let id: String?
    let text: String?
    let stop: String?
    let `protocol`: Int?

    var isReady: Bool { type == "ready" && `protocol` == 4 }

    func confirmedText(request: String) throws -> String {
        guard type == "end", id == request, stop == "complete", let text else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
