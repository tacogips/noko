// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NokoMediaApple",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "noko-media-apple", targets: ["MediaApple"])],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.60.1"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.14.0"),
    ],
    targets: [
        .executableTarget(name: "MediaApple", dependencies: [
            .product(name: "Containerization", package: "containerization"),
            .product(name: "ContainerizationExtras", package: "containerization"),
            .product(name: "ContainerizationOCI", package: "containerization"),
            .product(name: "ContainerizationOS", package: "containerization"),
            .product(name: "Logging", package: "swift-log"),
        ]),
    ]
)
