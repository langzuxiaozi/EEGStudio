// swift-tools-version: 6.0
import PackageDescription

// 仅编译 Core，不依赖 UIKit。macOS 采用 Accelerate，Linux 采用参考 FFT。
let package = Package(
    name: "EEGStudio",
    platforms: [.iOS(.v15), .macOS(.v13)],
    targets: [
        .target(name: "EEGStudio", path: "Core"),
        .testTarget(name: "EEGStudioTests", dependencies: ["EEGStudio"], path: "Tests")
    ],
    swiftLanguageModes: [.v6]
)
