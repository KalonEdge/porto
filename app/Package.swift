// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "Porto",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Porto",
            resources: [.process("Resources")]
        ),
        .testTarget(name: "PortoTests", dependencies: ["Porto"]),
    ]
)
