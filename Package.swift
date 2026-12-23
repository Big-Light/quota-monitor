// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuotaMonitor",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "QuotaMonitor", targets: ["QuotaMonitor"])],
    targets: [
        .target(name: "QuotaCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "QuotaMonitor", dependencies: ["QuotaCore"]),
        .testTarget(name: "QuotaCoreTests", dependencies: ["QuotaCore"])
    ]
)
