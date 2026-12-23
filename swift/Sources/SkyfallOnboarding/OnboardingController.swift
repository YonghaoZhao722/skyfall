import AppKit
import Foundation
import SkyfallCore
import SkyfallL10n
import SkyfallSession
import SwiftUI

// ---------------------------------------------------------------------------
// OnboardingController — owns the onboarding window and the first-run
// orchestration the views call into: downloads (fetch + install, with the
// progress/phase callbacks the step renders), the installed-model scan, the
// prepare warm-up, and the practice request the Try-it step submits through
// the live session.
//
// The download loop lives here (not in the view) so the step's button, the
// autopilot and the tests all run the same path — including the terms gate:
// a model artifact may not start without accepted terms.
// ---------------------------------------------------------------------------

/// The outcome of one `runDownloads` pass.
public struct DownloadRunResult: Sendable {
    /// Every selected artifact ended `.verified`.
    public var verified: Bool
    /// The last failure, if any (cancelled/paused runs report none).
    public var error: (any Error)?
}

/// Refusals raised before a download starts.
public enum DownloadStartError: Error, Equatable {
    /// A model artifact was selected but the model's license was never
    /// accepted (the checkbox in state is the record; the controller is the
    /// gate, so no path — button, keyboard or autopilot — slips past it).
    case termsNotAccepted
    /// One download at a time: setup and Settings share the manager.
    case alreadyRunning
}

@MainActor
public final class OnboardingController {
    public let state: OnboardingState
    public let l10n: L10n
    public let permissions = Permissions()
    public let manager: DownloadManager
    private let preparer = ModelPreparer()

    /// The committed download manifest (bundle copy, else repo config), with
    /// the installed language model in place of the one the app came with.
    public private(set) var lock: ModelsLock
    private let bundledLock: ModelsLock

    /// A newer language model, offered in Settings.
    public private(set) lazy var modelUpdater = ModelUpdater(controller: self, feed: ModelFeed())

    private var window: NSWindow?
    /// The practice request is in flight (set by the Try-it step, cleared by
    /// the first responseDone while onboarding is open).
    private var practiceInFlight = false

    /// Installed-scan results keyed by artifact id, invalidated by the
    /// destination's size or mtime: re-entering the step never re-hashes a
    /// 3.2 GB file whose stat has not moved.
    private struct InstalledCacheEntry {
        var size: Int64
        var mtime: Int64
        var installed: Bool
    }
    private var installedCache: [String: InstalledCacheEntry] = [:]

    /// Submits a request through the live session (wired by AppDelegate).
    public var practiceSubmit: ((String) -> Void)?

    /// Opens the app's Settings window (wired by AppDelegate; the Done
    /// step links to it).
    public var openSettings: (() -> Void)?

    /// Files were installed (wired by AppDelegate: voice looked for its
    /// models at launch, before a new user had any).
    public var modelsInstalled: (() -> Void)?

    /// Files were removed (wired by AppDelegate: the session may still hold
    /// the model in memory).
    public var modelsRemoved: (() -> Void)?

    /// Reply voices have their own playback engine. Leave the live session running.
    public var replyModelChanged: (() -> Void)?

    public init(
        state: OnboardingState = OnboardingState(),
        lock: ModelsLock? = nil,
        manager: DownloadManager? = nil,
        l10n: L10n = .english
    ) throws {
        self.state = state
        self.l10n = l10n
        bundledLock = try lock ?? ModelsLock.bundledOrRepo()
        self.lock = bundledLock
        self.manager = manager ?? DownloadManager()
        let (onProgress, onPhase) = (self.manager.onProgress, self.manager.onPhase)
        self.manager.onProgress = { [weak self] value in
            onProgress?(value)
            Task { @MainActor in
                guard let state = self?.state, state.isDownloading else { return }
                state.downloadProgress[value.artifactID] = value
            }
        }
        self.manager.onPhase = { [weak self] value in
            onPhase?(value)
            Task { @MainActor in
                guard let state = self?.state, state.isDownloading else { return }
                state.downloadPhase = value
            }
        }
        readInstalledModel()
        deleteOldPartial()
    }

