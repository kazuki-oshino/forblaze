/// 1回の録音につき1回呼ぶ。音声は16 kHzのモノラル、途中結果は先頭からの全文。
public protocol StreamingRecognizer: Sendable {
    func recognize(_ audio: AsyncThrowingStream<[Float], Error>, terms: [String],
                   preview: @Sendable (String, Int) async -> Void) async throws -> String
}
