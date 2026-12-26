// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "QueryMac",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "QueryCore"),
        .executableTarget(name: "QueryMac", dependencies: ["QueryCore"]),
        .executableTarget(name: "querycheck", dependencies: ["QueryCore"]),
    ]
)
