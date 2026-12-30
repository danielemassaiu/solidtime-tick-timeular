// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Tick",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(name: "TickCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "Tick", dependencies: ["TickCore"]),
        .testTarget(name: "TickCoreTests", dependencies: ["TickCore"]),
    ]
)
