// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "skyfall",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "skyfall", targets: ["skyfall"]),
        .library(name: "SkyfallVoice", targets: ["SkyfallVoice"]),
        .executable(name: "skyfall-voice-bench", targets: ["skyfall-voice-bench"]),
        // Round 7: the overlay GUI. SkyfallSession is the UI-independent
        // session layer (event stream + Real/Demo drivers); SkyfallApp is the
        // agent app (panels, views, menu bar extra).
        .library(name: "SkyfallSession", targets: ["SkyfallSession"]),
        .executable(name: "SkyfallApp", targets: ["SkyfallApp"]),
        .executable(name: "SkyfallFixtureApp", targets: ["SkyfallFixtureApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // Replaces the installed app: exact, so a new version is read first.
        .package(url: "https://github.com/mxcl/AppUpdater", exact: "4.2.2"),
    ],
    targets: [
        .target(name: "SkyfallLiteRT"),
        .target(name: "SkyfallCore", dependencies: ["SkyfallLiteRT"]),
        // Pinned sherpa-onnx c-api.h (v2.0.4) as an imported C target: the
        // real structs for SkyfallVoice's dlopen'd function table.
        // Header-only; the dylib itself is loaded at runtime.
        .target(name: "CSherpaOnnx", publicHeadersPath: "include"),
        // sizeof/offsetof probe for the layout unit tests (see
        // SherpaStructTests).
        .target(name: "SherpaLayoutProbe", dependencies: ["CSherpaOnnx"]),
        .executableTarget(
            name: "skyfall",
            dependencies: [
                "SkyfallCore",
                "SkyfallTaskBench",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        // Whole tasks through the live loop, against simulated apps.
        .target(name: "SkyfallTaskBench", dependencies: ["SkyfallCore", "SkyfallSession"]),
        // Round 6 voice spike: measurement-only targets. The default
        // `swift build` of the existing targets is unaffected;
        // skyfall-voice-bench dlopen's sherpa-onnx at runtime like
        // SkyfallLiteRT does.
        .target(name: "SkyfallVoice", dependencies: ["SkyfallCore", "CSherpaOnnx"]),
        .executableTarget(
            name: "skyfall-voice-bench",
            dependencies: [
                "SkyfallVoice",
                "SkyfallCore",
                // Round 10: the latency-e2e bench feeds WAVs through the
                // real session pipeline.
                "SkyfallSession",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "SkyfallL10n",
            resources: [.process("Resources")]
        ),
        // Round 9: first-run onboarding (model download manager,
        // permissions, prepare step).
        .target(
            name: "SkyfallOnboarding",
            dependencies: ["SkyfallCore", "SkyfallLiteRT", "SkyfallSession", "SkyfallL10n", "SkyfallVoice"],
            resources: [.copy("Resources/app_icon_mark.png")]
        ),
        // Round 7: the session layer and the agent app.
        .target(name: "SkyfallSession", dependencies: ["SkyfallCore", "SkyfallVoice"]),
        .executableTarget(name: "SkyfallApp", dependencies: [
            "SkyfallSession", "SkyfallOnboarding", "SkyfallVoice", "SkyfallL10n",
            .product(name: "AppUpdater", package: "AppUpdater"),
        ]),
        // Round 12: the test fixture app for live control (buttons, text
        // field, list, delete needing confirmation, undo stack). Never driven
        // by the unit tests unless a gated real-input run explicitly targets it.
        .executableTarget(name: "SkyfallFixtureApp"),
        .testTarget(name: "SkyfallCoreTests", dependencies: ["SkyfallCore", "SkyfallLiteRT"]),
        .testTarget(name: "SkyfallVoiceTests", dependencies: ["SkyfallVoice", "SherpaLayoutProbe"]),
        .testTarget(name: "SkyfallTaskBenchTests", dependencies: ["SkyfallTaskBench"]),
        .testTarget(name: "SkyfallSessionTests", dependencies: ["SkyfallSession"]),
        .testTarget(name: "SkyfallAppTests", dependencies: ["SkyfallApp", "SkyfallL10n"]),
    .testTarget(
        name: "SkyfallOnboardingTests",
        dependencies: ["SkyfallOnboarding", "SkyfallL10n"]
    ),
    ]
)