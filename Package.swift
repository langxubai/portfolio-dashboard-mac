// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FinanceBoardCore",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FinanceCore", path: "Shared"),
        .testTarget(name: "FinanceCoreTests", dependencies: ["FinanceCore"], path: "Tests")
    ]
)
