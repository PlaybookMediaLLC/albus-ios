// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Albus",
    platforms: [
        .iOS(.v15),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "Albus",
            targets: ["Albus"]
        ),
    ],
    targets: [
        .target(
            name: "Albus",
            path: "Sources/Albus"
        ),
        .testTarget(
            name: "AlbusTests",
            dependencies: ["Albus"],
            path: "Tests/AlbusTests"
        ),
    ]
)
