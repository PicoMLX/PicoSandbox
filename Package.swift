// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PicoSandbox",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Pre-1.0 and fast-moving: pin an exact version.
        .package(url: "https://github.com/apple/containerization.git", exact: "0.57.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
    ],
    targets: [
        .executableTarget(
            name: "sandbox-spike",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
    ]
)
