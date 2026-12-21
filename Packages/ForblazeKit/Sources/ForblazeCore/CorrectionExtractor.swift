import Foundation

/// 確定した区間内で、一つの短い日本語表記を英字の名前に直した場合だけを扱う。
public enum CorrectionExtractor {
    public static func extract(from original: String, to edited: String) -> DictionaryRule? {
        guard original != edited, edited.count <= RetentionLimits.recordingCharacters,
              !containsSensitiveContext(original), !containsSensitiveContext(edited) else { return nil }

        var before = original[...], after = edited[...]
        while let first = before.first, first == after.first {
            before.removeFirst()
            after.removeFirst()
        }
        while let last = before.last, last == after.last {
            before.removeLast()
            after.removeLast()
        }
        guard !before.isEmpty, !after.isEmpty else { return nil }

        let left = original[..<before.startIndex]
        let right = original[before.endIndex...]
        let prefix = left.reversed().prefix(while: isLatin).reversed()
        let suffix = right.prefix(while: isLatin)
        guard isBoundary(left.dropLast(prefix.count).last), isBoundary(right.dropFirst(suffix.count).first) else { return nil }
        let source = String(prefix) + before + suffix
        let replacement = String(prefix) + after + suffix
        guard (2...24).contains(source.count), (3...24).contains(replacement.count),
              replacement.allSatisfy(isLatin),
              source.wholeMatch(of: /[A-Za-zァ-ヺー]*[ァ-ヺ][A-Za-zァ-ヺー]*|[一-鿿][一-鿿々ぁ-ん]*[一-鿿]/) != nil
        else { return nil }
        return DictionaryRule(source: String(source), replacement: String(replacement))
    }

    private static func isLatin(_ character: Character) -> Bool {
        character.isASCII && character.isLetter
    }

    private static func isBoundary(_ character: Character?) -> Bool {
        guard let character else { return true }
        return character.isWhitespace || "、。！？「」『』（）【】・(),!?".contains(character)
            || ("ぁ"..."ん").contains(character) || ("一"..."鿿").contains(character)
    }

    private static func containsSensitiveContext(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["@", "＠", "://", "www.", "パスワード", "暗証番号", "認証コード", "トークン",
                "apiキー", "api key", "api_key", "password", "secret", "token"].contains { lower.contains($0) }
    }
}
