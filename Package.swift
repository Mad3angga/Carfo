// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Carfo",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Carfo", targets: ["Carfo"])],
    targets: [
        .target(name: "CarfoCore", cSettings: [.define("ACCELERATE_NEW_LAPACK")]),
        .executableTarget(name: "Carfo", dependencies: ["CarfoCore"], resources: [.copy("Resources/Engine"), .copy("Resources/CarfoIcon.png"), .copy("Resources/CarfoMenuBarIcon.png"), .copy("Resources/Carfo.icns")]),
        .testTarget(name: "CarfoCoreTests", dependencies: ["CarfoCore"]),
        .testTarget(name: "CarfoWorkflowTests", dependencies: ["Carfo", "CarfoCore"]),
        .executableTarget(name: "CarfoBenchmark", dependencies: ["CarfoCore"])
    ],
    swiftLanguageModes: [.v5]
)
