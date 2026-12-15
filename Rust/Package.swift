// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SolstoneMobile",
    platforms: [.iOS("26.0")],
    products: [
        .library(name: "SolstoneMobile", targets: ["SolstoneMobile"]),
        .library(name: "SolstoneSPL", targets: ["SolstoneSPL"]),
    ],
    targets: [
        .binaryTarget(name: "SolstoneRust", path: "build/SolstoneRust.xcframework"),
        .target(name: "SolstoneMobile", dependencies: ["SolstoneRust"]),
        .target(name: "SolstoneSPL", dependencies: ["SolstoneRust"]),
    ]
)
