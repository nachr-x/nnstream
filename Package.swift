// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "nnStream",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "nnStream", targets: ["NNStreamApp"])
    ],
    targets: [
        .target(
            name: "NNStreamShared",
            path: "shared",
            exclude: [
                "CMakeLists.txt",
                "tests"
            ],
            sources: ["src"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("include"),
                .unsafeFlags(["-O2"])
            ]
        ),
        .target(
            name: "NNStreamCoreBridge",
            dependencies: ["NNStreamShared"],
            path: "client-mac/Sources/NNStreamCoreBridge",
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("../../../shared/include"),
                .unsafeFlags(["-O2"])
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .executableTarget(
            name: "NNStreamApp",
            dependencies: ["NNStreamCoreBridge"],
            path: "client-mac/Sources/NNStreamApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("GameController"),
                .linkedFramework("CoreHaptics")
            ]
        )
    ],
    cxxLanguageStandard: .cxx20
)
