import AVFoundation
import CoreMedia
import Foundation
import Speech

// ---------------------------------------------------------------------------
// AppleSpeechEngine — on-device speech recognition via Apple's SpeechAnalyzer
//
// Two things measured on 2026-12-22 (macOS 27.3) shape it:
//
// - DictationTranscriber takes hints, SpeechTranscriber ignores them. Without
//   the hints the names of apps come out as ordinary words ("duck line").
// - An analyzer that has finished one phrase loses words of the next ones.
//   So every phrase gets an analyzer of its own. The audio that arrives while
//   the next one starts, and what followed the finished phrase, is replayed
//   into it.
//
// Thread-safe via NSLock (not @MainActor) so it can be used from any context.
// Requires macOS 26.0+ (macOS 26 uses SpeechInputConverter; macOS 27+ uses Apple's AnalyzerInputConverter).
// ---------------------------------------------------------------------------

/// A speech recognition result from the Apple engine.
public struct AppleTranscriptionResult: Sendable {
    public let text: String
    public let isFinal: Bool

    public init(text: String, isFinal: Bool) {
        self.text = text
        self.isFinal = isFinal
    }
}

/// Voice activity state from the Apple SpeechDetector.
public enum AppleVoiceActivity: Sendable {
    case speech
    case nonSpeech
}

/// Errors specific to the Apple speech engine.
public enum AppleSpeechEngineError: Error {
    case notAvailable(String)
}

/// The Apple SpeechAnalyzer-based voice engine with native VAD.
public final class AppleSpeechEngine: @unchecked Sendable {
    /// The analyzer takes 100 hints at most.
    public static let maxHints = 100
    /// Without speech an analyzer is replaced after this much audio.
    static let idleSamples = 16000 * 20
    /// Audio replayed when an idle analyzer is replaced: speech may just have
    /// begun and not have produced a word yet.
    static let idleReplaySamples = 16000 * 3 / 2

    public let name = "apple-speech-analyzer"

    /// One analyzer and the phrase it listens for.
    private final class Run: @unchecked Sendable {
        let analyzer: SpeechAnalyzer
        let converter: SpeechInputConverter
        let input: AsyncStream<AnalyzerInput>.Continuation
        var tasks: [Task<Void, Never>] = []
        /// Everything fed to this analyzer.
        var audio = [Float]()
        var heardWords = false

        init(
            analyzer: SpeechAnalyzer, converter: SpeechInputConverter,
            input: AsyncStream<AnalyzerInput>.Continuation
        ) {
            self.analyzer = analyzer
            self.converter = converter
            self.input = input
        }

        func end() {
            input.finish()
            for task in tasks { task.cancel() }
            let analyzer = analyzer
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private let locale: Locale
    /// Names of apps the user is likely to say.
    private let baseHints: [String]
    /// Words on the screen, then `baseHints`.
    private var hints: [String]
    /// Counts changes of `hints`, for an analyzer that is just starting.
    private var hintsGeneration = 0
    private let lock = NSLock()
    private var run: Run?
    /// Counts starts and stops: a replacement that comes too late is dropped.
    private var epoch = 0
    private var running = false
    /// Audio waiting for the next analyzer.
    private var backlog = [Float]()
    private var resultsStream: AsyncThrowingStream<AppleTranscriptionResult, Error>?
    private var resultsContinuation: AsyncThrowingStream<AppleTranscriptionResult, Error>.Continuation?
    private var vadStream: AsyncThrowingStream<AppleVoiceActivity, Error>?
    private var vadContinuation: AsyncThrowingStream<AppleVoiceActivity, Error>.Continuation?

    private let sourceFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false
    )!

    /// The languages it can listen for (BCP 47).
    public static func supportedLanguages() async -> [String] {
        await DictationTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
    }

    public init(language: String = "en-US", hints: [String] = []) {
        locale = Locale(identifier: language)
        baseHints = Array(hints.prefix(Self.maxHints))
        self.hints = baseHints
    }

    /// Current merged hint list (visible to unit tests).
    var currentHints: [String] { withLock { hints } }

