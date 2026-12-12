import ForblazeCore

/// 再認識の本文は使わず、先読みの末尾と次の発話の先頭を照合して記号だけを選ぶ。
enum CohereBoundary {
    private static let width = 4

    static func canCheck(_ text: String) -> Bool {
        guard let mark = text.last, "。?？".contains(mark) else { return false }
        let left = text.dropLast().suffix(width)
        return isAnchor(left) && left.contains { !$0.isASCII }
    }

    static func replacement(_ first: String, _ second: String, context: String) -> PunctuationChoice? {
        let right = second.prefix(width)
        guard canCheck(first), isAnchor(right), context.count <= RetentionLimits.segmentCharacters else { return nil }
        let left = first.dropLast().suffix(width)
        let matches = context.indices.filter { context[$0...].hasPrefix(left) }
        guard matches.count == 1, let index = matches.first else { return nil }
        let following = context[index...].dropFirst(width)
        if following.hasPrefix(right) { return PunctuationChoice.none }
        if following.first == "、", following.dropFirst().hasPrefix(right) { return .comma }
        return nil
    }

    private static func isAnchor(_ text: Substring) -> Bool {
        text.count == width && text.allSatisfy { $0.isLetter || $0.isNumber }
    }
}
