// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VoxClip",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "VoxClip", targets: ["VoxClip"]),
        .executable(name: "voxclip-cli", targets: ["voxclip-cli"]),
        .executable(name: "voxclip-scene", targets: ["voxclip-scene"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.8.2"),
        // Microsoft's v1.19.2 (bbc428e1), kept in the repo since GitHub stopped serving it on 2026-11-17; see Vendor/README.md.
        .package(path: "Vendor/onnxruntime-swift-package-manager"),
    ],
    targets: [
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5454/whisper-b5454-xcframework.zip",
            checksum: "e57f8c48933000acabc13bb913fbe82805d483a2deff692cc6738836bd92393b"
        ),
        .target(name: "VoxClipCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        // The clip grade's kernel source is built into ClipGradeKernelLibrary.swift by tools/looks/build_mac_kernels.py.
        .target(name: "VoxClipMedia", dependencies: ["VoxClipCore", "VoxClipSceneClient", "whisper", .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager")],
                exclude: ["Pipeline/ClipGradeKernels.ci.metal"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(
            name: "VoxClip", dependencies: ["VoxClipCore", "VoxClipMedia"], exclude: ["Info.plist"],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Sources/VoxClip/Info.plist"])]
        ),
        .executableTarget(
            name: "voxclip-cli",
            dependencies: ["VoxClipCore", "VoxClipMedia", "VoxClipSceneClient", .product(name: "ArgumentParser", package: "swift-argument-parser")],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Sources/VoxClip/Info.plist"])]
        ),
        // Scenes (doc/spec/scenes.md). VoxClipSceneClient is what VoxClip links: process control, shared memory, the
        // checker, and no WebKit. voxclip-scene is the sealed helper it starts (Contents/Helpers in the app); its
        // Info.plist gives the App Sandbox a bundle identifier.
        .target(name: "CSceneShim"),
        .target(name: "VoxClipSceneClient", dependencies: ["CSceneShim"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(
            name: "voxclip-scene", dependencies: ["VoxClipSceneClient"], exclude: ["Info.plist"],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [.linkedFramework("WebKit"), .linkedFramework("AppKit"),
                             .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Sources/voxclip-scene/Info.plist"])]
        ),
        // Test only: stands in for VoxClip (opens a scene, waits to be killed) to show that its helper ends with it.
        .executableTarget(name: "scene-test-parent", dependencies: ["VoxClipSceneClient"], path: "Tests/SceneTestParent",
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "VoxClipTestSupport", dependencies: ["VoxClipCore"], path: "Tests/VoxClipTestSupport", swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "VoxClipCoreTests", dependencies: ["VoxClipCore", "VoxClipMedia", "VoxClipTestSupport"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "VoxClipAppTests", dependencies: ["VoxClip", "VoxClipCore", "VoxClipMedia", "VoxClipTestSupport"], swiftSettings: [.swiftLanguageMode(.v6)]),
        // Test only: videos with a known person mask (the generated photos in shared/fixtures/person-mask, moved by
        // closed-form motion) and the scores. Optimised even in debug builds: scoring walks every pixel.
        .target(name: "PersonMaskTestSupport", path: "Tests/PersonMaskTestSupport",
                swiftSettings: [.swiftLanguageMode(.v6), .unsafeFlags(["-O"])]),
        .testTarget(name: "VoxClipMediaTests", dependencies: ["VoxClipMedia", "voxclip-cli", "PersonMaskTestSupport", "VoxClipTestSupport"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        // The page fixtures are in shared/fixtures/scenes; no SwiftPM resources (architecture.md section 2.2).
        .testTarget(name: "VoxClipSceneClientTests", dependencies: ["VoxClipSceneClient"], exclude: ["sandbox-no-network.entitlements"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        // The drawn scene frames (VoxClipMedia/Scenes): the cache's files and keys, the scenes' folders, and drawing pages.
        .testTarget(name: "VoxClipScenesTests", dependencies: ["VoxClipCore", "VoxClipMedia", "VoxClipSceneClient", "PersonMaskTestSupport"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
