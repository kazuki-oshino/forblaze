import ForblazeApplication
import ForblazeCore

struct ApplePreviewTranscript {
    enum Source:Sendable {case dictation,fast}

    let segment:SegmentID
    private(set) var source:Source?
    private var prefix=""

    private var timeline: PreviewTimeline?

    init(segment:SegmentID, acceptsPrefixes: Bool = false) {
        self.segment=segment
        if acceptsPrefixes { timeline = PreviewTimeline() }
    }

    mutating func confirm(_ text: String, through end: Double, session: SessionID, at time: Duration) -> RecognitionResult? {
        timeline?.confirm(text, through: end)
        return timeline?.snapshot(session: session, segment: segment, at: time)
    }

    mutating func append(_ result:RecognitionResult,from source:Source) -> RecognitionResult? {
        if let selected=self.source {
            guard selected==source else {return nil}
        } else {
            guard result.text.contains(where:{$0.isLetter || $0.isNumber}) else {return nil}
        }
        guard let value=append(result) else {return nil}
        self.source=source
        return value
    }

    mutating func append(_ result:RecognitionResult) -> RecognitionResult? {
        if timeline != nil {
            guard timeline?.update(result) == true else { return nil }
            return timeline?.snapshot(session: result.session, segment: segment, at: result.emittedAt)
        }
        let text=prefix+result.text
        guard text.count<=RetentionLimits.recordingCharacters else {return nil}
        if result.isFinal {prefix=text}
        return .init(session:result.session,segment:segment,range:.init(0,result.range.end),
                     text:text,isFinal:false,emittedAt:result.emittedAt)
    }
}

/// Cohere の推論中に届いた Apple の次の発話は、先読み後も残す。
private struct PreviewTimeline {
    private var confirmed = ""
    private var boundary: Double = 0
    private var phrases: [RecognitionResult] = []

    mutating func update(_ result: RecognitionResult) -> Bool {
        guard result.range.start >= boundary else { return false }
        if phrases.last?.segment == result.segment { phrases.removeLast() }
        phrases.append(result)
        return true
    }

    mutating func confirm(_ text: String, through end: Double) {
        confirmed = text
        boundary = end
        // 境界をまたぐ認識結果は文字単位で分割できない。次の確定時にまとめて反映する。
        phrases.removeAll { $0.range.start < end }
    }

    func snapshot(session: SessionID, segment: SegmentID, at time: Duration?) -> RecognitionResult? {
        let text = CohereFinalizer.join(confirmed, phrases.map(\.text).joined())
        guard text.count <= RetentionLimits.recordingCharacters else { return nil }
        return .init(session: session, segment: segment, range: .init(0, phrases.last?.range.end ?? boundary),
                     text: text, isFinal: false, emittedAt: time)
    }
}
