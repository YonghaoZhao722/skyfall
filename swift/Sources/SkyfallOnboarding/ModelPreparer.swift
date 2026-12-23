import Foundation
import SkyfallCore
import SkyfallL10n
import SkyfallLiteRT

// ---------------------------------------------------------------------------
// ModelPreparer — the prepare step: load the downloaded model and run one
// warm-up decide, so the first real request doesn't pay the load (and the
// Apple Core AI compile-cache write) on the user's request.
//
// The compile cache lands next to the model (the model root), exactly where
// the development runs put it, so a second launch is warm.
// ---------------------------------------------------------------------------

public final class ModelPreparer: @unchecked Sendable {
    public struct Result: Sendable {
        /// Engine load time in milliseconds (the compile-cache warm-up).
        public var loadMs: Double
        /// Warm-up decide time in milliseconds.
        public var decideMs: Double
    }

    /// Runs off the main actor on a dedicated task; `progress` reports the
    /// phase text for the step's status line.
    public func prepare(
        modelsRoot: URL,
        l10n: L10n = .english,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> Result {
        let modelURL = modelsRoot.appendingPathComponent(SkyfallCore.LITERT_MODEL_FILENAME)
        return try await Task.detached(priority: .userInitiated) {
            progress(l10n.string("prepare.loading", table: .onboarding))
            let model = try FfiModel(model: modelURL, libOverride: nil, dispatchOverride: nil)
            let loadMs = try model.ensureReady()

            progress(l10n.string("prepare.warming", table: .onboarding))
            let decideStarted = Date()
            _ = try model.decide(
                [
                    ModelElement(role: "button", label: "Apple menu"),
                    ModelElement(role: "menu item", label: "About This Mac"),
                ],
                task: "show me the Apple menu",
                shortlist: nil
            )
            let decideMs = Date().timeIntervalSince(decideStarted) * 1000
            return Result(loadMs: loadMs, decideMs: decideMs)
        }.value
    }
}
