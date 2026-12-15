// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Gosling",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "Gosling", targets: ["Gosling"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-docc-plugin", from: "1.4.0"),
    ],
    targets: [
        .target(
            name: "Gosling",
            resources: [.copy("Fixtures")]
        ),
        // The reference integration compiles as documentation: if the API
        // moves and this file rots, the build goes red. Dependency-light
        // on purpose (Foundation + Combine only, no SwiftUI) so it stays
        // portable and reads as a copy-paste shape.
        .target(
            name: "ReferenceIntegration",
            dependencies: ["Gosling"],
            path: "Examples/ReferenceIntegration"
        ),
        .testTarget(
            name: "GoslingTests",
            dependencies: ["Gosling"]
        ),
    ]
)