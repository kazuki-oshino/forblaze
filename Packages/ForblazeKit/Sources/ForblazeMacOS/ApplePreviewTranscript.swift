import ForblazeApplication
import ForblazeCore

struct ApplePreviewTranscript {
    let segment:SegmentID
    private var prefix=""

    init(segment:SegmentID) {self.segment=segment}

    mutating func append(_ result:RecognitionResult) -> RecognitionResult? {
        let text=prefix+result.text
        guard text.count<=RetentionLimits.segmentCharacters else {return nil}
        if result.isFinal {prefix=text}
        return .init(session:result.session,segment:segment,range:.init(0,result.range.end),
                     text:text,isFinal:false,emittedAt:result.emittedAt)
    }
}
