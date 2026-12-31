// swift-tools-version: 6.2
import PackageDescription

// SandboxCore is the whole sandbox: VMs, account disks, checkpoints and the MCP server. The
// menu-bar app is the "Pico Sandbox" target in PicoSandbox.xcodeproj, which links this library;
// sandbox-spike is the command-line tool for the spike's tests and benchmarks.
let package = Package(
    name: "PicoSandbox",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "SandboxCore", targets: ["SandboxCore"]),
        .executable(name: "sandbox-spike", targets: ["sandbox-spike"]),
    ],
    dependencies: [
        // Pre-1.0 and fast-moving: pin an exact version.
        .package(url: "https://github.com/apple/containerization.git", exact: "0.57.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
        // The MCP SDK revision PicoCore pins, so both ends speak the same version.
        .package(url: "https://github.com/PicoMLX/swift-sdk", revision: "b25b7151251d1217b929fad70178ddf14104d8bf"),
        // The HTTP server PicoXcodeBridge uses. The next three come with it; they're
        // named for HTTPField, ByteBuffer and ServiceGroup's graceful shutdown.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        // Already present through Containerization. Fil uses HTTP over a private Unix socket.
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.6.0"),
        // Comes with Containerization; named for FilePath, which EXT4.Formatter takes.
        .package(url: "https://github.com/apple/swift-system.git", from: "1.4.0"),
    ],
    targets: [
        .target(
            name: "SandboxCore",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            ],
            resources: [.copy("Resources")]
        ),
        .testTarget(
            name: "SandboxCoreTests",
            dependencies: ["SandboxCore"]
        ),
        .executableTarget(
            name: "sandbox-spike",
            dependencies: ["SandboxCore"]
        ),
    ]
)
