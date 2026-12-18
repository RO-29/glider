// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Glider",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Glider", targets: ["GliderApp"]),
        .library(name: "GliderCore", targets: ["GliderCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.3", traits: [])
    ],
    targets: [
        .target(
            name: "GliderCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio")
            ],
            path: "Sources/GliderCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreML"),
                .linkedFramework("Speech"),
                .linkedFramework("Vision"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Security"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Carbon"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Accelerate")
            ]
        ),
        .executableTarget(
            name: "GliderApp",
            dependencies: ["GliderCore"],
            path: "Sources/GliderApp"
        ),
        .testTarget(
            name: "GliderCoreTests",
            dependencies: ["GliderCore"],
            path: "Tests/GliderCoreTests"
        )
    ]
)
