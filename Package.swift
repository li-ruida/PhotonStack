// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PhotonStack",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "PhotonStackAppCore", targets: ["PhotonStackAppCore"]),
        .library(name: "PhotonStackEngineBridge", targets: ["PhotonStackEngineBridge"]),
        .library(name: "PhotonStackProcessing", targets: ["PhotonStackProcessing"]),
        .library(name: "PhotonStackUI", targets: ["PhotonStackUI"]),
        .executable(name: "PhotonStackMac", targets: ["PhotonStackMac"]),
        .executable(name: "PhotonStackQualityQA", targets: ["PhotonStackQualityQA"]),
    ],
    targets: [
        .target(name: "PhotonWorkflow", path: "core", publicHeadersPath: "include"),
        .target(name: "PhotonStorage", path: "packages/PhotonStorage/Sources"),
        .target(name: "PhotonGraph", path: "packages/PhotonGraph/Sources"),
        .testTarget(name: "PhotonGraphTests", dependencies: ["PhotonGraph"], path: "packages/PhotonGraph/Tests"),
        .target(
            name: "PhotonStackAppCore",
            dependencies: ["PhotonGraph", "PhotonStorage", "PhotonWorkflow"],
            path: "packages/PhotonStackAppCore/Sources"
        ),
        .testTarget(
            name: "PhotonStackAppCoreTests",
            dependencies: ["PhotonStackAppCore"],
            path: "packages/PhotonStackAppCore/Tests"
        ),
        .target(
            name: "PhotonStackEngineBridge",
            dependencies: ["PhotonWorkflow"],
            path: "engine",
            // Keep the whole engine, including private submodules, in sync with
            // the evaluated macOS CMake targets. CI checks the expanded list.
            sources: ["src"],
            publicHeadersPath: "bridge/include",
            cSettings: [
                .headerSearchPath("include"),
            ],
            cxxSettings: [
                .headerSearchPath("include"),
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Foundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
            ]
        ),
        .target(
            name: "PhotonStackProcessing",
            dependencies: [
                "PhotonStackAppCore",
                "PhotonStackEngineBridge",
            ],
            path: "packages/PhotonStackProcessing/Sources"
        ),
        .testTarget(
            name: "PhotonStackProcessingTests",
            dependencies: ["PhotonStackProcessing"],
            path: "packages/PhotonStackProcessing/Tests"
        ),
        .target(
            name: "PhotonStackUI",
            dependencies: [
                "PhotonStackAppCore",
                "PhotonStackProcessing",
            ],
            path: "packages/PhotonStackUI/Sources"
        ),
        .testTarget(
            name: "PhotonStackUITests",
            dependencies: ["PhotonStackUI"],
            path: "packages/PhotonStackUI/Tests"
        ),
        .executableTarget(
            name: "PhotonStackQualityQA",
            dependencies: ["PhotonStackAppCore", "PhotonStackProcessing", "PhotonStackUI"],
            path: "tools/PhotonStackQualityQA",
            exclude: ["Info.plist"]
        ),
        .executableTarget(
            name: "PhotonStackMac",
            dependencies: [
                "PhotonStackAppCore",
                "PhotonStackProcessing",
                "PhotonStackUI",
            ],
            path: "apps/PhotonStackMac/Sources"
        ),
    ],
    cxxLanguageStandard: .cxx20
)
