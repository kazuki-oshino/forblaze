import ForblazeApplication
import ForblazeCore

struct ApplePreviewTranscript {
    enum Source:Sendable {case dictation,fast}

    let segment:SegmentID
    private(set) var source:Source?
    private var prefix=""

    init(segment:SegmentID) {self.segment=segment}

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
        let text=prefix+result.text
        guard text.count<=RetentionLimits.recordingCharacters else {return nil}
        if result.isFinal {prefix=text}
        return .init(session:result.session,segment:segment,range:.init(0,result.range.end),
                     text:text,isFinal:false,emittedAt:result.emittedAt)
    }
}
