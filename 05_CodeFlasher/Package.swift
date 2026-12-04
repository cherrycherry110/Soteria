// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CodeFlasher",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CodeFlasher", targets: ["CodeFlasher"])
    ],
    targets: [
        .executableTarget(
            name: "CodeFlasher",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CodeFlasherTests",
            dependencies: ["CodeFlasher"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
