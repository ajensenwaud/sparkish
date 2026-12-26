// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sparkish",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Sparkish", targets: ["Sparkish"]),
        .library(name: "SparkishCore", targets: ["SparkishCore"]),
    ],
    targets: [
        .target(
            name: "SparkishCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "Sparkish",
            dependencies: ["SparkishCore"]
        ),
        .testTarget(
            name: "SparkishCoreTests",
            dependencies: ["SparkishCore"]
        ),
    ]
)
