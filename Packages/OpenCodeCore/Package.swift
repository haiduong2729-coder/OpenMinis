// swift-tools-version: 6.0
import PackageDescription

// OpenCodeCore: engine chạy 100% on-device cho OpenCodeMinis iOS.
// Không phụ thuộc UIKit/SwiftUI để test được bằng `swift test` trên macOS;
// tầng UI nằm trong App/ (drop vào fork OpenMinis).
let package = Package(
    name: "OpenCodeCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "OpenCodeCore", targets: ["OpenCodeCore"]),
    ],
    targets: [
        .target(
            name: "OpenCodeCore",
            path: "Sources/OpenCodeCore",
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        .testTarget(
            name: "OpenCodeCoreTests",
            dependencies: ["OpenCodeCore"],
            path: "Tests/OpenCodeCoreTests"
        ),
    ]
)
