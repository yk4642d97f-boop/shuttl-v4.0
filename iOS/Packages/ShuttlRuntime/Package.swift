// swift-tools-version:5.10
import PackageDescription

/// Runtime persistence & diagnostics for the Shuttl client: compact analysis
/// archive, storage policy, MetricKit, and unified logging.
let package = Package(
    name: "ShuttlRuntime",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ShuttlRuntime", targets: ["ShuttlRuntime"]),
    ],
    dependencies: [
        .package(path: "../ShuttlCore"),
    ],
    targets: [
        .target(
            name: "ShuttlRuntime",
            dependencies: [
                .product(name: "ShuttlCore", package: "ShuttlCore"),
            ],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .testTarget(
            name: "ShuttlRuntimeTests",
            dependencies: [
                "ShuttlRuntime",
                .product(name: "ShuttlCore", package: "ShuttlCore"),
            ],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
    ]
)
