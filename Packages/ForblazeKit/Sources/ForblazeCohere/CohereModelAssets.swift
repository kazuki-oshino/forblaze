import CryptoKit
import Darwin
import Foundation

struct CohereModelAssets: Sendable {
    static let speechCPPFilename = "cohere-transcribe-2.1B-v2.0-Q8_0.gguf"
    static let speechCPPNanoFilename = "cohere-transcribe-456M-v2.0-Q8_0.gguf"
    private struct ModelFile: Sendable {
        let path:String
        let size:Int
        let checksum:String
        init(_ path:String,_ size:Int,_ checksum:String) {
            self.path=path;self.size=size;self.checksum=checksum
        }
    }

    // Neural Engine向けの修正を含むencoder v3・decoder v4。音声認識自体はこのURLに接続しない。
    private static let nanoFiles:[ModelFile]=[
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

    private static let fullFiles:[ModelFile]=[
        .init("cohere_decoder_cache_external_v4.mlmodelc/analytics/coremldata.bin",243,"7814dded2fa1a5524e30dd2e87934ec579a8c0b5fb3341d291a5f90503e48330"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/coremldata.bin",1623,"2461fb31228666b2549d11e941bee7ce44c573ea67d35d9edf1d27d129b615ba"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/metadata.json",13796,"a198213d7a1073798dc459314c8e88659749b090f3caff2efee2b46baefefc1e"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/model.mil",375594,"bd8c92dc04b7ec56b48af6f34590939ac11b424853c1db406d408357d7703394"),
        .init("cohere_decoder_cache_external_v4.mlmodelc/weights/weight.bin",302232128,"d71006f19f7e9cd97f866df295583a691e7613a2de032f30d108628291e433b0"),
        .init("cohere_encoder_v3.mlmodelc/analytics/coremldata.bin",243,"699b1f2afbe09908a18ef8687ef5a1eeb1cee9904fe6cb2a8a703e8e82168c0c"),
        .init("cohere_encoder_v3.mlmodelc/coremldata.bin",758,"cf06615b0fd4142d70ad106540b98c46118774275a802baa4276d3ee1e16df14"),
        .init("cohere_encoder_v3.mlmodelc/metadata.json",3548,"14acc0ede98484a08d9a41ebae8251a156cf6ed187ab6ce73167db42152c5a53"),
        .init("cohere_encoder_v3.mlmodelc/model.mil",2272105,"fa911ab22e2bd70f261a1ed79114acce9f7dea8184dcde4b22316ecec6dcd6c1"),
        .init("cohere_encoder_v3.mlmodelc/weights/weight.bin",3_949_896_320,"60d281eac35b82692881902d0bdb6cb2eeadd0ccd9d56268f69a350f764fac25"),
        .init("vocab.json",322131,"43439bf10b6818ed8df748a119abd0c8bd8d4d783baf5fa470d3a16903311076"),
    ]

    let directory:URL
    private let remote:URL
    private let files:[ModelFile]

    static let haas = CohereModelAssets(
        subpath: "third-intelligence/Haas-ja-v1.5-CoreML/resolve/d94a9ea278fe0b23d2e4fcc3c4d5e11d547ee061/Haas-ja-v1.5-fp16/",
        name: "Haas-ja-v1.5-fp16", files: [
            .init("config.json",916,"49a2d989a6e4175513d5714c42ea52c493e2527f946227c92415b1d968b27841"),
            .init("decoder.bin",25019004,"204b6001f3b2e7b7bd0e1092f74b2ce65eac72ba6fb7016ea93a9c59aa74a02a"),
            .init("encoder.mlpackage/Data/com.apple.CoreML/model.mlmodel",4270166,"d19a17a376bfe932cb9667c9bdeda18fd4c4456f271e476f70c021e78a987309"),
            .init("encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin",1268065344,"90a686077c009938e203f5c48f3b6889a4b8922805c7f08adc184f615783c4d1"),
            .init("encoder.mlpackage/Manifest.json",617,"2fdbb8a16fbdd4e4784342cb1e449ecc98b0f4fa7f3d9b66039597a2305b2d95"),
            .init("mel_filterbank.f32",131584,"eb5cf9eb93b8038062ebc849b14ec85098abe1c915bc22262be8ad336bcf563a"),
            .init("mel_window.f32",1600,"6a66c2c694505b41b8987c4885a618e1a32612b43a4935a208a3c9c956b22d02"),
            .init("tokenizer.json",405686,"84b89b105a1fad5df41331da14326f3edb80ecb9970a9bda5f1892b5c278a832"),
            .init("vocab.json",23661,"156c91933e9297a962ace483cf6a82af744e973c68ed6087b9b283ea0ed5c0d0"),
        ])

    init(_ variant:CohereModel.Variant) {
        let subpath:String
        let name:String
        let files:[ModelFile]
        switch variant {
        case .nano:
            subpath="FluidInference/cohere-transcribe-2.0-nano-coreml/resolve/98f452ae43451bd13c66d9a9ef697f439c5e8a61/q8/"
            name="CohereNano-v3-v4"
            files=Self.nanoFiles
        case .full:
            subpath="FluidInference/cohere-transcribe-2.0-coreml/resolve/ac0591f6573091690500983ac4645e098f51cecc/f16/"
            name="CohereFull-v3-v4"
            files=Self.fullFiles
        case .speechCPP:
            subpath="sakasegawa/cohere-transcribe-2.0-GGUF/resolve/2216e3e003943341daeebb0bdcd82cf9f749c188/"
            name="CohereSpeechCPP-v0.15.0-Q8"
            files=[.init(Self.speechCPPFilename,2_294_619_296,"1c4cd29d85424305b0f9b0b16b730a153e36fd0dd80f1e66a0f2f120c31caf7a")]
        case .speechCPPNano:
            subpath="sakasegawa/cohere-transcribe-2.0-nano-GGUF/resolve/4155e4a616703c5ca9c62e75b3fb73c12abaaecf/"
            name="CohereSpeechCPPNano-v0.15.0-Q8"
            files=[.init(Self.speechCPPNanoFilename,493_259_520,"5c697c255404e2dfc006c96500d34db677f2c750172065f5ff1ff3ce982fc672")]
        }
        self.init(subpath: subpath, name: name, files: files)
    }

    private init(subpath: String, name: String, files: [ModelFile]) {
        self.files = files
        remote=URL(string:"https://huggingface.co/"+subpath)!
        directory=FileManager.default.homeDirectoryForCurrentUser
            .appending(path:"Library/Application Support/forblaze/Models/"+name,directoryHint:.isDirectory)
    }

    var installed:Bool {
        files.allSatisfy { file in
            Self.size(of:directory.appending(path:file.path))==file.size
        }
    }

    private static func size(of url:URL) -> Int? {
        let values=try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey])
        return values?.isRegularFile == true ? values?.fileSize : nil
    }

