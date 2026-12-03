// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "MsgKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "MsgKit", targets: ["MsgKit"]),
    ],
    targets: [
        .target(name: "MsgKit"),
        .testTarget(name: "MsgKitTests", dependencies: ["MsgKit"], resources: [.copy("Fixtures")]),
    ]
)
