// swift-tools-version: 6.0
import PackageDescription

var products: [Product] = [
    .library(name: "SlurmMonitorCore", targets: ["SlurmMonitorCore"])
]
var targets: [Target] = [
    .target(
        name: "CPTYHelper",
        path: "Sources/CPTYHelper",
        publicHeadersPath: "include",
        linkerSettings: [.linkedLibrary("util", .when(platforms: [.linux]))]
    ),
    .target(
        name: "SlurmMonitorCore",
        dependencies: [
            "CPTYHelper",
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            .product(name: "OpenCombine", package: "OpenCombine", condition: .when(platforms: [.linux]))
        ]
    ),
    .testTarget(
        name: "SlurmMonitorCoreTests",
        dependencies: ["SlurmMonitorCore"],
        exclude: ["Fixtures"]
    )
]

#if os(macOS)
products.append(.executable(name: "SlurmMonitorApp", targets: ["SlurmMonitorApp"]))
targets.append(
    .executableTarget(
        name: "SlurmMonitorApp",
        dependencies: ["SlurmMonitorCore"],
        linkerSettings: [.linkedFramework("IOKit", .when(platforms: [.macOS]))]
    )
)
#endif

let package = Package(
    name: "SlurmMonitor",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
        .package(url: "https://github.com/OpenCombine/OpenCombine.git", exact: "0.14.0")
    ],
    targets: targets,
    swiftLanguageModes: [.v5]
)
