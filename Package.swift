// swift-tools-version: 6.0
import PackageDescription

var products: [Product] = [
    .library(name: "VeleCore", targets: ["VeleCore"]),
]

var targets: [Target] = [
    .target(
        name: "VeleCore",
        path: "Sources/VeleCore"
    ),
    .testTarget(
        name: "VeleCoreTests",
        dependencies: ["VeleCore"],
        path: "Tests/VeleCoreTests"
    ),
]

#if os(macOS)
products += [
    .library(name: "VelePlayer", targets: ["VelePlayer"]),
    .executable(name: "Vele", targets: ["Vele"]),
]
targets += [
    .target(
        name: "VelePlayer",
        dependencies: ["VeleCore"],
        path: "Sources/VelePlayer"
    ),
    .executableTarget(
        name: "Vele",
        dependencies: ["VeleCore", "VelePlayer"],
        path: "Sources/Vele",
        linkerSettings: [.linkedFramework("AVKit")]
    ),
]
#endif

let package = Package(
    name: "Vele",
    platforms: [.macOS(.v15)],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v5]
)
