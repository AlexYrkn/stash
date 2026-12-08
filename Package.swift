// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "stash",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "StashApp", targets: ["StashApp"]),
        .executable(name: "stash", targets: ["stash"]),
    ],
    dependencies: [
        .package(path: "Vendor/GRDB"),
    ],
    targets: [
        .target(name: "StashCore", dependencies: [.product(name: "GRDB", package: "GRDB")]),
        // экраны — библиотека, чтобы их рендерил stash-snapshots (Е8)
        .target(name: "StashUI", dependencies: ["StashCore", .product(name: "GRDB", package: "GRDB")],
                resources: [.process("Resources")]),
        .executableTarget(name: "StashApp", dependencies: ["StashUI"]),
        // PNG экранов на демо-сейфе → build/snapshots/ (проверка дизайна без запуска приложения)
        .executableTarget(name: "stash-snapshots", dependencies: ["StashUI", "StashCore"]),
        // CLI агента: только Foundation, без ядра и SQLCipher (Д8)
        .executableTarget(name: "stash", dependencies: ["StashMCP"]),
        // MCP-адаптер Agent API: только Foundation (И2)
        .target(name: "StashMCP"),
        .testTarget(name: "StashCoreTests", dependencies: ["StashCore", "StashMCP"]),
        .testTarget(name: "StashMCPTests", dependencies: ["StashMCP"]),
    ]
)
