// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WristNote",
    platforms: [.macOS("26.0"), .watchOS(.v11), .iOS(.v18)],
    products: [.library(name: "WristCore", targets: ["WristCore"])],
    targets: [
        .target(name: "WristCore"),
        .testTarget(name: "WristCoreTests", dependencies: ["WristCore"])
    ],
    swiftLanguageModes: [.v5]
)