    /// Put the words on the screen ahead of the installed app names.
    ///
    /// An analyzer takes hints only before its first audio: later ones are
    /// ignored, even when nobody has spoken yet (measured on macOS 27.3). So
    /// one that has not heard a word is replaced, and what it was given last is
    /// replayed. Once words were heard, the hints wait for the next phrase.
    public func updateScreenHints(_ screenTerms: [String]) {
        withLock {
            var seen = Set<String>()
            var merged: [String] = []
            for term in screenTerms + baseHints {
                let key = term.lowercased()
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                merged.append(term)
                if merged.count >= Self.maxHints { break }
            }
            guard merged != hints else { return }
            hints = merged
            hintsGeneration += 1
            guard running, let run, !run.heardWords else { return }
            replaceLocked(run, replaying: Array(run.audio.suffix(Self.idleReplaySamples)))
        }
    }

    deinit { run?.end() }

    /// Lock-guarded access. NSLock's lock/unlock are unavailable from async
    /// contexts, so every critical section goes through this helper.
    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Stream of transcription results (partial and final) of this start.
    public var results: AsyncThrowingStream<AppleTranscriptionResult, Error> {
        withLock {
            if let resultsStream { return resultsStream }
            let (stream, continuation) = AsyncThrowingStream<AppleTranscriptionResult, Error>.makeStream()
            resultsStream = stream
            resultsContinuation = continuation
            return stream
        }
    }

    /// Stream of voice activity results (speech / non-speech) of this start.
    public var voiceActivity: AsyncThrowingStream<AppleVoiceActivity, Error> {
        withLock {
            if let vadStream { return vadStream }
            let (stream, continuation) = AsyncThrowingStream<AppleVoiceActivity, Error>.makeStream()
            vadStream = stream
            vadContinuation = continuation
            return stream
        }
    }

    private func makeTranscriber() -> DictationTranscriber {
        DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
    }

    /// Install speech assets if needed. Returns the time spent in seconds.
    public func prepareAssets() async throws -> TimeInterval {
        let started = Date()
        guard await DictationTranscriber.supportedLocale(equivalentTo: locale) != nil else {
            throw AppleSpeechEngineError.notAvailable("\(locale.identifier(.bcp47)) is not supported")
        }
        await makeRoomForLanguage()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [makeTranscriber()]) {
            try await request.downloadAndInstall()
        }
        return Date().timeIntervalSince(started)
    }

    /// macOS keeps a few languages at a time for an app and refuses one more:
    /// give back those that were chosen before.
    private func makeRoomForLanguage() async {
        let reserved = await AssetInventory.reservedLocales
        let wanted = locale.identifier(.bcp47)
        guard reserved.count >= AssetInventory.maximumReservedLocales,
            !reserved.contains(where: { $0.identifier(.bcp47) == wanted })
        else { return }
        for old in reserved { await AssetInventory.release(reservedLocale: old) }
    }

    /// Start listening. Call `analyze(samples:)` to feed 16 kHz mono audio.
    public func start() async throws {
        stop()
        _ = results
        _ = voiceActivity
        _ = try await prepareAssets()
        let epoch = withLock { () -> Int in
            running = true
            return self.epoch
        }
        try await startRun(epoch: epoch)
    }

