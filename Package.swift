// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PaperCompanion",
    platforms: [.macOS("15.0")],
    products: [.executable(name: "PaperCompanion", targets: ["PaperCompanion"])],
    dependencies: [.package(path: "Vendor/SwiftMath")],
    targets: [
        .executableTarget(
            name: "PaperCompanion",
            dependencies: [.product(name: "SwiftMath", package: "SwiftMath")],
            path: "Sources",
            linkerSettings: [.linkedFramework("Sparkle")]
        )
    ]
)
