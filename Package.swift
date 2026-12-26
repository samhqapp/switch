// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "AIManager",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AIManagerCore", targets: ["AIManagerCore"]),
        .library(name: "SwitchAppModel", targets: ["SwitchAppModel"]),
        .executable(name: "ai-manager", targets: ["AIManagerTUI"]),
        .executable(name: "AIManager", targets: ["AIManagerMacGUI"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/samhqapp/samhq-telemetry-swift",
            .upToNextMinor(from: "0.3.8")
        ),
        .package(url: "https://github.com/samhqapp/sam-permissions.git", exact: "0.3.6"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "packages/core/Sources/CSQLite"),
        .systemLibrary(name: "CZstd", path: "packages/core/Sources/c_zstd", providers: [.brew(["zstd"])]),
        .target(
            name: "AIManagerCore",
            dependencies: ["CSQLite", "CZstd"],
            path: "packages/core/Sources/AIManagerCore",
            // Ship a self-contained app and CLI without a runtime dependency on Homebrew.
            linkerSettings: [.unsafeFlags(["/opt/homebrew/opt/zstd/lib/libzstd.a"])]
        ),
        .target(
            name: "SwitchAppModel",
            dependencies: ["AIManagerCore"],
            path: "packages/app-model/Sources/SwitchAppModel"
        ),
        .executableTarget(
            name: "AIManagerTUI",
            dependencies: ["AIManagerCore", "SwitchAppModel"],
            path: "packages/tui/Sources/AIManagerTUI"
        ),
        .executableTarget(
            name: "AIManagerMacGUI",
            dependencies: [
                "AIManagerCore",
                "SwitchAppModel",
                .product(name: "IndieCrumbCore", package: "samhq-telemetry-swift"),
                .product(name: "IndieCrumbCrash", package: "samhq-telemetry-swift"),
                .product(name: "IndieCrumbCrashUI", package: "samhq-telemetry-swift"),
                .product(name: "IndieCrumbUsage", package: "samhq-telemetry-swift"),
                .product(name: "SamPermissions", package: "sam-permissions"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "packages/mac-gui/Sources/AIManagerMacGUI"
        ),
        .testTarget(
            name: "AIManagerCoreTests",
            dependencies: ["AIManagerCore", "CSQLite", "CZstd"],
            path: "packages/core/Tests/AIManagerCoreTests"
        ),
        .testTarget(
            name: "SwitchAppModelTests",
            dependencies: ["SwitchAppModel", "AIManagerCore"],
            path: "packages/app-model/Tests/SwitchAppModelTests"
        ),
        .testTarget(
            name: "AIManagerTUITests",
            dependencies: ["AIManagerTUI", "AIManagerCore"],
            path: "packages/tui/UnitTests"
        ),
        .testTarget(
            name: "AIManagerMacGUITests",
            dependencies: ["AIManagerMacGUI"],
            path: "packages/mac-gui/UnitTests"
        ),
    ]
)
