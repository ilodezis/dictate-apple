// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Dictate",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "DictateCore", resources: [.process("Resources")]),
        .executableTarget(name: "Dictate", dependencies: ["DictateCore"]),
        .testTarget(name: "DictateCoreTests", dependencies: ["DictateCore"]),
    ],
    swiftLanguageModes: [.v5]
)
