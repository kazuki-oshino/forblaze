import Foundation
import Testing
@testable import ForblazeCohere

struct SpeechCPPRecognizerTests {
    @Test(.timeLimit(.minutes(1))) func receivesTwoResultsFromOneWorker() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "speech")
        let script = #"""
        #!/bin/sh
        printf '{"type":"ready","protocol":4}\n'
        turn=0
        while IFS= read -r line; do
            case "$line" in
                *'"type":"transcribe"'*)
                    id=$(printf '%s\n' "$line" | /usr/bin/sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
                    turn=$((turn + 1))
                    printf '{"type":"progress","id":"%s","done":0.5}\n' "$id"
                    printf '{"type":"end","id":"%s","text":"%s回目","stop":"complete"}\n' "$id" "$turn"
                    ;;
            esac
        done
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let recognizer = SpeechCPPRecognizer(executable: executable)
        try await recognizer.load(from: directory)
        do {
            #expect(try await recognizer.transcribe([0, 0]) == "")
            #expect(try await recognizer.transcribe([0.5, -0.5]) == "1回目")
            #expect(try await recognizer.transcribe([0.5, -0.5]) == "2回目")
        } catch {
            await recognizer.close()
            throw error
        }
        await recognizer.close()
    }
}
