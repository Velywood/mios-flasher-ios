// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "MiOSFlasherCore",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
    ],
    products: [
        .library(name: "MiOSFlasherCore", targets: ["MiOSFlasherCore"]),
    ],
    targets: [
        .target(
            name: "MiOSFlasherCore",
            path: "Sources/MiOSFlasherCore"
        ),
        .testTarget(
            name: "MiOSFlasherCoreTests",
            dependencies: ["MiOSFlasherCore"],
            path: "Tests/MiOSFlasherCoreTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
