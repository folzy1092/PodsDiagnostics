// swift-tools-version: 6.0
import PackageDescription

// The portable suite verifies shared code; it never substitutes for the iOS simulator or Bluetooth.
let package = Package(
    name: "PodsDiagnostics",
    platforms: [.iOS(.v18), .macOS(.v15)],
    targets: [
        .target(name: "PodsDiagnostics", path: "Sources", exclude: ["App"]),
        .testTarget(name: "PodsDiagnosticsTests", dependencies: ["PodsDiagnostics"], path: "Tests"),
    ],
    swiftLanguageModes: [.v5]
)
