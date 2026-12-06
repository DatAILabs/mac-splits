// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Splits",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        .executableTarget(
            name: "Splits",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/Splits",
            swiftSettings: [.swiftLanguageMode(.v5)],
            // The build puts Sparkle.framework beside the binary; this lets a plain `swift build` binary find it.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path"])]
        )
    ]
)
