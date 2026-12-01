// swift-tools-version: 6.2
import PackageDescription

// A throwaway probe of the Hermes gateway WebSocket. Not part of the app: the root package doesn't reference it.
let package = Package(
    name: "GatewayProbe",
    platforms: [.macOS(.v26)],
    targets: [.executableTarget(name: "GatewayProbe", swiftSettings: [.swiftLanguageMode(.v5)])]
)
