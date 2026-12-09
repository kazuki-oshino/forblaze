import Testing
import AVFoundation
import ForblazeCore
@testable import ForblazeMacOS
struct AudioConversionTests {
    @Test(arguments:[48000.0,44100.0,16000.0],[1,2])
    func finishingPreservesTheAcceptedAudioDurationAndRunsOnlyOnce(inputRate:Double,channels:Int) async throws {
        let format=try #require(AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false))
        let inputCount=Int(inputRate/10)
        for chunkSize in [32,4096] {
            let converter=try AudioConversion(target:AudioFormatDescription(format))
            var convertedFrames=0
            for offset in stride(from:0,to:inputCount,by:chunkSize) {
                let samples=Array(repeating:Float(0.1),count:min(chunkSize,inputCount-offset))
                if let output=try await converter.convert(.init(sampleRate:inputRate,channels:Array(repeating:samples,count:channels))) {
                    let buffer=output.buffer
                    #expect(buffer.format == format)
                    convertedFrames+=Int(buffer.frameLength)
                }
            }
            for output in try await converter.finish() {
                let buffer=output.buffer
                #expect(buffer.format == format)
                convertedFrames+=Int(buffer.frameLength)
            }
            #expect(convertedFrames==1600)
            #expect(try await converter.finish().isEmpty)
            await #expect(throws:SessionFailure.audioDevice) {
                _=try await converter.convert(.init(sampleRate:inputRate,channels:[[0.1]]))
            }
        }
    }

    @Test func finishingBeforeAnyAudioHasNoOutput() async throws {
        let format=try #require(AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false))
        let converter=try AudioConversion(target:AudioFormatDescription(format))
        #expect(try await converter.finish().isEmpty)
        #expect(try await converter.finish().isEmpty)
    }

    @Test func convertsSamplesAndRejectsDeviceFormatChange() async throws {
        let format=AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false)!
        let converter=try AudioConversion(target:AudioFormatDescription(format))
        let samples=Array(repeating:Float(0.1),count:4096)
        let output=try await converter.convert(AudioSamples(sampleRate:48000,channels:[samples]))
        #expect(output?.buffer.format == format)
        #expect((output?.buffer.frameLength ?? 0)>0)
        await #expect(throws:SessionFailure.audioDevice) {
            _=try await converter.convert(AudioSamples(sampleRate:48000,channels:[samples,samples]))
        }
        await #expect(throws:SessionFailure.audioDevice) {
            _=try await converter.convert(AudioSamples(sampleRate:44100,channels:[samples]))
        }
        await #expect(throws:SessionFailure.audioDevice) {
            _=try await converter.convert(AudioSamples(sampleRate:0,channels:[[]]))
        }
    }
}
