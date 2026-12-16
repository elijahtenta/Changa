// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Changa",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "ChangaCore"),
        .executableTarget(name: "Changa", dependencies: ["ChangaCore"]),
        .testTarget(name: "ChangaCoreTests", dependencies: ["ChangaCore"]),
    ]
)
