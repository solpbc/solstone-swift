// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SolstoneMobile",
    platforms: [.iOS("26.0")],
    products: [.library(name: "SolstoneMobile", targets: ["SolstoneMobile"])],
    targets: [
        .binaryTarget(name: "SolstoneRust", path: "build/SolstoneRust.xcframework"),
        .target(name: "SolstoneMobile", dependencies: ["SolstoneRust"])
    ]
)
