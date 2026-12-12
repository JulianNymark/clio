// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Clio",
    platforms: [
        .macOS(.v14)  // macOS 14 (Sonoma) minimum, Sequoia compatible
    ],
    products: [
        // Executable app
        .executable(
            name: "Clio",
            targets: ["Clio"]
        ),
    ],
    dependencies: [
        // FluidAudio: Apache-2.0 Swift SDK for on-device speaker
        // diarization (CoreML / Apple Neural Engine). Replaces the
        // pyannote.audio Python subprocess + HuggingFace-token UX.
        // 0.18.x ships the pyannote/speaker-diarization-community-1
        // offline pipeline (VBx clustering, constrained assignment), which is
        // a material accuracy improvement over the 3.1-era pipeline used
        // before. See `docs/no_anonymizer_v2_implementasjon.md` and
        // `FluidDiarizationService.swift`.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            from: "0.18.6"),
        // WhisperKit (argmax-oss-swift): on-device speech-to-text via
        // CoreML / Apple Neural Engine. Replaces the no-transcribe Python
        // subprocess bridge — no embedded interpreter, no second Mach-O
        // executable, so no app-sandbox entitlement conflict with the
        // main app's own sandbox. See ADR for the embedded-Python
        // sandbox dead end this replaces.
        .package(
            url: "https://github.com/argmaxinc/argmax-oss-swift.git",
            from: "0.9.0"),
        // VibeVoice-ASR (Microsoft, MIT) through the Swift MLX audio stack:
        // joint speaker-attributed transcription used as the model-based
        // diarization engine. No Python runtime.
        .package(
            url: "https://github.com/Blaizzy/mlx-audio-swift.git",
            from: "0.2.0"),
        .package(
            url: "https://github.com/ml-explore/mlx-swift.git",
            from: "0.33.0"),
    ],
    targets: [
        // Executable app target (combines all sources)
        .executableTarget(
            name: "Clio",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLX", package: "mlx-swift"),
            ],
            path: "Sources/Clio",
            linkerSettings: [
                .linkedFramework("MultipeerConnectivity"),
            ]
        ),
        // Unit tests for pure, hardware-independent logic (sidecar parsing,
        // transcript merge, transfer stem matching). Uses `@testable import`
        // to reach internal symbols on the executable target.
        .testTarget(
            name: "ClioTests",
            dependencies: ["Clio"],
            path: "tests/ClioTests"
        ),
    ]
)