    @concurrent func download(progress:@Sendable (Double) async -> Void) async throws {
        let manager=FileManager.default
        let parent=directory.deletingLastPathComponent()
        let stage=parent.appending(path:"."+directory.lastPathComponent+"-download",directoryHint:.isDirectory)
        try manager.createDirectory(at:parent,withIntermediateDirectories:true)
        let lockURL=stage.appendingPathExtension("lock")
        let lock=open(lockURL.path,O_CREAT|O_RDWR,S_IRUSR|S_IWUSR)
        guard lock>=0 else {throw CocoaError(.fileWriteUnknown)}
        defer {_=close(lock)}
        guard flock(lock,LOCK_EX|LOCK_NB)==0 else {throw CocoaError(.fileWriteUnknown)}
        try manager.createDirectory(at:stage,withIntermediateDirectories:true)

        let session=URLSession(configuration:.ephemeral)
        defer {session.finishTasksAndInvalidate()}
        let total=Double(files.reduce(0) {$0+$1.size})
        var completed=0
        for file in files {
            try Task.checkCancellation()
            let target=stage.appending(path:file.path)
            let url=remote.appending(path:file.path)
            try manager.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
            if Self.size(of:target) != file.size {
                if file.size>512_000_000 {
                    let before=completed
                    try await Self.downloadRanges(from:url,to:target,size:file.size,using:session) { bytes in
                        await progress(Double(before+bytes)/total)
                    }
                } else {
                    let (temp,response)=try await session.download(from:url)
                    defer {try? manager.removeItem(at:temp)}
                    guard let http=response as? HTTPURLResponse,http.statusCode==200,
                          Self.size(of:temp)==file.size else {throw URLError(.cannotDecodeContentData)}
                    if manager.fileExists(atPath:target.path) {try manager.removeItem(at:target)}
                    try manager.moveItem(at:temp,to:target)
                }
            }
            guard try Self.checksum(target)==file.checksum else {
                try? manager.removeItem(at:target)
                throw URLError(.cannotDecodeContentData)
            }
            completed+=file.size
            await progress(Double(completed)/total)
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath:directory.path) { _=try manager.replaceItemAt(directory,withItemAt:stage) }
        else {try manager.moveItem(at:stage,to:directory)}
    }

    private static func downloadRanges(from url:URL,to target:URL,size:Int,using session:URLSession,
                                       progress:@Sendable (Int) async -> Void) async throws {
        let manager=FileManager.default
        let chunkSize=32*1024*1024
        var offset=Self.size(of:target) ?? 0
        if offset==0 || offset>size {
            guard manager.createFile(atPath:target.path,contents:nil) else {throw CocoaError(.fileWriteUnknown)}
            offset=0
        }
        let file=try FileHandle(forWritingTo:target)
        defer {try? file.close()}
        try file.seek(toOffset:UInt64(offset))
        await progress(offset)
        while offset<size {
            try Task.checkCancellation()
            let end=min(offset+chunkSize,size)-1
            // 取得済みの範囲はディスクに残し、再試行では続きのバイトから取得する。
            var components=URLComponents(url:url,resolvingAgainstBaseURL:false)!
            components.queryItems=[.init(name:"part",value:String(offset))]
            var request=URLRequest(url:components.url!)
            request.setValue("bytes=\(offset)-\(end)",forHTTPHeaderField:"Range")
            let (temp,response)=try await session.download(for:request)
            defer {try? manager.removeItem(at:temp)}
            guard let http=response as? HTTPURLResponse,http.statusCode==206,
                  http.value(forHTTPHeaderField:"Content-Range")=="bytes \(offset)-\(end)/\(size)",
                  Self.size(of:temp)==end-offset+1 else {throw URLError(.cannotDecodeContentData)}
            let input=try FileHandle(forReadingFrom:temp)
            defer {try? input.close()}
            while let data=try input.read(upToCount:1_048_576),!data.isEmpty {
                try Task.checkCancellation()
                try file.write(contentsOf:data)
            }
            offset=end+1
            await progress(offset)
        }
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
