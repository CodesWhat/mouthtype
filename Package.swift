// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Mouthtype",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MouthtypeCore", targets: ["MouthtypeCore"]),
        .executable(name: "mouthtype-bench", targets: ["mouthtype-bench"]),
        .executable(name: "Mouthtype", targets: ["Mouthtype"]),
        .executable(name: "mouthtype-fn-guard", targets: ["mouthtype-fn-guard"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio", from: "0.18.8"),
        .package(url: "https://github.com/argmaxinc/WhisperKit", from: "1.2.0"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", from: "3.33.0", traits: []),
        .package(url: "https://github.com/huggingface/swift-huggingface", from: "1.0.2"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.4.0"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.1"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        .target(
            name: "MouthtypeCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            resources: [.copy("Resources/ModelManifest.json")]
        ),
        .target(name: "FnRemapKit"),
        .executableTarget(name: "mouthtype-fn-guard", dependencies: ["FnRemapKit"]),
        .target(
            name: "MouthtypeMac",
            dependencies: ["MouthtypeCore", "FnRemapKit", .product(name: "Sparkle", package: "Sparkle")],
            resources: [.copy("Resources/Pill"), .copy("Resources/MenuBar"), .copy("Resources/Fonts"), .copy("Resources/Sounds"), .copy("Resources/Settings")]
        ),
        .executableTarget(
            name: "Mouthtype",
            dependencies: ["MouthtypeMac"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(
            name: "mouthtype-bench",
            dependencies: [
                "MouthtypeCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            exclude: ["Fixtures/normalization-cases.json"],
            resources: [.copy("Fixtures/cleanup-cases.json"), .copy("Fixtures/smart-cases.json")]
        ),
        // Shared by the test targets and part of no product.
        .target(name: "MouthtypeTestSupport", path: "Tests/TestSupport"),
        .testTarget(
            name: "MouthtypeCoreTests",
            dependencies: ["MouthtypeCore", "mouthtype-bench", "MouthtypeTestSupport"],
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "FnRemapKitTests",
            dependencies: ["FnRemapKit"]
        ),
        .testTarget(
            name: "MouthtypeMacTests",
            dependencies: ["MouthtypeMac", "MouthtypeTestSupport"],
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "MouthtypeSettingsUITests",
            dependencies: ["MouthtypeMac", "MouthtypeTestSupport"]
        ),
    ]
)
