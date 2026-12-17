// swift-tools-version:5.9
// Pure-Swift core of the capture app: no Apple-only frameworks, so it builds and
// tests on Linux (CI + local container) as well as on iOS.
import PackageDescription

let package = Package(
    name: "StrataCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "StrataCore", targets: ["StrataCore"])],
    targets: [
        .target(name: "StrataCore"),
        .testTarget(name: "StrataCoreTests", dependencies: ["StrataCore"]),
    ]
)
