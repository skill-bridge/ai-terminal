// swift-tools-version: 6.0
import PackageDescription

let ghosttyLinker: [LinkerSetting] = [
    .linkedFramework("AppKit"),
    .linkedFramework("Carbon"),
    .linkedFramework("CoreGraphics"),
    .linkedFramework("CoreText"),
    .linkedFramework("CoreVideo"),
    .linkedFramework("Foundation"),
    .linkedFramework("IOSurface"),
    .linkedFramework("Metal"),
    .linkedFramework("MetalKit"),
    .linkedFramework("QuartzCore"),
    .linkedFramework("UniformTypeIdentifiers"),
    .linkedLibrary("c++"),
]

let package = Package(
    name: "AITerminal",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AITerminal", targets: ["AITerminal"]),
    ],
    targets: [
        .binaryTarget(name: "GhosttyKit", path: "Frameworks/GhosttyKit.xcframework"),
        .target(
            name: "TerminalEngine",
            dependencies: ["GhosttyKit"],
            path: "Sources/TerminalEngine",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: ghosttyLinker
        ),
        .executableTarget(
            name: "AITerminal",
            dependencies: ["TerminalEngine", "GhosttyKit"],
            path: "Sources/AITerminal",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "AITerminalTests",
            dependencies: ["AITerminal"],
            path: "Tests/AITerminalTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
