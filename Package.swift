// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "FinalCamCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "FinalCamCore", targets: ["FinalCamCore"]),
        .executable(name: "FinalCamCoreVerify", targets: ["FinalCamCoreVerify"])
    ],
    targets: [
        .target(
            name: "FinalCamCore",
            path: "Sources/FinalCamCore"
        ),
        .executableTarget(
            name: "FinalCamCoreVerify",
            dependencies: ["FinalCamCore"],
            path: "Sources/FinalCamCoreVerify"
        ),
        .testTarget(
            name: "FinalCamCoreTests",
            dependencies: ["FinalCamCore"],
            path: "Tests/FinalCamCoreTests"
        )
    ]
)
