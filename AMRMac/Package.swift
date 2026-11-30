// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "AMRMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "AMRMac",
            targets: ["AMRMac"]
        )
    ],
    dependencies: [],
    targets: [
        .target(
            name: "CAtomicPrimitives",
            path: "Sources/CAtomicPrimitives",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-O3"])
            ]
        ),
        .executableTarget(
            name: "AMRMac",
            dependencies: ["CAtomicPrimitives"],
            path: "Sources/AMRMac",
            resources: [
                .copy("DSP/Oversampling/Shaders/PolyphaseOverlapSave.metal")
            ]
        ),
        .testTarget(
            name: "AMRMacTests",
            dependencies: ["AMRMac"],
            path: "Tests/AMRMacTests"
        )
    ]
)
