import CryptoKit
import Foundation
import SkyfallCore
import SkyfallOnboarding
import XCTest

// ---------------------------------------------------------------------------
// OnboardingControllerTests — the controller's own orchestration: the terms
// gate on the download loop, the installed-model scan and its cache, and
// model removal (installed destinations, extracted directories, staged
// files). The terms gate is controller-level on purpose: every path into a
// download — the step's button, the keyboard, the autopilot — goes through
// runDownloads.
// ---------------------------------------------------------------------------

@MainActor
final class OnboardingControllerTests: XCTestCase {
    private var tmp: URL!
    private var modelsRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("skyfall.controller-tests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        modelsRoot = tmp.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        // A path, not a name: a named suite leaves a file in ~/Library/Preferences
        // even after its domain is removed.
        suiteName = NSTemporaryDirectory() + "skyfall.onboarding.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        // The controller's model root is SkyfallCore.modelRoot(); point it
        // at the sandbox so the scan and removal see the test's files.
        setenv("SKYFALL_MODEL_PATH", modelsRoot.path, 1)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        unsetenv("SKYFALL_MODEL_PATH")
        try? FileManager.default.removeItem(at: tmp)
    }

    private func controller(
        _ artifacts: [ModelArtifact], manager: DownloadManager = DownloadManager()
    ) throws -> OnboardingController {
        try OnboardingController(
            state: OnboardingState(defaults: defaults),
            lock: try ModelsLock.parse(Self.lockText(artifacts)),
            manager: manager
        )
    }

