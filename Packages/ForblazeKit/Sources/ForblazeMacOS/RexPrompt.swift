import Foundation
import ForblazeApplication

extension RexPrompt {
    func matches(_ current: RexPrompt?) -> Bool {
        guard let current, current.agent == agent else { return false }
        return current.text.utf16.elementsEqual(text.utf16)
    }

    // AXValue には会話履歴も含まれる。末尾の入力行と直後のステータスを組で確認する。
    static func parse(_ screen: String) -> RexPrompt? {
        let lines = screen.suffix(32_768).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let index = lines.lastIndex(where: { $0.first == "›" || $0.first == "❯" }) else { return nil }
        let line = lines[index]
        guard line.count == 1 || line.dropFirst().first?.isWhitespace == true else { return nil }
        let tail = lines.dropFirst(index + 1)
        let agent: Agent
        let footer: Int
        if line.first == "›" {
            guard let start = tail.firstIndex(where: { $0.lowercased().hasPrefix("gpt-") && $0.contains("·") }),
                  lines.count - start <= 5 else { return nil }
            agent = .codex
            footer = start
        } else {
            guard let start = tail.firstIndex(where: { $0.hasPrefix("────") }),
                  lines.count - start <= 6,
                  lines.suffix(from: start + 1).contains(where: { line in
                      ["? for shortcuts", "shift+tab to cycle", "Opus ", "Sonnet ", "Haiku "].contains { line.contains($0) }
                  }) else { return nil }
            agent = .claude
            footer = start
        }
        let text = String(line.dropFirst(2)) + lines[(index + 1)..<footer].joined()
        let placeholder = agent == .codex ? text == "Ask Codex to do anything" :
            text.hasPrefix("Try \"") && text.hasSuffix("\"")
        return .init(agent: agent, text: placeholder ? "" : text)
    }
}
