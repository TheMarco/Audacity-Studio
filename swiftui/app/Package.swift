// swift-tools-version: 5.10
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let engineBuildDir = ProcessInfo.processInfo.environment["STUDIO_ENGINE_BUILD_DIR"]
    ?? URL(fileURLWithPath: packageDir).deletingLastPathComponent().appendingPathComponent("build-engine").path

let hubSDK = ProcessInfo.processInfo.environment["NEURAL_HUB_SDK"]
let package = Package(
    name: "AudacityStudio",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AudacityStudio", targets: ["AudacityStudio"]),
        .executable(name: "StudioStemWorker", targets: ["StudioStemWorker"])
    ],
    dependencies: [
        .package(url: "https://github.com/SplitFireAI/demucs-swift.git", exact: "0.1.0")
    ],
    targets: [
        .systemLibrary(
            name: "CAudacityEngine",
            path: "Sources/CAudacityEngine"
        ),
        .target(name: "StemKit", dependencies: [.product(name: "Demucs", package: "demucs-swift")]),
        .executableTarget(name: "StudioStemWorker", dependencies: ["StemKit", .product(name: "Demucs", package: "demucs-swift")]),
        .executableTarget(
            name: "AudacityStudio",
            dependencies: ["CAudacityEngine", "StemKit", .product(name: "Demucs", package: "demucs-swift")],
            path: "Sources/AudacityStudio",
            resources: [
                .process("Shaders")
            ],
            swiftSettings: hubSDK.map { [.unsafeFlags(["-I", $0])] } ?? [],
            linkerSettings: (hubSDK.map { [.unsafeFlags(["-L", $0, "-lNeuralHub", "-lhub_client", "-framework", "Security"])] } ?? []) + [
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
            dependencies: ["AudacityStudio", "CAudacityEngine", "StemKit"],
            swiftSettings: hubSDK.map { [.unsafeFlags(["-I", $0])] } ?? []
        )
    ]
)