    /// Serializes the artifacts back into lock text (the parser is the
    /// public way in; the memberwise init is internal).
    private static func lockText(_ artifacts: [ModelArtifact]) -> String {
        var lines: [String] = []
        var group = ""
        for artifact in artifacts {
            if artifact.group != group {
                lines.append("[\(artifact.group)]")
                group = artifact.group
            }
            lines += [
                "id: \(artifact.id)",
                "name: \(artifact.name)",
                "dest: \(artifact.dest)",
                "url: \(artifact.url)",
                "sha256: \(artifact.sha256)",
                "bytes: \(artifact.bytes)",
                "license: \(artifact.license)",
                "license_url: \(artifact.licenseURL)",
                "gated: \(artifact.gated)",
            ]
            if let archive = artifact.archive {
                lines.append("archive: \(archive)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func artifact(
        id: String = "thing", group: String = "model", dest: String,
        archive: String? = nil, sha256: String = "aa"
    ) -> ModelArtifact {
        ModelArtifact(
            id: id, group: group, name: "Thing", dest: dest, archive: archive,
            url: "http://127.0.0.1:1/none.bin", sha256: sha256, bytes: 1,
            license: "MIT", licenseURL: "https://example.com", gated: false
        )
    }

    // MARK: Terms gate

    func testModelDownloadRefusedWithoutAcceptedTerms() async throws {
        let subject = try controller([artifact(dest: "thing.bin")])
        XCTAssertFalse(subject.state.acceptedTerms)
        let result = await subject.runDownloads(artifacts: subject.artifacts(includeVoice: false))
        XCTAssertEqual(result.error as? DownloadStartError, .termsNotAccepted)
        XCTAssertFalse(result.verified)
        XCTAssertTrue(
            subject.state.downloadStatuses.isEmpty,
            "the gate refuses before any status starts"
        )
        XCTAssertFalse(subject.state.acceptedTerms, "the refusal does not record acceptance")
    }

    /// The app starts voice on this: it must come once the files are there,
    /// and not for a download that failed.
    func testInstalledModelsAreAnnounced() async throws {
        let file = modelsRoot.appendingPathComponent("thing.bin")
        try Data([7]).write(to: file)
        let sha = try XCTUnwrap(DownloadManager.sha256OfFile(file))
        let there = artifact(dest: "thing.bin", sha256: sha)
        let failing = artifact(id: "gone", group: "voice", dest: "gone.bin")
        let subject = try controller([there, failing])
        subject.state.setAcceptedTerms(true)
        var statuses: [DownloadArtifactStatus?] = []
        subject.modelsInstalled = { statuses.append(subject.state.downloadStatuses["thing"]) }

        _ = await subject.runDownloads(artifacts: [failing])
        XCTAssertTrue(statuses.isEmpty)
        _ = await subject.runDownloads(artifacts: [there, failing])
        XCTAssertEqual(statuses, [.verified])
    }

    func testAcceptedTermsLetTheModelThrough() async throws {
        // The gate passes; the download itself fails against the dead port
        // (nothing listens there) — a per-artifact failure, not the terms
        // refusal.
        let subject = try controller([artifact(dest: "thing.bin")])
        subject.state.setAcceptedTerms(true)
        let result = await subject.runDownloads(artifacts: subject.artifacts(includeVoice: false))
        XCTAssertFalse(result.error is DownloadStartError)
        XCTAssertFalse(result.verified)
        let status = subject.state.downloadStatuses["thing"]
        guard case .failed = status else {
            XCTFail("expected .failed, got \(String(describing: status))")
            return
        }
    }

    func testPauseStopsTheArtifactsAfterIt() async throws {
        let first = "http://127.0.0.1:1/first.bin", second = "http://127.0.0.1:1/second.bin"
        let body = Data(repeating: 7, count: 1000)
        StubDownloadProtocol.reset()
        StubDownloadProtocol.install(.init(url: first, body: body))
        StubDownloadProtocol.install(.init(url: second, body: body))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubDownloadProtocol.self]
        let manager = DownloadManager(session: URLSession(configuration: configuration))
        manager.onPhase = { [weak manager] phase in
            if phase == .verifying { manager?.pause() }
        }
        let sha = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        func item(_ id: String, _ url: String) -> ModelArtifact {
            ModelArtifact(
                id: id, group: "voice", name: id, dest: "\(id).bin", archive: nil, url: url,
                sha256: sha, bytes: 1000, license: "MIT", licenseURL: "https://example.com", gated: false
            )
        }
        let subject = try controller([item("first", first), item("second", second)], manager: manager)
        let result = await subject.runDownloads(artifacts: subject.lock.voice)
        XCTAssertFalse(result.verified)
        XCTAssertNil(result.error)
        XCTAssertEqual(StubDownloadProtocol.requestCount(for: second), 0)

        manager.onPhase = nil
        let resumed = await subject.runDownloads(artifacts: subject.lock.voice)
        XCTAssertTrue(resumed.verified)
        XCTAssertEqual(StubDownloadProtocol.requestCount(for: first), 1, "resumed without downloading again")
    }

    func testVoiceOnlySelectionNeedsNoTerms() async throws {
        // The gate belongs to the model license: a model artifact requires
        // it, a voice-only selection does not.
        let subject = try controller([
            artifact(dest: "thing.bin"),
            artifact(id: "voice", group: "voice", dest: "voice/sherpa", archive: "sherpa.tar.bz2"),
        ])
        XCTAssertFalse(subject.state.acceptedTerms)
        let result = await subject.runDownloads(
            artifacts: subject.artifacts(includeVoice: true).filter { $0.group == "voice" }
        )
        XCTAssertFalse(result.error is DownloadStartError)
    }

    // MARK: Launch

    func testFinishedSetupReopensWhenTheModelIsMissing() throws {
        // The fixture artifact declares this size; presence is checked by size.
        let body = Data(count: 1)
        let subject = try controller([artifact(dest: "thing.bin")])
        XCTAssertNotNil(subject.launchStep())
        subject.state.markCompleted(OnboardingStep.allCases)
        XCTAssertEqual(subject.launchStep(), OnboardingStep.download)
        try body.write(to: modelsRoot.appendingPathComponent("thing.bin"))
        XCTAssertNil(subject.launchStep())
    }

    // MARK: Installed scan

    func testCheckInstalledHashesAndCaches() async throws {
        let body = Data("verify me".utf8)
        let dest = modelsRoot.appendingPathComponent("thing.bin")
        try body.write(to: dest)
        let sha = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let subject = try controller([artifact(dest: "thing.bin", sha256: sha)])

        // A local box so the @Sendable progress callback can report.
        final class Box: @unchecked Sendable { var fractions: [Double] = [] }
        let box = Box()

        let first = await subject.checkInstalled(
            subject.artifacts(includeVoice: false)
        ) { _, fraction in box.fractions.append(fraction) }
        XCTAssertEqual(first["thing"], true)
        XCTAssertFalse(box.fractions.isEmpty, "the first scan hashes and reports progress")
        let afterFirst = box.fractions.count

        // The stat has not moved: the second scan is served from the cache —
        // no re-hash, no progress callbacks.
        let second = await subject.checkInstalled(
            subject.artifacts(includeVoice: false)
        ) { _, _ in }
        XCTAssertEqual(second["thing"], true)
        XCTAssertEqual(box.fractions.count, afterFirst, "the cached scan never re-hashes")

        // The file changed (size moved): the cache is invalidated and the
        // new content no longer matches the checksum.
        try (try Data(contentsOf: dest) + Data("!".utf8)).write(to: dest)
        let third = await subject.checkInstalled(
            subject.artifacts(includeVoice: false)
        ) { _, _ in }
        XCTAssertEqual(third["thing"], false, "a changed file invalidates the cache")
    }

    func testArchiveInstalledWhenDirectoryHoldsFiles() async throws {
        // The archive's single top-level directory, named after the archive.
        let voice = modelsRoot.appendingPathComponent("voice/sherpa/sherpa")
        let subject = try controller([
            artifact(id: "voice", group: "voice", dest: "voice/sherpa", archive: "sherpa.tar.bz2")
        ])
        // An extracted archive is installed when its extracted directory
        // holds files — no hashing needed.
        try FileManager.default.createDirectory(at: voice, withIntermediateDirectories: true)
        try Data("dylib".utf8).write(to: voice.appendingPathComponent("libsherpa.dylib"))
        let full = await subject.checkInstalled(
            subject.artifacts(includeVoice: true)
        ) { _, _ in }
        XCTAssertEqual(full["voice"], true)
        // An empty directory is not installed.
        try FileManager.default.removeItem(at: voice)
        try FileManager.default.createDirectory(at: voice, withIntermediateDirectories: true)
        let empty = await subject.checkInstalled(
            subject.artifacts(includeVoice: true)
        ) { _, _ in }
        XCTAssertEqual(empty["voice"], false)
    }

    func testArchiveInSharedFolderNotInstalledBySiblings() async throws {
        // Parakeet's dest is the shared voice/ folder. Other artifacts' files
        // there (the VAD model, the runtime) must not count as Parakeet.
        let voice = modelsRoot.appendingPathComponent("voice")
        try FileManager.default.createDirectory(
            at: voice.appendingPathComponent("sherpa-onnx"), withIntermediateDirectories: true)
        try Data("vad".utf8).write(to: voice.appendingPathComponent("silero_vad_v5.onnx"))
        let parakeet = artifact(
            id: "parakeet", group: "voice", dest: "voice", archive: "parakeet-int8.tar.bz2")
        let subject = try controller([parakeet])

        let before = await subject.checkInstalled(subject.artifacts(includeVoice: true)) { _, _ in }
        XCTAssertEqual(before["parakeet"], false, "sibling files are not the extracted model")
        XCTAssertFalse(subject.manager.isPresent(parakeet, modelsRoot: modelsRoot))

        let extracted = voice.appendingPathComponent("parakeet-int8")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        try Data("encoder".utf8).write(to: extracted.appendingPathComponent("encoder.int8.onnx"))
        let after = await subject.checkInstalled(subject.artifacts(includeVoice: true)) { _, _ in }
        XCTAssertEqual(after["parakeet"], true)
        XCTAssertTrue(subject.manager.isPresent(parakeet, modelsRoot: modelsRoot))
    }

    func testRemovingSharedFolderArchiveKeepsSiblings() throws {
        let voice = modelsRoot.appendingPathComponent("voice")
        let parakeet = artifact(
            id: "parakeet", group: "voice", dest: "voice", archive: "parakeet-int8.tar.bz2")
        let subject = try controller([parakeet])
        let extracted = voice.appendingPathComponent("parakeet-int8")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        try Data("encoder".utf8).write(to: extracted.appendingPathComponent("encoder.int8.onnx"))
        // A file in voice/ that is not part of this lock (e.g. a user's own).
        try Data("keep".utf8).write(to: voice.appendingPathComponent("notes.txt"))

        _ = subject.removeDownloadedModels()

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: extracted.path), "the extracted model is removed")
        XCTAssertTrue(
            fm.fileExists(atPath: voice.appendingPathComponent("notes.txt").path),
            "the shared folder's other contents survive"
        )
    }

