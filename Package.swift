// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Cohort",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Cohort", targets: ["Cohort"]),
        .executable(name: "cohort-snapshot", targets: ["CohortSnapshot"]),
        .executable(name: "cohort-probe", targets: ["CohortProbe"]),
    ],
    targets: [
        // Networking + models for the Hermes API server. No UI, no AppKit.
        .target(name: "HermesKit"),

        // All SwiftUI views and app state. Shared by the app and the headless snapshot tool.
        .target(
            name: "CohortUI",
            dependencies: ["HermesKit"],
            swiftSettings: [.defaultIsolation(MainActor.self)],
            linkerSettings: [.linkedFramework("AVKit"), .linkedFramework("AVFoundation"), .linkedFramework("WebKit")]
        ),

        // The shipping app (thin @main wrapper).
        .executableTarget(
            name: "Cohort",
            dependencies: ["CohortUI"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),

        // Dev tool: renders the real views offscreen to PNGs, no window ever shown.
        .executableTarget(
            name: "CohortSnapshot",
            dependencies: ["CohortUI", "HermesKit"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),

        // Dev tool: exercises HermesKit against a live server from the terminal.
        .executableTarget(name: "CohortProbe", dependencies: ["HermesKit"]),

        .testTarget(name: "HermesKitTests", dependencies: ["HermesKit"]),
    ]
)