    /// A paused download of model 1.0, which nothing goes on with any more.
    private func deleteOldPartial() {
        let old = "gemma-4-E2B-skyfall_coreai_4k"
        guard !bundledLock.model.isEmpty, !bundledLock.artifacts.contains(where: { $0.id == old }) else { return }
        try? FileManager.default.removeItem(
            at: modelsRoot.deletingLastPathComponent().appendingPathComponent("staging").appendingPathComponent(old)
        )
    }

    public var modelsRoot: URL { SkyfallCore.modelRoot() }

    /// The language model on disk is another one now.
    func readInstalledModel() {
        state.objectWillChange.send() // Settings shows the version and watches the state
        lock = bundledLock.describing(InstalledModel.onDisk(in: modelsRoot))
        modelUpdater.installedModelChanged()
    }

    /// The artifacts the user selected: the model always, voice optionally.
    /// Apple SpeechAnalyzer needs no downloads; Parakeet and Qwen3-ASR need
    /// their sherpa-onnx voice stacks.
    public func artifacts(includeVoice: Bool, engine: VoiceEngineKind = .parakeet) -> [ModelArtifact] {
        var result = lock.model
        if includeVoice {
            switch engine {
            case .parakeet:
                result += lock.voice
            case .qwen3ASR:
                result += lock.qwen3ASRStack
            case .appleSpeechAnalyzer:
                break
            }
        }
        return result
    }

    /// The step to open at launch, nil when setup is complete. A finished
    /// setup reopens at the download when the model the app loads is not
    /// there: an update can move to a new model file.
    public func launchStep() -> OnboardingStep? {
        guard state.isComplete else {
            return OnboardingStep.allCases.first { !state.completed.contains($0.rawValue) }
        }
        let missing = lock.model.contains { !manager.isPresent($0, modelsRoot: modelsRoot) }
        return missing ? .download : nil
    }

    // MARK: Window