    /// Start an analyzer and give it the audio that has been waiting.
    private func startRun(epoch: Int) async throws {
        let transcriber = makeTranscriber()
        let detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: .medium), reportResults: true
        )
        let modules: [any SpeechModule] = [detector, transcriber]
        let analyzer = SpeechAnalyzer(modules: modules)
        let (sequence, input) = AsyncStream<AnalyzerInput>.makeStream()
        let new = Run(
            analyzer: analyzer,
            converter: try await SpeechInputConverter.converter(compatibleWith: modules),
            input: input
        )
        new.tasks = [
            Task { [weak self, weak new] in
                do {
                    for try await result in transcriber.results {
                        guard let self, let new else { return }
                        self.heard(
                            String(result.text.characters), isFinal: result.isFinal,
                            until: CMTimeGetSeconds(CMTimeRangeGetEnd(result.range)), by: new
                        )
                    }
                } catch {
                    guard let self, let new, !Task.isCancelled else { return }
                    self.failed(error, new)
                }
            },
            Task { [weak self, weak new] in
                do {
                    for try await result in detector.results {
                        guard let self, let new else { return }
                        self.withLock {
                            guard self.run === new else { return }
                            self.vadContinuation?.yield(result.speechDetected ? .speech : .nonSpeech)
                        }
                    }
                } catch {
                    // The transcriber reports the same failure.
                }
            },
            Task { _ = try? await analyzer.analyzeSequence(sequence) },
        ]
        // Hints may change while this starts, and it takes none after audio.
        var applied: Int?
        while true {
            let (latest, generation) = withLock { (hints, hintsGeneration) }
            if generation != applied {
                let context = AnalysisContext()
                context.contextualStrings[.general] = latest
                do {
                    try await analyzer.setContext(context)
                } catch {
                    new.end()
                    throw error
                }
                applied = generation
            }
            let installed = withLock { () -> Bool? in
                guard running, self.epoch == epoch else { return false }
                guard hintsGeneration == generation else { return nil }
                run = new
                let waiting = backlog
                backlog.removeAll()
                feed(waiting, to: new)
                return true
            }
            guard let installed else { continue }
            if !installed { new.end() }
            return
        }
    }

    private func heard(_ text: String, isFinal: Bool, until end: Double, by source: Run) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        withLock {
            guard run === source, !text.isEmpty else { return }
            source.heardWords = true
            resultsContinuation?.yield(AppleTranscriptionResult(text: text, isFinal: isFinal))
            guard isFinal else { return }
            let from = end.isFinite ? min(max(Int(end * 16000), 0), source.audio.count) : source.audio.count
            replaceLocked(source, replaying: Array(source.audio[from...]))
        }
    }

    /// Hand over to a new analyzer. Call with the lock held.
    private func replaceLocked(_ old: Run, replaying audio: [Float]) {
        run = nil
        backlog = audio
        old.end()
        let epoch = epoch
        Task { [weak self] in
            do {
                try await self?.startRun(epoch: epoch)
            } catch {
                self?.withLock {
                    guard self?.epoch == epoch else { return }
                    self?.resultsContinuation?.finish(throwing: error)
                }
            }
        }
    }

    private func failed(_ error: Error, _ source: Run) {
        withLock {
            guard run === source else { return }
            resultsContinuation?.finish(throwing: error)
        }
    }

    /// Feed 16 kHz mono float samples to the analyzer.
    public func analyze(samples: [Float]) {
        guard !samples.isEmpty else { return }
        withLock {
            guard running else { return }
            guard let run else {
                backlog.append(contentsOf: samples)
                return
            }
            feed(samples, to: run)
            if !run.heardWords, run.audio.count > Self.idleSamples {
                replaceLocked(run, replaying: Array(run.audio.suffix(Self.idleReplaySamples)))
            }
        }
    }

    /// Call with the lock held: the converter keeps state between chunks.
    private func feed(_ samples: [Float], to run: Run) {
        guard !samples.isEmpty, let buffer = makeSourceBuffer(samples) else { return }
        run.audio.append(contentsOf: samples)
        // Drop a chunk the converter cannot handle rather than stalling the
        // mic path.
        for input in (try? run.converter.convert(buffer, at: nil)) ?? [] { run.input.yield(input) }
    }

    /// Stop the analyzer immediately.
    public func stop() {
        withLock {
            epoch += 1
            running = false
            run?.end()
            run = nil
            backlog.removeAll()
            resultsContinuation?.finish()
            vadContinuation?.finish()
            resultsStream = nil
            resultsContinuation = nil
            vadStream = nil
            vadContinuation = nil
        }
    }

    private func makeSourceBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?.pointee {
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                channel.update(from: base, count: samples.count)
            }
        }
        return buffer
    }
}
