// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SimpleSubscriptionManager",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "SubscriptionCore", targets: ["SubscriptionCore"]),
    ],
    targets: [
        .target(name: "SubscriptionCore", path: "Sources/SubscriptionCore", resources: [.process("Resources")]),
        .testTarget(name: "SubscriptionCoreTests", dependencies: ["SubscriptionCore"], path: "Tests/SubscriptionCoreTests"),
    ]
)
