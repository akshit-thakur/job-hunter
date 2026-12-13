// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "JobHunter",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "JobHunter", targets: ["JobHunter"])],
    targets: [
        .executableTarget(name: "JobHunter", path: "Sources/JobHunter", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "NativeMessagingHost", path: "Sources/NativeMessagingHost"),
        .testTarget(name: "JobHunterTests", dependencies: ["JobHunter"], path: "Tests/JobHunterTests")
    ]
)
