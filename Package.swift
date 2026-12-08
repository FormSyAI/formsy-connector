// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FormSyConnector",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "FormSyConnector", targets: ["FormSyConnector"])],
    targets: [
        .executableTarget(name: "FormSyConnector"),
        .testTarget(name: "FormSyConnectorTests", dependencies: ["FormSyConnector"]),
    ]
)
