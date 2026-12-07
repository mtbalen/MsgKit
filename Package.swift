// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "MsgKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "MsgKit", targets: ["MsgKit"]),
    ],
    dependencies: [.package(url: "https://github.com/mtbalen/CfbKit", exact: "0.1.0")],
    targets: [
        .target(name: "MsgKit", dependencies: [.product(name: "CfbKit", package: "CfbKit")]),
        .testTarget(name: "MsgKitTests", dependencies: ["MsgKit", .product(name: "CfbKit", package: "CfbKit")], resources: [.copy("Fixtures")]),
    ]
)
