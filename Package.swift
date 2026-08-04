// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "swift-flac",
    platforms: [
        .macOS(.v13),
        .iOS(.v16),
        .tvOS(.v16),
        .watchOS(.v9)
    ],
    products: [
        .library(name: "FLAC", targets: ["FLAC"])
    ],
    targets: [
        .target(name: "FLAC"),
        .testTarget(name: "FLACTests", dependencies: ["FLAC"])
    ]
)
