// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DisplayFence",
    platforms: [.macOS(.v14)],
    targets: [
        // Declarations for Apple's private CGVirtualDisplay classes (they live in CoreGraphics).
        .target(
            name: "CGVirtualDisplayPrivate",
            path: "Sources/CGVirtualDisplayPrivate"
        ),
        .executableTarget(
            name: "DisplayFence",
            dependencies: ["CGVirtualDisplayPrivate"],
            path: "Sources/DisplayFence",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
    ]
)
