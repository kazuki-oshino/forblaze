// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "ForblazeKit",
    platforms: [.macOS("26.0")],
    products: ["ForblazeCore", "ForblazeApplication", "ForblazeMacOS", "ForblazeCohere"].map { .library(name: $0, targets: [$0]) },
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "4f2da071b5c4d2fd948676163fb55a4a78e5de3c", traits: [])
    ],
    targets: [
        .target(name: "ForblazeCore"),
        .target(name: "ForblazeApplication", dependencies: ["ForblazeCore"]),
        .target(name: "ForblazeMacOS", dependencies: ["ForblazeApplication", "ForblazeCore"]),
        // Haas-ASR b4c7a4f の Swift ライブラリ。上流と同じ言語モードで分離する。
        .target(name: "HaasCoreML", resources: [.copy("PrivacyInfo.xcprivacy")], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "ForblazeCohere", dependencies: ["ForblazeApplication", "HaasCoreML", .product(name: "FluidAudio", package: "FluidAudio")]),
        .target(name: "ForblazeTestSupport", path: "Tests/Support"),
        .testTarget(name: "ForblazeCoreTests", dependencies: ["ForblazeCore", "ForblazeTestSupport"]),
        .testTarget(name: "ForblazeApplicationTests", dependencies: ["ForblazeApplication", "ForblazeCore", "ForblazeTestSupport"]),
        .testTarget(name: "ForblazeCohereTests", dependencies: ["ForblazeCohere"]),
        .testTarget(name: "ForblazeMacOSTests", dependencies: ["ForblazeMacOS", "ForblazeApplication", "ForblazeCore", "ForblazeTestSupport"])
    ], swiftLanguageModes: [.v6])
