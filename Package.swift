// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Roundtable",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "RoundtableCore"),
        .executableTarget(name: "Roundtable", dependencies: ["RoundtableCore"]),
        .executableTarget(name: "EngineCheck", dependencies: ["RoundtableCore"]),
    ]
)
