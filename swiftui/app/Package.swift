// swift-tools-version: 5.10
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let engineBuildDir = ProcessInfo.processInfo.environment["STUDIO_ENGINE_BUILD_DIR"]
    ?? URL(fileURLWithPath: packageDir).deletingLastPathComponent().appendingPathComponent("build-engine").path

let package = Package(
    name: "AudacityStudio",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AudacityStudio", targets: ["AudacityStudio"])
    ],
    targets: [
        .systemLibrary(
            name: "CAudacityEngine",
            path: "Sources/CAudacityEngine"
        ),
        .executableTarget(
            name: "AudacityStudio",
            dependencies: ["CAudacityEngine"],
            path: "Sources/AudacityStudio",
            resources: [
                .process("Shaders")
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L\(engineBuildDir)",
                    "-lAudacityEngine",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", engineBuildDir
                ]),
                .linkedFramework("AppKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("Accelerate"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .testTarget(
            name: "AudacityStudioTests",
            dependencies: ["AudacityStudio", "CAudacityEngine"]
        )
    ]
)
