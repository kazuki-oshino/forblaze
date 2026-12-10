import Foundation
import Testing
@testable import ForblazeCohere

struct SpeechCPPRecognizerTests {
    @Test(.timeLimit(.minutes(1)), arguments:["cohere-transcribe-2.1B-v2.0-Q8_0.gguf","cohere-transcribe-456M-v2.0-Q8_0.gguf"])
    func switchesTranscriptModeWithinOneWorker(modelFilename:String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "speech")
        let script = #"""
        #!/bin/sh
        test -f "$2" || exit 1
        printf '{"type":"ready","protocol":4}\n'
        turn=0
        while IFS= read -r line; do
            case "$line" in
                *'"type":"transcribe"'*)
                    id=$(printf '%s\n' "$line" | /usr/bin/sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
                    mode=$(printf '%s\n' "$line" | /usr/bin/sed -n 's/.*"transcript_mode":"\([^"]*\)".*/\1/p')
                    turn=$((turn + 1))
                    printf '{"type":"progress","id":"%s","done":0.5}\n' "$id"
                    printf '{"type":"end","id":"%s","text":"%s回目 %s","stop":"complete"}\n' "$id" "$turn" "$mode"
                    ;;
            esac
        done
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data().write(to:directory.appending(path:modelFilename))
        let recognizer = SpeechCPPRecognizer(executable:executable,modelFilename:modelFilename)
        try await recognizer.load(from: directory)
        do {
            #expect(try await recognizer.transcribe([0, 0]) == "")
            #expect(try await recognizer.transcribe([0.5, -0.5]) == "1回目 verbatim")
            #expect(try await recognizer.transcribe([0.5, -0.5], clean: true) == "2回目 clean")
            #expect(try await recognizer.transcribe([0.5, -0.5]) == "3回目 verbatim")
        } catch {
            await recognizer.close()
            throw error
        }
        await recognizer.close()
    }
}
