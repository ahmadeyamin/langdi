// swift-tools-version: 6.2
import PackageDescription
import Foundation

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let tinyasrLibDir = "\(packageDir)/vendor/tinyasr/target/release"

let package = Package(
    name: "Langdi",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "LangdiCore", targets: ["LangdiCore"]),
        .executable(name: "langdi-probe", targets: ["LangdiProbe"]),
        .executable(name: "Langdi", targets: ["Langdi"])
    ],
    targets: [
        .systemLibrary(
            name: "CTinyASR",
            path: "Sources/CTinyASR"
        ),
        .target(
            name: "LangdiCore",
            dependencies: ["CTinyASR"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(tinyasrLibDir)", "-Xlinker", "-dead_strip"]),
                .linkedLibrary("tinyasr"),
                .linkedLibrary("z"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon")
            ]
        ),
        .executableTarget(
            name: "LangdiProbe",
            dependencies: ["LangdiCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(tinyasrLibDir)"]),
                .linkedLibrary("tinyasr")
            ]
        ),
        .executableTarget(
            name: "Langdi",
            dependencies: ["LangdiCore"],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(tinyasrLibDir)", "-Xlinker", "-dead_strip"]),
                .linkedLibrary("tinyasr"),
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "LangdiCoreTests",
            dependencies: ["LangdiCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
