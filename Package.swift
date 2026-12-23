// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mac-skydive-mcp",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "mac-skydive-mcp", targets: ["MacSkydiveMCP"])
    ],
    targets: [
        .executableTarget(
            name: "MacSkydiveMCP",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        )
    ]
)
