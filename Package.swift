// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "a-watcher",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "a-watcher", targets: ["WatcherApp"]),
        .executable(name: "watcherctl", targets: ["WatcherCLI"]),
        .executable(name: "watcher-checks", targets: ["WatcherChecks"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3"),
        // Official libzstd, decoder sources only, for DeepSeek Harness session logs.
        .target(name: "CZstd", exclude: ["LICENSE", "VERSION"],
                cSettings: [.define("ZSTD_DISABLE_ASM", to: "1"), .define("ZSTD_LEGACY_SUPPORT", to: "0"),
                            .define("DEBUGLEVEL", to: "0")]),
        .target(name: "WatcherCore", dependencies: ["CSQLite", "CZstd"]),
        .executableTarget(name: "WatcherApp", dependencies: ["WatcherCore", .product(name: "Sparkle", package: "Sparkle")],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .executableTarget(name: "WatcherCLI", dependencies: ["WatcherCore"]),
        .executableTarget(name: "WatcherChecks", dependencies: ["WatcherCore"], path: "Tests/WatcherCoreTests")
    ]
)
