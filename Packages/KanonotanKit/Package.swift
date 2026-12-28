// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KanonotanKit",
    platforms: [.macOS("27.0")],
    products: [.library(name: "KanonotanKit", targets: ["KanonotanKit"])],
    targets: [
        .target(name: "KanonotanKit"),
        .testTarget(name: "KanonotanKitTests", dependencies: ["KanonotanKit"]),
    ]
)
