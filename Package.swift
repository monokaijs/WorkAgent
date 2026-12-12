// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WorkAgent",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [.library(name: "WorkAgentKit", targets: ["WorkAgentKit"])],
    dependencies: [.package(url: "https://github.com/modelcontextprotocol/swift-sdk", exact: "0.12.1")],
    targets: [
        .target(name: "WorkAgentKit", dependencies: [.product(name: "MCP", package: "swift-sdk")]),
        .testTarget(name: "WorkAgentKitTests", dependencies: ["WorkAgentKit"])
    ],
    swiftLanguageModes: [.v5]
)
