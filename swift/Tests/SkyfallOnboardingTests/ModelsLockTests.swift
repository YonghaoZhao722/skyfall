import Foundation
import SkyfallCore
import SkyfallOnboarding
import XCTest

// ---------------------------------------------------------------------------
// models.lock parsing: sections, optional keys, error paths, and the
// committed lock in config/ (the manifest the app ships).
// ---------------------------------------------------------------------------

final class ModelsLockTests: XCTestCase {
    private static let sample = """
    # comment lines and blank lines are ignored

    [model]
    id: gemma-4-E2B-skyfall_coreai_4k
    name: Gemma 4 E2B Skyfall (Core AI, 4k context)
    dest: gemma-4-E2B-skyfall_coreai_4k.litertlm
    url: https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai/resolve/3b011f7cc4efee7ea2b7d17cc629ec04f8060104/gemma-4-E2B-skyfall_coreai_4k.litertlm
    sha256: b2fd0e7f8ec13f99b446b1d618459e7c1ad8da1b46f08f08c858293e
    bytes: 3193123456
    license: Apache-2.0
    license_url: https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai#licence
    gated: false

    [voice]
    id: sherpa-onnx-runtime
    name: sherpa-onnx runtime (macOS arm64, shared)
    dest: voice/sherpa-onnx
    archive: sherpa-onnx-v2.0.4-osx-arm64-shared.tar.bz2
    url: https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-arm64-shared.tar.bz2
    sha256: c90700
    bytes: 488251891
    license: Apache-2.0
    license_url: https://github.com/k2-fsa/sherpa-onnx/blob/master/LICENSE
    gated: false

    id: silero-vad
    name: Silero VAD v5
    dest: voice/silero_vad_v5.onnx
    url: https://github.com/snakers4/silero-vad/raw/master/src/silero_vad/data/silero_vad_v5.onnx
    sha256: 6b99
    bytes: 2313101
    license: MIT
    license_url: https://github.com/snakers4/silero-vad/blob/master/LICENSE
    gated: false
    """

    func testParsesSectionsAndOptionalKeys() throws {
        let lock = try ModelsLock.parse(Self.sample)
        XCTAssertEqual(lock.artifacts.count, 3)
        XCTAssertEqual(lock.model.count, 1)
        XCTAssertEqual(lock.voice.count, 2)

        let model = try XCTUnwrap(lock.model.first)
        XCTAssertEqual(model.id, "gemma-4-E2B-skyfall_coreai_4k")
        XCTAssertEqual(model.group, "model")
        XCTAssertEqual(model.dest, "gemma-4-E2B-skyfall_coreai_4k.litertlm")
        XCTAssertEqual(model.bytes, 3_193_123_456)
        XCTAssertNil(model.archive)
        XCTAssertFalse(model.gated)
        XCTAssertEqual(model.sizeLabel, "3.2 GB")

        let runtime = try XCTUnwrap(lock.voice.first { $0.id == "sherpa-onnx-runtime" })
        XCTAssertEqual(runtime.archive, "sherpa-onnx-v2.0.4-osx-arm64-shared.tar.bz2")

        let vad = try XCTUnwrap(lock.voice.first { $0.id == "silero-vad" })
        XCTAssertEqual(vad.dest, "voice/silero_vad_v5.onnx")
        XCTAssertEqual(vad.sizeLabel, "2 MB")
    }

    func testMissingRequiredKeyThrows() {
        let broken = """
        [model]
        id: x
        name: X
        dest: x.bin
        url: https://example.com/x.bin
        sha256: aa
        bytes: 10
        license: MIT
        """
        XCTAssertThrowsError(try ModelsLock.parse(broken)) { error in
            XCTAssertEqual(error as? ModelsLock.LockError, .missingKey("id/name/dest/url/sha256/bytes/license/license_url"))
        }
    }

    func testNonIntegerBytesThrows() {
        let broken = """
        [model]
        id: x
        name: X
        dest: x.bin
        url: https://example.com/x.bin
        sha256: aa
        bytes: lots
        license: MIT
        license_url: https://example.com
        """
        XCTAssertThrowsError(try ModelsLock.parse(broken)) { error in
            XCTAssertEqual(error as? ModelsLock.LockError, .missingKey("bytes (integer)"))
        }
    }

    func testEmptyInputThrows() {
        XCTAssertThrowsError(try ModelsLock.parse("# nothing but comments\n")) { error in
            XCTAssertEqual(error as? ModelsLock.LockError, .missingKey("at least one artifact"))
        }
    }

    /// The committed manifest parses and carries the real artifacts.
    func testCommittedLockParses() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SkyfallOnboardingTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // swift
            .deletingLastPathComponent() // repo root
        let lock = try ModelsLock.load(url: repoRoot.appendingPathComponent("config/models.lock"))
        // The app loads this one name on macOS 27+ (NPU).
        XCTAssertEqual(lock.model.map(\.dest), [SkyfallCore.LITERT_COREAI_MODEL_FILENAME])
        // Another file under the version of the first model would be offered as
        // an update to itself, and its download would go on with the old bytes.
        let model = try XCTUnwrap(lock.model.first)
        XCTAssertEqual(model.sha256 == InstalledModel.first.sha256, model.version == InstalledModel.firstVersion)
        XCTAssertEqual(model.sha256 == InstalledModel.first.sha256, model.id == "gemma-4-E2B-skyfall_coreai_4k")
        let gpuLock = try ModelsLock.load(url: repoRoot.appendingPathComponent("config/models-macos26.lock"))
        // The app loads this one name on macOS 26 (Metal GPU).
        XCTAssertEqual(gpuLock.model.map(\.dest), [SkyfallCore.LITERT_GPU_MODEL_FILENAME])
        let activeLock = try ModelsLock.bundledOrRepo()
        XCTAssertEqual(activeLock.model.map(\.dest), [SkyfallCore.LITERT_MODEL_FILENAME])
        for manifest in [lock, gpuLock] {
            XCTAssertEqual(manifest.qwen3ASR.map(\.id), ["qwen3-asr-0.6b-int8"])
            XCTAssertEqual(
                manifest.qwen3ASRStack.map(\.id),
                ["sherpa-onnx-runtime", "silero-vad-v5", "qwen3-asr-0.6b-int8"]
            )
        }
        // Speech, TTS, and multilingual ASR entries must stay in sync across both manifests.
        XCTAssertEqual(gpuLock.voice, lock.voice)
        XCTAssertEqual(gpuLock.tts, lock.tts)
        XCTAssertEqual(gpuLock.qwen3ASR, lock.qwen3ASR)
        for artifact in lock.artifacts + gpuLock.artifacts {
            XCTAssertFalse(artifact.id.isEmpty)
            XCTAssertFalse(artifact.url.isEmpty)
            // The updater reads every release of the app's repository, and one
            // whose tag is not a version stops all updates.
            XCTAssertFalse(artifact.url.contains("/PycKamil/skyfall/releases/"), artifact.id)
            // These tags get their files replaced, which breaks the checksum
            // in every shipped app.
            for tag in ["/asr-models/", "/tts-models/", "/resolve/main/"] {
                XCTAssertFalse(artifact.url.contains(tag), "\(artifact.id) can change at \(artifact.url)")
            }
            XCTAssertFalse(artifact.sha256.isEmpty)
            XCTAssertGreaterThan(artifact.bytes, 0)
            XCTAssertFalse(artifact.license.isEmpty)
            XCTAssertFalse(artifact.licenseURL.isEmpty)
        }
    }
}