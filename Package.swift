// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PopChat",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "PopChat",
            path: "Sources/PopChat",
            swiftSettings: [.unsafeFlags(["-Osize"])],
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("WebKit")]
        )
    ]
)
