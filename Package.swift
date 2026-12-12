// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Inkfall",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "Inkfall",
            targets: ["Inkfall"]
        )
    ],
    targets: [
        .executableTarget(
            name: "Inkfall",
            path: "Sources/Inkfall"
        ),
        .testTarget(
            name: "InkfallTests",
            dependencies: ["Inkfall"]
        )
    ]
)