    // MARK: Removal

    func testRemoveDownloadedModelsRemovesDestinationsAndStagedFiles() throws {
        let model = artifact(dest: "thing.bin")
        let voice = artifact(id: "voice", group: "voice", dest: "voice/sherpa", archive: "sherpa.tar.bz2")
        let subject = try controller([model, voice])

        // An installed model and its staged copy (staging lives beside the
        // model root, one directory per artifact).
        try Data(repeating: 7, count: 1500).write(
            to: modelsRoot.appendingPathComponent("thing.bin"))
        let modelStaging = subject.manager.stagedURL(for: model, modelsRoot: modelsRoot)
        try FileManager.default.createDirectory(
            at: modelStaging.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(repeating: 7, count: 500).write(to: modelStaging)
        // The extracted archive directory and the archive's staged file.
        let sherpa = modelsRoot
            .appendingPathComponent("voice/sherpa/sherpa")
        try FileManager.default.createDirectory(at: sherpa, withIntermediateDirectories: true)
        try Data("dylib bytes".utf8).write(
            to: sherpa.appendingPathComponent("libsherpa.dylib"))
        let voiceStaging = subject.manager.stagedURL(for: voice, modelsRoot: modelsRoot)
        try Data("archive bytes".utf8).write(to: voiceStaging)

        let label = subject.removeDownloadedModels()

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: modelsRoot.appendingPathComponent("thing.bin").path))
        XCTAssertFalse(fm.fileExists(atPath: modelStaging.path))
        XCTAssertFalse(
            fm.fileExists(atPath: modelsRoot.appendingPathComponent(voice.dest).path),
            "the extracted directory is gone"
        )
        XCTAssertFalse(fm.fileExists(atPath: voiceStaging.path))
        XCTAssertTrue(label.contains("freed"), "got \(label)")
    }

    // MARK: Packages (Settings › Models)

    /// The bug: removed files kept their recorded "verified", so setup said
    /// "Installed" and offered no download.
    func testRemovedPackageCanBeDownloadedAgain() async throws {
        let body = Data([7])
        let file = modelsRoot.appendingPathComponent("thing.bin")
        try body.write(to: file)
        let sha = try XCTUnwrap(DownloadManager.sha256OfFile(file))
        let other = modelsRoot.appendingPathComponent("voice.bin")
        try body.write(to: other)
        let cache = modelsRoot.appendingPathComponent("litert-cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try body.write(to: cache.appendingPathComponent("compiled"))
        let subject = try controller([
            artifact(dest: "thing.bin", sha256: sha),
            artifact(id: "voice", group: "voice", dest: "voice.bin", sha256: sha),
        ])
        subject.state.setAcceptedTerms(true)
        _ = await subject.runDownloads(artifacts: subject.lock.artifacts)
        let language = try XCTUnwrap(subject.packages.first { $0.kind == .language })
        let voice = try XCTUnwrap(subject.packages.first { $0.kind == .voice })
        XCTAssertEqual(subject.status(of: language), .installed)
        var announced = 0
        subject.modelsRemoved = { announced += 1 }

        XCTAssertEqual(subject.remove(language), 2, "the model and what was compiled from it")
        XCTAssertEqual(announced, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertEqual(subject.status(of: language), .notInstalled)
        XCTAssertEqual(subject.state.downloadStatuses["thing"], .pending)
        XCTAssertEqual(subject.status(of: voice), .installed, "the other package stays")
        XCTAssertEqual(subject.state.downloadStatuses["voice"], .verified)
    }

    func testFilesRemovedByHandAreOfferedAgain() throws {
        let subject = try controller([artifact(dest: "thing.bin")])
        subject.state.setDownloadStatus(.verified, for: "thing")
        subject.reconcileStatuses()
        XCTAssertEqual(subject.state.downloadStatuses["thing"], .pending)
    }

    func testPackageStatusFollowsTheFilesAndTheFailure() async throws {
        let subject = try controller([
            ModelArtifact(
                id: "v", group: "voice", name: "v", dest: "v.bin", archive: nil,
                url: "http://127.0.0.1:1/none.bin", sha256: "aa", bytes: 1000,
                license: "MIT", licenseURL: "https://example.com", gated: false
            ),
        ])
        let voice = try XCTUnwrap(subject.packages.first)
        XCTAssertEqual(subject.status(of: voice), .notInstalled)
        let staged = subject.manager.stagedURL(for: voice.artifacts[0], modelsRoot: modelsRoot)
        try FileManager.default.createDirectory(
            at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 400).write(to: staged)
        XCTAssertEqual(subject.status(of: voice), .partial(received: 400))

        _ = await subject.runDownloads(artifacts: voice.artifacts)
        guard case .failed = subject.status(of: voice) else {
            return XCTFail("got \(subject.status(of: voice))")
        }
        subject.remove(voice)
        XCTAssertEqual(subject.status(of: voice), .notInstalled)
    }

    func testSecondDownloadAndRemovalWaitForTheFirst() async throws {
        let url = "http://127.0.0.1:1/one.bin"
        let body = Data(repeating: 7, count: 1000)
        StubDownloadProtocol.reset()
        StubDownloadProtocol.install(.init(url: url, body: body))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubDownloadProtocol.self]
        let manager = DownloadManager(session: URLSession(configuration: configuration))
        let sha = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let subject = try controller([
            ModelArtifact(
                id: "one", group: "voice", name: "one", dest: "one.bin", archive: nil, url: url,
                sha256: sha, bytes: 1000, license: "MIT", licenseURL: "https://example.com", gated: false
            ),
        ], manager: manager)
        let voice = try XCTUnwrap(subject.packages.first)
        async let first = subject.runDownloads(artifacts: voice.artifacts)
        while !subject.state.isDownloading { await Task.yield() }
        let second = await subject.runDownloads(artifacts: voice.artifacts)
        XCTAssertEqual(second.error as? DownloadStartError, .alreadyRunning)
        let result = await first
        XCTAssertTrue(result.verified)
        XCTAssertFalse(subject.state.isDownloading)
        XCTAssertEqual(StubDownloadProtocol.requestCount(for: url), 1)
        XCTAssertEqual(subject.status(of: voice), .installed)
    }

    func testDownloadDuringAnotherWaitsAndThenRuns() async throws {
        let body = Data(repeating: 7, count: 1000)
        let sha = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        StubDownloadProtocol.reset()
        func item(_ id: String, _ group: String) -> ModelArtifact {
            let url = "http://127.0.0.1:1/\(id).bin"
            StubDownloadProtocol.install(.init(url: url, body: body))
            return ModelArtifact(
                id: id, group: group, name: id, dest: "\(id).bin", archive: nil, url: url,
                sha256: sha, bytes: 1000, license: "MIT", licenseURL: "https://example.com", gated: false
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubDownloadProtocol.self]
        let subject = try controller(
            [item("lang", "model"), item("speech", "voice")],
            manager: DownloadManager(session: URLSession(configuration: configuration)))
        subject.state.setAcceptedTerms(true)
        let language = subject.packages[0], voice = subject.packages[1]
        async let first = subject.runDownloads(artifacts: language.artifacts)
        while !subject.state.isDownloading { await Task.yield() }
        subject.startDownload(voice)
        XCTAssertEqual(subject.status(of: voice), .queued)
        subject.cancelQueued(voice)
        XCTAssertEqual(subject.status(of: voice), .notInstalled)
        subject.startDownload(voice)
        _ = await first
        for _ in 0..<500 where subject.status(of: voice) != .installed {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(subject.status(of: language), .installed)
        XCTAssertEqual(subject.status(of: voice), .installed)
        XCTAssertTrue(subject.state.queued.isEmpty)
    }

    // MARK: Shared voice artifacts (Parakeet & Qwen3-ASR)

    private func sharedVoiceArtifacts() -> [ModelArtifact] {
        [
            artifact(id: "sherpa-onnx-runtime", group: "voice", dest: "voice/sherpa-onnx", archive: "sherpa.tar.bz2"),
            artifact(id: "parakeet-tdt-0.6b-v3-int8", group: "voice", dest: "voice", archive: "parakeet.tar.bz2"),
            artifact(id: "silero-vad-v5", group: "voice", dest: "voice/silero_vad_v5.onnx"),
            artifact(id: "qwen3-asr-0.6b-int8", group: "qwen3asr", dest: "voice", archive: "qwen3-asr.tar.bz2"),
        ]
    }

    private func installFake(_ artifact: ModelArtifact, manager: DownloadManager) throws {
        let dest = manager.installedURL(artifact, modelsRoot: modelsRoot)
        let data = Data(repeating: 1, count: max(1, Int(artifact.bytes)))
        if artifact.archive != nil {
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try data.write(to: dest.appendingPathComponent("weights.onnx"))
        } else {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest)
        }
    }

    func testSharedVoiceFilesDoNotMakeUnstartedPackagePaused() throws {
        let artifacts = sharedVoiceArtifacts()
        let subject = try controller(artifacts)
        let parakeetPkg = try XCTUnwrap(subject.packages.first { $0.kind == .voice })
        let qwenPkg = try XCTUnwrap(subject.packages.first { $0.kind == .qwen3ASR })

        // Install Parakeet (runtime + parakeet + vad): Qwen3-ASR has not been
        // started, so shared files must not make it appear paused (.partial).
        for item in parakeetPkg.artifacts {
            try installFake(item, manager: subject.manager)
        }
        XCTAssertEqual(subject.status(of: parakeetPkg), .installed)
        XCTAssertEqual(subject.status(of: qwenPkg), .notInstalled)

        // Once Qwen3-ASR has its own staged download bytes, it reports .partial.
        let qwenOnly = try XCTUnwrap(artifacts.first { $0.id == "qwen3-asr-0.6b-int8" })
        let staged = subject.manager.stagedURL(for: qwenOnly, modelsRoot: modelsRoot)
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 256).write(to: staged)
        if case .partial(let received) = subject.status(of: qwenPkg) {
            XCTAssertGreaterThan(received, 0)
        } else {
            XCTFail("Expected .partial when Qwen3-ASR has staged bytes, got \(subject.status(of: qwenPkg))")
        }

        // Reverse: only Qwen3-ASR installed -> Parakeet is .notInstalled, not .partial.
        try FileManager.default.removeItem(at: staged)
        _ = subject.remove(parakeetPkg)
        for item in qwenPkg.artifacts {
            try installFake(item, manager: subject.manager)
        }
        XCTAssertEqual(subject.status(of: qwenPkg), .installed)
        XCTAssertEqual(subject.status(of: parakeetPkg), .notInstalled)
    }

    /// The shared files are part of both packages, but only the one that was
    /// started may say that it downloads.
    func testDownloadingOnePackageLeavesItsSiblingAlone() async throws {
        let body = Data(repeating: 7, count: 1000)
        let sha = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        StubDownloadProtocol.reset()
        func item(_ id: String, _ group: String) -> ModelArtifact {
            let url = "http://127.0.0.1:1/\(id).bin"
            StubDownloadProtocol.install(.init(url: url, body: body))
            return ModelArtifact(
                id: id, group: group, name: id, dest: "\(id).bin", archive: nil, url: url,
                sha256: sha, bytes: 1000, license: "MIT", licenseURL: "https://example.com", gated: false
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubDownloadProtocol.self]
        let subject = try controller(
            [
                item("sherpa-onnx-runtime", "voice"), item("parakeet", "voice"),
                item("silero-vad-v5", "voice"), item("qwen", "qwen3asr"),
            ],
            manager: DownloadManager(session: URLSession(configuration: configuration)))
        let parakeet = try XCTUnwrap(subject.packages.first { $0.kind == .voice })
        let qwen = try XCTUnwrap(subject.packages.first { $0.kind == .qwen3ASR })

        async let first = subject.runDownloads(artifacts: qwen.artifacts)
        while !subject.state.isDownloading { await Task.yield() }
        XCTAssertEqual(subject.status(of: parakeet), .notInstalled)
        switch subject.status(of: qwen) {
        case .downloading, .finishing: break
        default: XCTFail("got \(subject.status(of: qwen))")
        }
        _ = await first
        XCTAssertEqual(subject.status(of: qwen), .installed)

        // The other way round, with the sibling installed.
        async let second = subject.runDownloads(artifacts: parakeet.artifacts)
        while !subject.state.isDownloading { await Task.yield() }
        XCTAssertEqual(subject.status(of: qwen), .installed)
        _ = await second
        XCTAssertEqual(subject.status(of: parakeet), .installed)
    }

    func testFailedDownloadOfOnePackageLeavesItsSiblingAlone() async throws {
        // Nothing listens at these addresses, so every file fails.
        let subject = try controller(sharedVoiceArtifacts())
        let parakeet = try XCTUnwrap(subject.packages.first { $0.kind == .voice })
        let qwen = try XCTUnwrap(subject.packages.first { $0.kind == .qwen3ASR })
        _ = await subject.runDownloads(artifacts: qwen.artifacts)
        guard case .failed = subject.status(of: qwen) else {
            return XCTFail("got \(subject.status(of: qwen))")
        }
        XCTAssertEqual(subject.status(of: parakeet), .notInstalled)
    }

    func testAPausedDownloadOfTheFirstModelIsNotContinuedWithANewerOne() throws {
        let staging = modelsRoot.deletingLastPathComponent().appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let old = staging.appendingPathComponent("gemma-4-E2B-skyfall_coreai_4k")
        let new = staging.appendingPathComponent("gemma-4-E2B-skyfall_coreai_4k-1.1")
        for file in [old, new] { try Data([1]).write(to: file) }
        func model(_ id: String) -> ModelArtifact {
            ModelArtifact(
                id: id, group: "model", name: id, dest: "m.bin", url: "http://127.0.0.1:1/m", sha256: "0", bytes: 9,
                license: "MIT", licenseURL: "https://example.com", gated: false
            )
        }
        _ = try controller([model("gemma-4-E2B-skyfall_coreai_4k")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        _ = try controller([model("gemma-4-E2B-skyfall_coreai_4k-1.1")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
    }

    func testTheInstalledSpeechEngineIsUsedInsteadOfAMissingOne() throws {
        let artifacts = sharedVoiceArtifacts()
        let subject = try controller(artifacts)
        let parakeet = try XCTUnwrap(subject.packages.first { $0.kind == .voice })
        let qwen = try XCTUnwrap(subject.packages.first { $0.kind == .qwen3ASR })
        // Nothing is there to change to.
        XCTAssertEqual(subject.usableSpeechEngine(insteadOf: .parakeet), .parakeet)

        for item in qwen.artifacts { try installFake(item, manager: subject.manager) }
        XCTAssertEqual(subject.usableSpeechEngine(insteadOf: .parakeet), .qwen3ASR)
        XCTAssertEqual(subject.usableSpeechEngine(insteadOf: .appleSpeechAnalyzer), .appleSpeechAnalyzer)

        // A paused download of the chosen one is waited for.
        let own = try XCTUnwrap(artifacts.first { $0.id == "parakeet-tdt-0.6b-v3-int8" })
        let staged = subject.manager.stagedURL(for: own, modelsRoot: modelsRoot)
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 256).write(to: staged)
        XCTAssertEqual(subject.usableSpeechEngine(insteadOf: .parakeet), .parakeet)
        try FileManager.default.removeItem(at: staged)

        // With both, the choice stays; removing the chosen one moves it.
        for item in parakeet.artifacts { try installFake(item, manager: subject.manager) }
        XCTAssertEqual(subject.usableSpeechEngine(insteadOf: .qwen3ASR), .qwen3ASR)
        _ = subject.remove(qwen)
        XCTAssertEqual(subject.usableSpeechEngine(insteadOf: .qwen3ASR), .parakeet)
    }

    func testRemovingOneVoicePackageKeepsSharedFilesForInstalledSibling() throws {
        let artifacts = sharedVoiceArtifacts()
        let subject = try controller(artifacts)
        let parakeetPkg = try XCTUnwrap(subject.packages.first { $0.kind == .voice })
        let qwenPkg = try XCTUnwrap(subject.packages.first { $0.kind == .qwen3ASR })

        for item in artifacts {
            try installFake(item, manager: subject.manager)
        }
        XCTAssertEqual(subject.status(of: parakeetPkg), .installed)
        XCTAssertEqual(subject.status(of: qwenPkg), .installed)

        // Removing Parakeet must leave the shared runtime and VAD in place for Qwen3-ASR.
        _ = subject.remove(parakeetPkg)
        XCTAssertEqual(subject.status(of: parakeetPkg), .notInstalled)
        XCTAssertEqual(subject.status(of: qwenPkg), .installed)

        let runtime = try XCTUnwrap(artifacts.first { $0.id == "sherpa-onnx-runtime" })
        let vad = try XCTUnwrap(artifacts.first { $0.id == "silero-vad-v5" })
        XCTAssertTrue(subject.manager.isPresent(runtime, modelsRoot: modelsRoot))
        XCTAssertTrue(subject.manager.isPresent(vad, modelsRoot: modelsRoot))

        // Removing the remaining voice package removes the shared runtime and VAD too.
        _ = subject.remove(qwenPkg)
        XCTAssertEqual(subject.status(of: qwenPkg), .notInstalled)
        XCTAssertFalse(subject.manager.isPresent(runtime, modelsRoot: modelsRoot))
        XCTAssertFalse(subject.manager.isPresent(vad, modelsRoot: modelsRoot))
    }

    func testUpgradeFromMacOS26OffersNewModelAndCleansUpOldGPUModel() async throws {
        let fm = FileManager.default
        // Simulate a macOS 26 install that already completed onboarding with the GPU model.
        let oldGPUModel = modelsRoot.appendingPathComponent(SkyfallCore.LITERT_GPU_MODEL_FILENAME)
        let oldCache = modelsRoot.appendingPathComponent("litert-cache")
        try Data(repeating: 1, count: 64).write(to: oldGPUModel)
        try fm.createDirectory(at: oldCache, withIntermediateDirectories: true)
        try Data("cached".utf8).write(to: oldCache.appendingPathComponent("graph.bin"))

        let newBody = Data(repeating: 9, count: 128)
        let newSha = SHA256.hash(data: newBody).map { String(format: "%02x", $0) }.joined()
        let url = "http://127.0.0.1:1/\(SkyfallCore.LITERT_COREAI_MODEL_FILENAME)"
        StubDownloadProtocol.reset()
        StubDownloadProtocol.install(.init(url: url, body: newBody))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubDownloadProtocol.self]

        let coreAIArtifact = ModelArtifact(
            id: "gemma-4-E2B-skyfall_coreai_4k",
            group: "model",
            name: "Gemma 4 E2B Skyfall (Core AI)",
            dest: SkyfallCore.LITERT_COREAI_MODEL_FILENAME,
            archive: nil,
            url: url,
            sha256: newSha,
            bytes: Int64(newBody.count),
            license: "Apache-2.0",
            licenseURL: "https://example.com",
            gated: false
        )
        let subject = try controller(
            [coreAIArtifact],
            manager: DownloadManager(session: URLSession(configuration: config))
        )
        subject.state.markCompleted(OnboardingStep.allCases)
        subject.state.setAcceptedTerms(true)
        subject.state.setPrepareDone(true)

        // Upgrading to macOS 27: Core AI model is missing, so onboarding reopens at Download.
        XCTAssertEqual(subject.launchStep(), .download)
        XCTAssertTrue(fm.fileExists(atPath: oldGPUModel.path), "old GPU model stays until new model installs")

        // Installing the new Core AI model removes the superseded GPU model and stale cache.
        let result = await subject.runDownloads(artifacts: [coreAIArtifact])
        XCTAssertTrue(result.verified)
        XCTAssertNil(subject.launchStep())
        XCTAssertTrue(fm.fileExists(atPath: modelsRoot.appendingPathComponent(SkyfallCore.LITERT_COREAI_MODEL_FILENAME).path))
        XCTAssertFalse(fm.fileExists(atPath: oldGPUModel.path))
        XCTAssertFalse(fm.fileExists(atPath: oldCache.path))
        XCTAssertFalse(subject.state.prepareDone)
    }
}
