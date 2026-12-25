// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FourTFTP",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "FourTFTP",
            path: "Sources/FourTFTP"
        )
    ]
)
