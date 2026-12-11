// swift-tools-version:5.9
import PackageDescription

// PCStorageCore holds the platform-independent logic (parsing, config, copy/verify)
// and is unit-tested. The PCStorage app target uses macOS-only frameworks
// (SwiftUI, AppKit, NetFS, Network, ServiceManagement), so it is only declared on macOS.
var targets: [Target] = [
    .target(name: "PCStorageCore"),
    .testTarget(name: "PCStorageCoreTests", dependencies: ["PCStorageCore"]),
]
var products: [Product] = []

#if os(macOS)
targets.append(
    .executableTarget(
        name: "PCStorage",
        dependencies: ["PCStorageCore"],
        linkerSettings: [
            .linkedFramework("NetFS"),
            .linkedFramework("ServiceManagement"),
        ]
    )
)
products.append(.executable(name: "PCStorage", targets: ["PCStorage"]))
#endif

let package = Package(
    name: "PCStorage",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets
)
