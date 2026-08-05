// swift-tools-version: 6.0
// SPDX-License-Identifier: LGPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "SwiftFlac",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
        .watchOS(.v10),
        .tvOS(.v17),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "FLAC", targets: ["FLAC"]),
    ],
    targets: [
        // Umbrella: re-exports the codec layers so consumers write `import FLAC`.
        .target(
            name: "FLAC",
            dependencies: ["FLACPrimitives", "FLACModel", "FLACDecoder", "FLACEncoder"],
            swiftSettings: strict
        ),
        // Layer 0: pure algorithms over bytes and bits. No Foundation.
        .target(
            name: "FLACPrimitives",
            swiftSettings: strict
        ),
        // Layer 1: typed model of every format entity. No Foundation.
        .target(
            name: "FLACModel",
            dependencies: ["FLACPrimitives"],
            swiftSettings: strict
        ),
        // Layer 2a: the decoder. Imports Primitives + Model; never the encoder.
        .target(
            name: "FLACDecoder",
            dependencies: ["FLACPrimitives", "FLACModel"],
            swiftSettings: strict
        ),
        // Layer 2b: the encoder. Imports Primitives + Model; never the decoder.
        .target(
            name: "FLACEncoder",
            dependencies: ["FLACPrimitives", "FLACModel"],
            swiftSettings: strict
        ),

        .testTarget(
            name: "FLACPrimitivesTests",
            dependencies: ["FLACPrimitives"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "FLACModelTests",
            dependencies: ["FLACModel", "FLACPrimitives"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "FLACDecoderTests",
            dependencies: ["FLACDecoder", "FLACPrimitives"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "FLACConformanceTests",
            dependencies: ["FLACDecoder"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "FLACInteropTests",
            dependencies: ["FLACDecoder", "FLACEncoder", "FLACPrimitives"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "FLACEncoderTests",
            dependencies: ["FLACEncoder", "FLACDecoder", "FLACModel", "FLACPrimitives"],
            swiftSettings: strict
        ),
    ]
)

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("StrictConcurrency"),
    .unsafeFlags(["-warnings-as-errors"], .when(configuration: .debug)),
]
