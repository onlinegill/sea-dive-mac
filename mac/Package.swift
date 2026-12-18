// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SeaDive",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SeaDive"),
        .testTarget(name: "SeaDiveTests", dependencies: ["SeaDive"])
    ]
)
