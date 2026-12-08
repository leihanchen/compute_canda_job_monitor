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
        exclude: ["Linux", "Platform/Linux"],
        linkerSettings: [.linkedFramework("IOKit", .when(platforms: [.macOS]))]
    )
)
#elseif os(Linux)
products.append(.executable(name: "SlurmMonitorLinux", targets: ["SlurmMonitorLinux"]))
targets += [
    .systemLibrary(
        name: "CGIO",
        pkgConfig: "gio-unix-2.0",
        providers: [.apt(["libglib2.0-dev"])]
    ),
    .systemLibrary(name: "CAdwaita", pkgConfig: "libadwaita-1", providers: [.apt(["libadwaita-1-dev"])]),
    .systemLibrary(name: "CDBusMenu", pkgConfig: "dbusmenu-glib-0.4", providers: [.apt(["libdbusmenu-glib-dev"])]),
    .target(name: "CGTKDesktop", dependencies: ["CAdwaita", "CDBusMenu"]),
    .target(name: "CLinuxSystemEvents", dependencies: ["CGIO"]),
    .executableTarget(
        name: "SlurmMonitorLinux",
        dependencies: [
            "SlurmMonitorCore",
            "CLinuxSystemEvents", "CGTKDesktop",
            .product(name: "OpenCombine", package: "OpenCombine")
        ],
        path: "Sources/SlurmMonitorApp",
        exclude: [
            "SlurmMonitorApp.swift", "Views",
            "Platform/DockPresence.swift", "Platform/StayAwakeController.swift",
            "Platform/SystemEventsMonitor.swift", "Platform/UserNotificationPresenter.swift"
        ]
    )
]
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
