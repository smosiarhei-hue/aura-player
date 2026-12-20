// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LiquidMix",
    platforms: [
        .iOS("18.0"),
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "LiquidMix",
            targets: ["LiquidMix"]
        )
    ],
    targets: [
        .binaryTarget(
            name: "onnxruntime",
            url: "https://github.com/smosiarhei-hue/aura-player/releases/download/liquidmix-models-v4/onnxruntime.xcframework.zip",
            checksum: "339162cb352a4220321548b8387bc753e1b845633106c8c9cb9791ef2668b65e"
        ),
        .target(
            name: "LiquidMixOrtC",
            dependencies: ["onnxruntime"],
            path: "Sources/LiquidMixOrtC",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedLibrary("z"),
                .linkedLibrary("sqlite3"),
                .linkedFramework("CoreML"),
                .linkedFramework("Foundation")
            ]
        ),
        .target(
            name: "LiquidMix",
            dependencies: ["LiquidMixOrtC"],
            path: "Sources/LiquidMix",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation")
            ]
        )
    ]
)
