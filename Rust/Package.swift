// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SolstoneMobile",
    platforms: [.iOS("26.0"), .watchOS("26.0")],
    products: [
        .library(name: "SolstoneMobile", targets: ["SolstoneMobile"]),
        .library(name: "SolstoneSPL", targets: ["SolstoneSPL"]),
        .library(name: "SolstoneSmile", targets: ["SolstoneSmile"]),
    ],
    targets: [
        .binaryTarget(name: "SolstoneRust", path: "build/SolstoneRust.xcframework"),
        .binaryTarget(name: "SmileCore", path: "build/SmileCore.xcframework"),
        .target(name: "SolstoneMobile", dependencies: ["SolstoneRust"]),
        .target(name: "SolstoneSPL", dependencies: ["SolstoneRust"]),
        .target(name: "SolstoneSmile", dependencies: ["SmileCore"]),
    ]
)
