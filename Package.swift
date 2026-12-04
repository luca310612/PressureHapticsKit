// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PressureHapticsKit",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "PressureHapticsCore", targets: ["PressureHapticsCore"]),
        .library(
            name: "PressureHapticsTrackpad",
            targets: ["PressureHapticsTrackpad"]
        ),
        .executable(
            name: "pressure-haptics-demo",
            targets: ["PressureHapticsDemo"]
        ),
        .executable(
            name: "pressure-haptics-raw-data",
            targets: ["PressureHapticsRawData"]
        ),
        .executable(
            name: "pressure-haptics-core-tests",
            targets: ["PressureHapticsCoreTestRunner"]
        ),
        .executable(
            name: "pressure-haptics-trackpad-tests",
            targets: ["PressureHapticsTrackpadTestRunner"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/KrishKrosh/OpenMultitouchSupport.git", exact: "1.0.12"),
    ],
    targets: [
        .target(name: "PressureHapticsCore"),
        .target(
            name: "PressureHapticsMultitouch",
            dependencies: [.product(name: "OpenMultitouchSupport", package: "OpenMultitouchSupport")],
            path: "Vendor/OpenMultitouchSupport/Sources/OpenMultitouchSupport",
            swiftSettings: [.enableUpcomingFeature("ExistentialAny")]
        ),
        .target(
            name: "PressureHapticsTrackpad",
            dependencies: ["PressureHapticsCore", "PressureHapticsMultitouch"]
        ),
        .executableTarget(
            name: "PressureHapticsDemo",
            dependencies: ["PressureHapticsCore", "PressureHapticsTrackpad"]
        ),
        .executableTarget(
            name: "PressureHapticsRawData",
            dependencies: ["PressureHapticsCore", "PressureHapticsTrackpad"]
        ),
        .testTarget(
            name: "PressureHapticsTrackpadTests",
            dependencies: ["PressureHapticsCore", "PressureHapticsTrackpad"]
        ),
        .executableTarget(
            name: "PressureHapticsCoreTestRunner",
            dependencies: ["PressureHapticsCore"]
        ),
        .executableTarget(
            name: "PressureHapticsTrackpadTestRunner",
            dependencies: ["PressureHapticsCore", "PressureHapticsTrackpad"]
        ),
        .testTarget(
            name: "PressureHapticsKitComprehensiveTests",
            dependencies: ["PressureHapticsCore", "PressureHapticsTrackpad"],
            path: "test"
        ),
    ]
)