    /// Show onboarding at a requested step, or at the first incomplete step.
    public func show(startingAt requestedStep: OnboardingStep? = nil) {
        reconcileStatuses()
        if requestedStep != nil, let window {
            window.close()
            self.window = nil
        }
        let starting = requestedStep
            ?? OnboardingStep.allCases.first { !state.completed.contains($0.rawValue) }
            ?? .welcome
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = l10n.string("window.title", table: .onboarding)
            window.titlebarAppearsTransparent = false
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 640, height: 500)
            window.maxSize = NSSize(width: 820, height: 760)
            window.contentView = NSHostingView(
                rootView: OnboardingRootView(
                    state: state, controller: self, startingStep: starting, l10n: l10n
                )
                .skyfallLocalization(l10n)
            )
            window.center()
            self.window = window
        }
        // A real app while setup is open: Dock icon, ⌘Tab, focus returns
        // here from the privacy prompts and System Settings.
        if let window { WindowPresence.track(window, l10n: l10n) }
        window?.makeKeyAndOrderFront(nil)
    }

    public var isWindowVisible: Bool { window?.isVisible == true }

    /// From Settings: setup from the start, or where it was left.
    public func rerun() {
        show(startingAt: state.isComplete && !isWindowVisible ? .welcome : nil)
    }

    public func close() {
        window?.close()
    }

    // MARK: Try it

    public func beginPractice() {
        practiceInFlight = true
        practiceSubmit?("show me the Apple menu")
    }

    /// Called by the app's event loop on every responseDone: only the
    /// practice request counts while onboarding is open.
    public func noteResponseDone() {
        guard practiceInFlight else { return }
        practiceInFlight = false
        state.markTryItDone()
    }

    // MARK: Downloads

    /// The download loop the step's button and the autopilot share: fetch +
    /// install each selected artifact (skipping verified ones), recording the
    /// per-artifact status in state. A model artifact without accepted terms
    /// is refused before anything starts.
    @discardableResult
    public func runDownloads(
        artifacts: [ModelArtifact],
        token: String? = nil
    ) async -> DownloadRunResult {
        if artifacts.contains(where: { $0.group == "model" }), !state.acceptedTerms {
            return DownloadRunResult(verified: false, error: DownloadStartError.termsNotAccepted)
        }
        guard !state.isDownloading else {
            return DownloadRunResult(verified: false, error: DownloadStartError.alreadyRunning)
        }
        state.downloadProgress = [:]
        state.downloadPhase = nil
        state.downloading = Set(artifacts.map(\.id))
        defer {
            state.downloading = []
            startNextQueued()
        }
        var lastError: (any Error)?
        var installed = false
        // Also after a pause: what did arrive can be used.
        defer { if installed { modelsInstalled?() } }
        for artifact in artifacts {
            // A recorded "verified" only skips the download while the files
            // are still there (they may have been removed, or the record may
            // predate the extracted-directory check).
            if state.downloadStatuses[artifact.id] == .verified,
               manager.isPresent(artifact, modelsRoot: modelsRoot) { continue }
            state.setDownloadStatus(.running(progress: nil), for: artifact.id)
            do {
                try await manager.fetch(artifact, modelsRoot: modelsRoot, token: token, l10n: l10n)
                // Extracting the voice archive takes seconds: off the main actor.
                let (manager, root) = (manager, modelsRoot)
                try await Task.detached(priority: .userInitiated) {
                    try manager.install(artifact, modelsRoot: root)
                }.value
                state.setDownloadStatus(.verified, for: artifact.id)
                if artifact.dest == LITERT_MODEL_FILENAME,
                   InstalledModel.load(from: modelsRoot)?.sha256 != artifact.sha256 {
                    try? InstalledModel(
                        version: artifact.version, url: artifact.url, sha256: artifact.sha256, bytes: artifact.bytes
                    ).save(in: modelsRoot)
                    readInstalledModel()
                }
                if artifact.group == "model" {
                    removeSupersededModel(installedDest: artifact.dest)
                }
                if artifact.group == "tts" {
                    replyModelChanged?()
                } else {
                    installed = true
                }
            } catch is CancellationError {
                // Paused mid-stream: the partial stays on disk for resume, and
                // the artifacts after it wait too.
                state.setDownloadStatus(.running(progress: nil), for: artifact.id)
                return DownloadRunResult(verified: false, error: nil)
            } catch {
                state.setDownloadStatus(.failed(Self.describe(error, l10n: l10n)), for: artifact.id)
                lastError = error
            }
        }
        let verified = !artifacts.isEmpty
            && artifacts.allSatisfy { state.downloadStatuses[$0.id] == .verified }
        return DownloadRunResult(verified: verified, error: lastError)
    }

    /// The artifact card, footer and preparation step share the same messages.
    nonisolated static func describe(_ error: any Error, l10n: L10n = .english) -> String {
        if let error = error as? DownloadStartError {
            switch error {
            case .termsNotAccepted:
                return l10n.string("error.license", table: .onboarding)
            case .alreadyRunning:
                return l10n.string("error.busy", table: .onboarding)
            }
        }
        if let error = error as? DownloadManager.ManagerError {
            switch error {
            case .insufficientSpace(let free, let required):
                return l10n.format(
                    "error.space", table: .onboarding,
                    l10n.format("size.gb", table: .onboarding, Double(free) / 1_000_000_000),
                    l10n.format("size.gb", table: .onboarding, Double(required) / 1_000_000_000)
                )
            case .checksumMismatch:
                return l10n.string("error.checksum", table: .onboarding)
            case .unexpectedStatus(let code):
                return l10n.format("error.status", table: .onboarding, String(code))
            case .extractionFailed(let code):
                return l10n.format("error.extraction", table: .onboarding, String(code))
            }
        }
        return String(describing: error)
    }

    // MARK: Installed scan

    /// The download step's installed-model scan has been kicked for this
    /// controller. The step view asks instead of latching itself: its
    /// onAppear fires again on every render pass (ImageRenderer's warm-up
    /// included) and @State does not survive those passes.
    private var installedScanDone = false

    /// Whether the step should kick its installed-model scan; true the
    /// first time, false afterwards.
    public func shouldRunInstalledScan() -> Bool {
        if installedScanDone { return false }
        installedScanDone = true
        return true
    }

    /// Which of `artifacts` are already installed (a single-file destination
    /// whose SHA-256 matches, or an archive whose extracted directory holds
    /// files). The hashing runs off the main actor — a 3.2 GB file takes
    /// seconds — and `progress` reports `(artifactID, fraction)` while it
    /// does. Results are cached per artifact keyed by the destination's
    /// size+mtime.
    public func checkInstalled(
        _ artifacts: [ModelArtifact],
        progress: @escaping @Sendable (String, Double) -> Void
    ) async -> [String: Bool] {
        var results: [String: Bool] = [:]
        for artifact in artifacts {
            let dest = manager.installedURL(artifact, modelsRoot: modelsRoot)
            let attributes = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let size = (attributes?[.size] as? Int64) ?? -1
            let mtime = (attributes?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970) } ?? -1
            if let cached = installedCache[artifact.id],
               cached.size == size, cached.mtime == mtime {
                results[artifact.id] = cached.installed
                continue
            }
            let installed: Bool
            if artifact.archive != nil {
                // Archives are installed when their extracted directory holds
                // files; no hashing needed.
                installed = manager.isPresent(artifact, modelsRoot: modelsRoot)
            } else {
                let artifactCopy = artifact
                let destCopy = dest
                installed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    Task.detached(priority: .userInitiated) {
                        let sha = DownloadManager.sha256OfFile(destCopy) { fraction in
                            progress(artifactCopy.id, fraction)
                        }
                        continuation.resume(returning: sha == artifactCopy.sha256)
                    }
                }
            }
            installedCache[artifact.id] = InstalledCacheEntry(size: size, mtime: mtime, installed: installed)
            results[artifact.id] = installed
        }
        return results
    }

    // MARK: Prepare

    /// Run the warm-up prepare (load + one decide) off the main actor.
    public func prepare(
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> ModelPreparer.Result {
        try await preparer.prepare(modelsRoot: modelsRoot, l10n: l10n, progress: progress)
    }

    // MARK: Remove models (Settings)

    /// Delete a package's files; returns the freed bytes. Shared artifacts
    /// still needed by another installed or partial package are preserved.
    /// Refused (0) while a download runs.
    @discardableResult
    public func remove(_ package: ModelPackage) -> Int64 {
        guard !state.isDownloading, modelUpdater.stage != .switching else { return 0 }
        let keptIDs = Set(
            packages
                .filter { $0.kind != package.kind && hasOwnFiles($0) }
                .flatMap(\.artifacts)
                .map(\.id)
        )
        let removable = package.artifacts.filter { !keptIDs.contains($0.id) }
        let freed = removeFiles(of: removable)
        if package.kind == .tts { replyModelChanged?() } else { modelsRemoved?() }
        return freed
    }

    /// Delete every downloaded artifact; returns the freed space label.
    public func removeDownloadedModels() -> String {
        var freed = removeFiles(of: lock.artifacts)
        freed += removeOrphanedAlternateModels()
        return l10n.format("removal.freed", table: .onboarding, DownloadFooter.sizeLabel(freed, l10n: l10n))
    }

    /// Alternate model filenames across OS upgrades (macOS 26 Metal GPU <-> macOS 27 Core AI).
    private static let alternateModelDest: [String: String] = [
        SkyfallCore.LITERT_COREAI_MODEL_FILENAME: SkyfallCore.LITERT_GPU_MODEL_FILENAME,
        SkyfallCore.LITERT_GPU_MODEL_FILENAME: SkyfallCore.LITERT_COREAI_MODEL_FILENAME,
    ]

    /// After installing a new model file (for example upgrading from macOS 26 to
    /// macOS 27), remove the superseded backend's `.litertlm` file and its
    /// compiled cache so 2.5+ GB is not left stranded on disk.
    private func removeSupersededModel(installedDest: String) {
        guard let oldDest = Self.alternateModelDest[installedDest] else { return }
        let fileManager = FileManager.default
        let root = modelsRoot
        let oldModel = root.appendingPathComponent(oldDest)
        let oldStaged = root.appendingPathComponent("staging/\(oldDest)")
        let cache = root.appendingPathComponent("litert-cache")
        let hadOldModel = fileManager.fileExists(atPath: oldModel.path)
            || fileManager.fileExists(atPath: oldStaged.path)
        for target in [oldModel, oldStaged] where fileManager.fileExists(atPath: target.path) {
            try? fileManager.removeItem(at: target)
        }
        if hadOldModel {
            if fileManager.fileExists(atPath: cache.path) {
                try? fileManager.removeItem(at: cache)
            }
            state.setPrepareDone(false)
        }
    }

    /// Remove any alternate-backend `.litertlm` left behind from an earlier macOS
    /// version when the user clears all downloaded models.
    private func removeOrphanedAlternateModels() -> Int64 {
        let activeDests = Set(lock.model.map(\.dest))
        let candidates = Set(Self.alternateModelDest.keys).subtracting(activeDests)
        var freed: Int64 = 0
        let fileManager = FileManager.default
        let root = modelsRoot
        for dest in candidates {
            for target in [root.appendingPathComponent(dest), root.appendingPathComponent("staging/\(dest)")] {
                guard fileManager.fileExists(atPath: target.path) else { continue }
                let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
                freed += size
                try? fileManager.removeItem(at: target)
            }
        }
        return freed
    }

    /// Each artifact's real paths: the installed file, or the directory its
    /// archive extracted (inside `dest`, never `dest` itself: Parakeet's
    /// `dest` is the shared `voice/` folder), plus any staged/partial file.
    /// An archive's `dest` folder is removed afterwards only if empty.
    private func removeFiles(of artifacts: [ModelArtifact]) -> Int64 {
        var freed: Int64 = 0
        let fileManager = FileManager.default
        let root = modelsRoot
        for artifact in artifacts {
            var targets = [
                manager.installedURL(artifact, modelsRoot: root),
                manager.stagedURL(for: artifact, modelsRoot: root),
            ]
            if artifact.group == "model" {
                // What the runtime compiled from the model, over 1 GB; it is
                // named after the file's date, so a new download never uses it.
                targets.append(root.appendingPathComponent("litert-cache"))
                targets.append(InstalledModel.note(in: root))
                state.setPrepareDone(false)
            }
            installedCache[artifact.id] = nil
            state.setDownloadStatus(.pending, for: artifact.id)
            for target in targets {
                guard fileManager.fileExists(atPath: target.path) else { continue }
                let isDirectory = (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDirectory {
                    freed += directorySize(at: target)
                    try? fileManager.removeItem(at: target)
                } else {
                    let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
                    freed += size
                    try? fileManager.removeItem(at: target)
                }
            }
        }
        // Archive `dest` folders left empty (e.g. voice/sherpa-onnx, then
        // voice/ itself once its last artifact is gone), deepest first.
        let archiveDests = artifacts.filter { $0.archive != nil }
            .map { manager.destination($0, modelsRoot: root) }
        let candidates = Set(archiveDests + archiveDests.map { $0.deletingLastPathComponent() })
            .filter { $0.standardizedFileURL != root.standardizedFileURL }
            .sorted { $0.pathComponents.count > $1.pathComponents.count }
        for directory in candidates {
            if let entries = try? fileManager.contentsOfDirectory(atPath: directory.path), entries.isEmpty {
                try? fileManager.removeItem(at: directory)
            }
        }
        // A download after this gets the model of the app again.
        readInstalledModel()
        return freed
    }

    private func directorySize(at url: URL) -> Int64 {
        var total: Int64 = 0
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey],
            options: [], errorHandler: nil
        ) else { return 0 }
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }
}
