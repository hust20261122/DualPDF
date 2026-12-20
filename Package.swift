// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DualPDF",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "DualPDF",
            path: "Sources/DualPDF"
        )
    ],
    swiftLanguageModes: [.v5]
)
