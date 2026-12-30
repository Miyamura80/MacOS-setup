// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UsageBar",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "UsageBar", targets: ["UsageBar"])],
    targets: [
        .target(name: "KeychainInteraction", linkerSettings: [.linkedFramework("Security")]),
        .executableTarget(name: "UsageBar", dependencies: ["KeychainInteraction"], resources: [.copy("Resources/Icons")])
    ],
    swiftLanguageModes: [.v5]
)
