import CryptoKit
import Foundation

struct CohereNanoAssets: Sendable {
    private struct ModelFile: Sendable {
        let path:String
        let size:Int
        let checksum:String
        init(_ path:String,_ size:Int,_ checksum:String) {
            self.path=path;self.size=size;self.checksum=checksum
        }
    }

    // Neural Engine向けの修正を含むencoder v3・decoder v4。音声認識自体はこのURLに接続しない。
    private static let revision="98f452ae43451bd13c66d9a9ef697f439c5e8a61"
    private static let remote=URL(string:"https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml/resolve/"+revision+"/q8/")!
    private static let files:[ModelFile]=[
        .init("cohere_decoder_cache_external_v4.mlmodelc/analytics/coremldata.bin",243,"a41164899ccfa5303fe62d87796f4bf5df43bb415d72abc46f7b88c8b9d0cb08"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/coremldata.bin",1127,"00c43be36ed504cc3a3b32c1e7b16e8ed41c9d8e55fdcf4a16f7def5a191cbba"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/metadata.json",8703,"75d4b5b4eaa8b5f590ec34092cb14fbf9b48de09f726930c09ddceb14c357008"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/model.mil",193766,"e01bc229146924fb5a8f5aa72f104dfd263ebe360189cc4a99815296ce29d386"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/weights/weight.bin",167981120,"466109cd7329c4c821a9dcd6fe100280aa07a64c7f2882a40788243d6403417f"),
        .init("cohere_encoder_v3.mlmodelc/analytics/coremldata.bin",243,"c467108ec9242bedfdc18019cd433fd7af1aeaeee579b1ca7282f7cb78cc0287"),
        .init("cohere_encoder_v3.mlmodelc/coremldata.bin",758,"a8a91233101c67e7cf5b20651960075b78cb84ddfefe5ddcbf2ff364c1505192"),
        .init("cohere_encoder_v3.mlmodelc/metadata.json",3600,"35483b73da322692e7900ed793e8aa8430a89da6bc436f021fee4d32a2e4a5ab"),
        .init("cohere_encoder_v3.mlmodelc/model.mil",1276775,"f3e39a468d1056b3aaab655dc1d4a56fc51052c50f5ca75c647e4e72e7b1461a"),
        .init("cohere_encoder_v3.mlmodelc/weights/weight.bin",359977728,"6c7432dab450c7ada136c3b7efaceaac68cbddfba32c0cf664b07e79c8229475"),
        .init("vocab.json",322131,"43439bf10b6818ed8df748a119abd0c8bd8d4d783baf5fa470d3a16903311076"),
    ]

    let directory:URL
    init() {
        directory=FileManager.default.homeDirectoryForCurrentUser
            .appending(path:"Library/Application Support/forblaze/Models/CohereNano-v3-v4",directoryHint:.isDirectory)
    }

    var installed:Bool {Self.isComplete(directory)}

    private static func isComplete(_ directory:URL) -> Bool {
        files.allSatisfy {file in
            let values=try? directory.appending(path:file.path).resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey])
            return values?.isRegularFile == true && values?.fileSize == file.size
        }
    }

    @concurrent func download() async throws {
        let manager=FileManager.default
        let parent=directory.deletingLastPathComponent()
        let stage=parent.appending(path:".cohere-nano-"+UUID().uuidString,directoryHint:.isDirectory)
        try manager.createDirectory(at:stage,withIntermediateDirectories:true)
        defer {try? manager.removeItem(at:stage)}
        let session=URLSession(configuration:.ephemeral)
        defer {session.finishTasksAndInvalidate()}
        for file in Self.files {
            try Task.checkCancellation()
            let url=Self.remote.appending(path:file.path)
            let (temp,response)=try await session.download(from:url)
            defer {try? manager.removeItem(at:temp)}
            guard let http=response as? HTTPURLResponse,200..<300 ~= http.statusCode,
                  try temp.resourceValues(forKeys:[.fileSizeKey]).fileSize == file.size,
                  try Self.checksum(temp)==file.checksum
            else {throw URLError(.cannotDecodeContentData)}
            let target=stage.appending(path:file.path)
            try manager.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
            try manager.moveItem(at:temp,to:target)
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath:directory.path) { _=try manager.replaceItemAt(directory,withItemAt:stage) }
        else {try manager.moveItem(at:stage,to:directory)}
    }

    private static func checksum(_ url:URL) throws -> String {
        let handle=try FileHandle(forReadingFrom:url)
        defer {try? handle.close()}
        var hash=SHA256()
        while let data=try handle.read(upToCount:1_048_576),!data.isEmpty {
            try Task.checkCancellation()
            hash.update(data:data)
        }
        return hash.finalize().map {String(format:"%02x",$0)}.joined()
    }
}
