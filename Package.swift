// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PicoSandbox",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Pre-1.0 and fast-moving: pin an exact version.
        .package(url: "https://github.com/apple/containerization.git", exact: "0.57.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
        // The MCP SDK revision PicoCore pins, so both ends speak the same version.
        .package(url: "https://github.com/PicoMLX/swift-sdk", revision: "b25b7151251d1217b929fad70178ddf14104d8bf"),
        // The HTTP server PicoXcodeBridge uses. The next two come with it; they're
        // named for HTTPField and ByteBuffer.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
    ],
    targets: [
        .executableTarget(
            name: "sandbox-spike",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "NIOCore", package: "swift-nio"),
            ]
        ),
    ]
)
