// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Blueprint",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "Blueprint", targets: ["Blueprint"]),
        .library(name: "BlueprintText", targets: ["BlueprintText"]),
        .library(name: "BlueprintViews", targets: ["BlueprintViews"]),
        .library(name: "BlueprintTerminal", targets: ["BlueprintTerminal"]),
        .executable(name: "blueprint", targets: ["BlueprintCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swift-lco/IO.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Readers.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Path.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Search.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Arguments.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Primitives.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Reporting.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Terminal.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/ANSI.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Surface.git", branch: "master"),
    ],
    targets: [
        .target(
            name: "Blueprint",
            dependencies: [
                .product(name: "IO", package: "IO"),
                .product(name: "Readers", package: "Readers"),
                .product(name: "Path", package: "Path"),
                .product(name: "Search", package: "Search"),
                .product(name: "Primitives", package: "Primitives"),
            ],
            path: "Sources/Blueprint"
        ),
        .target(
            name: "BlueprintText",
            dependencies: [
                "Blueprint",
            ],
            path: "Sources/BlueprintText"
        ),
        .target(
            name: "BlueprintViews",
            dependencies: [
                "Blueprint",
                .product(name: "Reporting", package: "Reporting"),
                .product(name: "Search", package: "Search"),
                .product(name: "Primitives", package: "Primitives"),
            ],
            path: "Sources/BlueprintViews"
        ),
        .target(
            name: "BlueprintTerminal",
            dependencies: [
                "Blueprint",
                "BlueprintViews",
                .product(name: "Readers", package: "Readers"),
                .product(name: "ANSI", package: "ANSI"),
                .product(name: "Surface", package: "Surface"),
                .product(name: "Terminal", package: "Terminal"),
                .product(name: "TerminalReporting", package: "Terminal"),
            ],
            path: "Sources/BlueprintTerminal"
        ),
        .executableTarget(
            name: "BlueprintCLI",
            dependencies: [
                "Blueprint",
                "BlueprintText",
                "BlueprintViews",
                "BlueprintTerminal",
                .product(name: "Arguments", package: "Arguments"),
                .product(name: "Reporting", package: "Reporting"),
                .product(name: "TerminalReporting", package: "Terminal"),
                .product(name: "Terminal", package: "Terminal"),
                .product(name: "Readers", package: "Readers"),
                .product(name: "ANSI", package: "ANSI"),
                .product(name: "Surface", package: "Surface"),
            ],
            path: "Sources/BlueprintCLI"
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
