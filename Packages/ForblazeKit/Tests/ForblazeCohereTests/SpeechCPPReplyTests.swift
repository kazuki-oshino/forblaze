import Foundation
import Testing
@testable import ForblazeCohere

struct SpeechCPPReplyTests {
    @Test func returnsOnlyCompletedTextFromTheCurrentRequest() throws {
        let decoder=JSONDecoder()
        let complete=Data(#"{"type":"end","id":"turn","text":" 確定文です。 ","stop":"complete"}"#.utf8)
        let reply=try decoder.decode(SpeechCPPReply.self,from:complete)
        #expect(try reply.confirmedText(request:"turn")=="確定文です。")
        #expect(throws:CocoaError.self) {try reply.confirmedText(request:"older-turn")}

        for stop in ["model_limit","cancelled"] {
            let incomplete=Data(#"{"type":"end","id":"turn","text":"未確定","stop":"\#(stop)"}"#.utf8)
            let result=try decoder.decode(SpeechCPPReply.self,from:incomplete)
            #expect(throws:CocoaError.self) {try result.confirmedText(request:"turn")}
        }
    }
}
