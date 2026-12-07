// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StarPauseMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "StarPauseCore", targets: ["StarPauseCore"]),
        .executable(name: "starpause-daemon", targets: ["StarPauseDaemon"]),
        .executable(name: "StarPauseApp", targets: ["StarPauseApp"])
    ],
    targets: [
        .target(
            name: "StarPauseCore",
            path: "Sources/StarPauseCore"
        ),
        .executableTarget(
            name: "StarPauseDaemon",
            dependencies: ["StarPauseCore"],
            path: "Sources/StarPauseDaemon"
        ),
        .executableTarget(
            name: "StarPauseApp",
            dependencies: ["StarPauseCore"],
            path: "Sources/StarPauseApp"
        ),
        .testTarget(
            name: "StarPauseCoreTests",
            dependencies: ["StarPauseCore"],
            path: "Tests/StarPauseCoreTests"
        )
    ]
)
