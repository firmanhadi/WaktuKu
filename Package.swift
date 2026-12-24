// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "WaktuKu",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "WaktuKuCore"),
        .executableTarget(name: "WaktuKu", dependencies: ["WaktuKuCore"]),
        .testTarget(name: "WaktuKuCoreTests", dependencies: ["WaktuKuCore"]),
    ]
)
