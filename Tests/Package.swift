// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "BlueprintTests",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "t_blueprint", targets: ["BlueprintTestFlows"]),
        // Compares edges with SourceKit-LSP; slow (indexes the package). Only this
        // product depends on SwiftSemantics, so t_blueprint and the root package
        // never build swift-syntax.
        .executable(name: "t_blueprint_audit", targets: ["BlueprintAudit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swift-tooling/TestFlows.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Primitives.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Reporting.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Readers.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Position.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Writers.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/IO.git", branch: "master"),
        .package(url: "https://github.com/swift-tooling/SwiftSemantics.git", branch: "master"),
        .package(path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "BlueprintTestFlows",
            dependencies: [
                .product(name: "Blueprint", package: "Blueprint"),
                .product(name: "BlueprintText", package: "Blueprint"),
                .product(name: "BlueprintViews", package: "Blueprint"),
                .product(name: "BlueprintTerminal", package: "Blueprint"),
                .product(name: "Primitives", package: "Primitives"),
                .product(name: "Reporting", package: "Reporting"),
                .product(name: "Writers", package: "Writers"),
                .product(name: "IO", package: "IO"),
                .product(name: "TestFlows", package: "TestFlows"),
            ]
        ),
        .executableTarget(
            name: "BlueprintAudit",
            dependencies: [
                .product(name: "Blueprint", package: "Blueprint"),
                .product(name: "Position", package: "Position"),
                .product(name: "Readers", package: "Readers"),
                .product(name: "SwiftSemantics", package: "SwiftSemantics"),
                .product(name: "Writers", package: "Writers"),
                .product(name: "TestFlows", package: "TestFlows"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)

for target in package.targets {
    switch target.type {
    case .regular, .executable, .test, .macro:
        var settings = target.swiftSettings ?? []
        settings.append(.treatAllWarnings(as: .error))
        settings.append(.unsafeFlags(["-continue-building-after-errors"]))
        target.swiftSettings = settings
    case .plugin, .system, .binary:
        break
    @unknown default:
        break
    }
}
