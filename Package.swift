// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RoomCheck",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RoomCheck", targets: ["RoomCheck"]),
    ],
    targets: [
        .target(name: "RoomCheck"),
        .testTarget(name: "RoomCheckTests", dependencies: ["RoomCheck"]),
    ]
)
