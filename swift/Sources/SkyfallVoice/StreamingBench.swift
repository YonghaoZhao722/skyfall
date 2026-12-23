import AVFoundation
import Foundation
import SkyfallCore
import Speech

// ---------------------------------------------------------------------------
// StreamingBench — per-file measurement of one voice candidate
// ---------------------------------------------------------------------------

/// One transcript update observed while feeding a file.
public struct PartialEvent {
    /// Wall ms since the file's first chunk was fed.
    public var timeMs: Double
    public var text: String
    public var isFinal: Bool

    public var jsonValue: JSONValue {
        .object([
            ("time_ms", .number(timeMs)),
            ("text", .string(text)),
            ("final", .bool(isFinal)),
        ])
    }
}

/// The measurement for one WAV through one candidate.
public struct CandidateFileResult {
    public var entry: ManifestEntry
    public var spec: CommandSpec
    public var partials: [PartialEvent]
    /// Endpoint latency (speech end → end-of-utterance decision) per VAD
    /// silence threshold: keys "vad_200", "vad_300", "vad_500" and, for the
    /// Apple candidates' own finalisation, "own".
    public var endpointMs: [String: Double]
    /// Speech end → final transcript.
    public var finalMs: Double?
    public var finalText: String
    /// Time the final decode itself took (sherpa: stream → result).
    public var decodeMs: Double?
    /// First non-empty partial relative to speech start. For VAD + offline
    /// STT candidates this equals the first transcript, since they have no
    /// mid-utterance partials.
    public var firstPartialMs: Double?
    /// Wall ms (file-relative) at which the chunk containing speech start /
    /// speech end was accepted; the runner maps samples onto these.
    public var speechStartFeedMs: Double?
    public var speechEndFeedMs: Double?
    public var error: String?

    public var jsonValue: JSONValue {
        var fields: [(String, JSONValue)] = []
        fields.append(("id", .string(entry.id)))
        fields.append(("command", .string(entry.command)))
        fields.append(("group", .string(entry.group)))
        fields.append(("file", .string(entry.file)))
        fields.append(("voice", .string(entry.voice)))
        fields.append(("rate", .number(Double(entry.ratePercent))))
        fields.append(("noise", .string(entry.noise)))
        fields.append(("speech_start_sample", .int(entry.speechStartSample)))
        fields.append(("speech_end_sample", .int(entry.speechEndSample)))
        fields.append(("speech_start_feed_ms", speechStartFeedMs.map { JSONValue.number($0) } ?? .null))
        fields.append(("speech_end_feed_ms", speechEndFeedMs.map { JSONValue.number($0) } ?? .null))
        fields.append(("first_partial_ms", firstPartialMs.map { JSONValue.number($0) } ?? .null))
        fields.append(("endpoint_ms", .object(endpointMs.sorted { $0.key < $1.key }.map { (key, value) in (key, JSONValue.number(value)) })))
        fields.append(("final_ms", finalMs.map { JSONValue.number($0) } ?? .null))
        fields.append(("decode_ms", decodeMs.map { JSONValue.number($0) } ?? .null))
        fields.append(("final_text", .string(finalText)))
        fields.append(("partials", .array(partials.map { $0.jsonValue })))
        fields.append(("error", error.map { JSONValue.string($0) } ?? .null))
        return .object(fields)
    }
}

// ---------------------------------------------------------------------------
// Statistics
// ---------------------------------------------------------------------------

public func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
}

public func percentile(_ values: [Double], _ fraction: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))
    return sorted[index]
}

/// Index of the 20 ms chunk containing `sample`.
public func chunkIndex(ofSample sample: Int, chunkSamples: Int = 320) -> Int {
    sample / chunkSamples
}

/// Shared file clock: the feed task writes, the result consumer reads.
final class FileClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _firstFeedMs: Double?
    private var _speechStartFeedMs: Double?
    private var _speechEndFeedMs: Double?

    var firstFeedMs: Double? {
        lock.lock(); defer { lock.unlock() }
        return _firstFeedMs
    }
    var speechStartFeedMs: Double? {
        lock.lock(); defer { lock.unlock() }
        return _speechStartFeedMs
    }
    var speechEndFeedMs: Double? {
        lock.lock(); defer { lock.unlock() }
        return _speechEndFeedMs
    }
    func setFirstFeed(_ value: Double) { lock.lock(); _firstFeedMs = value; lock.unlock() }
    func setSpeechStart(_ value: Double) { lock.lock(); _speechStartFeedMs = value; lock.unlock() }
    func setSpeechEnd(_ value: Double) { lock.lock(); _speechEndFeedMs = value; lock.unlock() }
}

// ---------------------------------------------------------------------------
// Sherpa candidate: Silero VAD endpointing + offline STT
// ---------------------------------------------------------------------------

public final class SherpaCandidate {
    public let name: String
    let library: SherpaLibrary
    public let recognizer: SherpaRecognizer
    /// One VAD per silence threshold, fed the same stream.
    public let vads: [String: SherpaVad]

    public init(library: SherpaLibrary, model: SherpaModel, paths: SherpaModelPaths, vadModel: URL) throws {
        self.library = library
        self.name = "sherpa-\(model.rawValue)"
        self.recognizer = try SherpaRecognizer(library: library, model: model, paths: paths)
        var vads = [String: SherpaVad]()
        for (label, silence) in [("vad_200", 0.2), ("vad_300", 0.3), ("vad_500", 0.5)] {
            vads[label] = try SherpaVad(
                library: library, vadModel: vadModel,
                settings: VadSettings(threshold: 0.5, minSilenceDuration: Float(silence))
            )
        }
        self.vads = vads
    }

    /// Feed one file through the VADs and the recognizer. `paced` feeds at
    /// real time (latency measurement); unpaced it feeds as fast as the
    /// recognizer allows (accuracy measurement, latencies not meaningful).
    public func run(
        _ wav: WavFile, entry: ManifestEntry, spec: CommandSpec, paced: Bool = true
    ) throws -> CandidateFileResult {
        let samples = wav.samples
        var partials = [PartialEvent]()
        var endpoints = [String: Double]()
        var finalText = ""
        var finalMs: Double?
        var decodeMs: Double?
        var speechStartFeedMs: Double?
        var speechEndFeedMs: Double?

        // Fresh state per file: every threshold VAD is reset so leftover
        // silence/speech state cannot leak into the next file (round-6 fix).
        for vad in vads.values { vad.reset() }

        let start = uptimeMs()
        let chunkSamples = 320
        let speechStartChunk = chunkIndex(ofSample: entry.speechStartSample)
        let speechEndChunk = chunkIndex(ofSample: entry.speechEndSample)

        func transcribe(_ segmentSamples: [Float], at nowMs: Double, endpointLabel: String) {
            let decodeStarted = nowMs
            let text = (try? recognizer.transcribe(segmentSamples)) ?? ""
            let decodeFinished = uptimeMs() - start
            if endpoints[endpointLabel] == nil, let speechEndFeedMs {
                endpoints[endpointLabel] = decodeStarted - speechEndFeedMs
            }
            if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                finalText = text
                finalMs = decodeFinished
                decodeMs = decodeFinished - decodeStarted
                partials.append(PartialEvent(timeMs: decodeFinished, text: text, isFinal: true))
            }
        }

        var offset = 0
        var chunkIndex = 0
        while offset < samples.count {
            let end = min(offset + chunkSamples, samples.count)
            let feedStart = uptimeMs() - start
            if chunkIndex == speechStartChunk { speechStartFeedMs = feedStart }
            if chunkIndex == speechEndChunk { speechEndFeedMs = feedStart }
            let slice = Array(samples[offset..<end])
            for vad in self.vads.values { vad.accept(slice) }
            // The tightest threshold that closed a segment wins the endpoint.
            for (label, vad) in self.vads.sorted(by: { $0.key < $1.key }) {
                while vad.hasSegment, let segment = vad.popSegment() {
                    transcribe(segment.samples, at: uptimeMs() - start, endpointLabel: label)
                }
            }
            offset = end
            chunkIndex += 1
            if paced {
                let deadline = start + Double(chunkIndex) * 20.0
                let sleepMs = deadline - uptimeMs()
                if sleepMs > 0.5 { usleep(useconds_t((sleepMs - 0.3) * 1000)) }
            }
        }
        // Tail: flush every VAD so a trailing segment closes at each
        // threshold (round-6 fix: only vad_500 used to be flushed).
        for (label, vad) in vads.sorted(by: { $0.key < $1.key }) {
            if let tail = vad.flush() {
                transcribe(tail.samples, at: uptimeMs() - start, endpointLabel: label)
            }
        }

        return CandidateFileResult(
            entry: entry, spec: spec, partials: partials, endpointMs: endpoints,
            finalMs: finalMs.map { $0 - (speechEndFeedMs ?? 0) },
            finalText: finalText, decodeMs: decodeMs,
            firstPartialMs: partials.first.map { $0.timeMs - (speechStartFeedMs ?? 0) },
            speechStartFeedMs: speechStartFeedMs, speechEndFeedMs: speechEndFeedMs, error: nil
        )
    }
}

// ---------------------------------------------------------------------------
// Apple candidate: SpeechAnalyzer + SpeechTranscriber
// ---------------------------------------------------------------------------

public struct AppleRunOptions: Sendable {
    /// When true, Silero VAD (300 ms silence) gates what reaches the
    /// transcriber: only speech segments plus a short tail are fed.
    public var vadGated: Bool
    public init(vadGated: Bool) { self.vadGated = vadGated }
}

public final class AppleCandidate {
    public let name: String
    public let options: AppleRunOptions
    let locale = Locale(identifier: "en_US")
    let library: SherpaLibrary?
    var vad: SherpaVad?

    public init(
        name: String, options: AppleRunOptions, library: SherpaLibrary? = nil, vadModel: URL? = nil
    ) throws {
        self.name = name
        self.options = options
        self.library = library
        if options.vadGated {
            guard let library, let vadModel else {
                throw SkyfallVoiceError("apple-vad candidate needs the sherpa library and the Silero model")
            }
            self.vad = try SherpaVad(library: library, vadModel: vadModel, settings: VadSettings())
        }
    }

    /// Install locale assets if needed. Returns the ms spent.
    public func prepareAssets() async throws -> Double {
        let started = uptimeMs()
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        _ = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        return uptimeMs() - started
    }

    public func run(
        _ wav: WavFile, entry: ManifestEntry, spec: CommandSpec, paced: Bool = true
    ) async throws -> CandidateFileResult {
        let samples = wav.samples
        let speechEndSec = Double(entry.speechEndSample) / 16000
        let clock = FileClock()
        let locked = FileLocks()
        // Fresh VAD state per file for the vad-gated variant (round-6 fix).
        self.vad?.reset()

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        )

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
        // The analyzer consumes its own input format; the converter resamples
        // our 16 kHz buffers into it (the direct AnalyzerInput(buffer:) init
        // traps on a foreign format).
        let inputConverter = try await SpeechInputConverter.converter(compatibleWith: [transcriber])

        // Result consumer: records every transcript update with its arrival
        // time; `isFinal` marks the settled version of a segment.
        let consumer = Task {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let nowMs = uptimeMs() - (clock.firstFeedMs ?? uptimeMs())
                    guard !text.isEmpty else { continue }
                    locked.add(PartialEvent(timeMs: nowMs, text: text, isFinal: result.isFinal))
                    // Own end-of-utterance: the first settled result whose
                    // audio range reaches past the end of speech.
                    if locked.ownEndpointMs == nil, result.isFinal,
                       CMTimeGetSeconds(result.range.end) >= speechEndSec,
                       let speechEndFeedMs = clock.speechEndFeedMs {
                        locked.setOwnEndpoint(nowMs - speechEndFeedMs)
                    }
                }
            } catch {
                // The sequence ends with the analyzer.
            }
        }

        // Paced feed, optionally gated by Silero VAD.
        let feedTask = Task.detached {
            let start = uptimeMs()
            let chunkSamples = 320
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            var offset = 0
            var chunk = 0
            // VAD-gated mode: sample ranges the transcriber is allowed to see.
            var feedRanges: [(start: Int, end: Int)] = []
            // Until the first segment pops, chunks are held back; a file the
            // gate never marks (pure silence) flushes its hold at EOF, so the
            // analyzer never sees an empty stream (finalize hangs on one).
            var held: [[Float]] = []
            var gatedAny = false
            func feedChunk(_ data: [Float]) throws {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count))!
                buffer.frameLength = AVAudioFrameCount(data.count)
                if let channel = buffer.floatChannelData?.pointee {
                    data.enumerated().forEach { channel[$0.offset] = $0.element }
                }
                for input in try inputConverter.convert(buffer, at: nil) {
                    continuation.yield(input)
                }
            }
            while offset < samples.count {
                let end = min(offset + chunkSamples, samples.count)
                let feedStart = uptimeMs() - start
                // Absolute base: the consumer subtracts it from uptimeMs().
                if chunk == 0 { clock.setFirstFeed(uptimeMs()) }
                if chunk == chunkIndex(ofSample: entry.speechStartSample) { clock.setSpeechStart(feedStart) }
                if chunk == chunkIndex(ofSample: entry.speechEndSample) { clock.setSpeechEnd(feedStart) }

                var shouldFeed = true
                if self.options.vadGated, let vad = self.vad {
                    vad.accept(Array(samples[offset..<end]))
                    while vad.hasSegment, let segment = vad.popSegment() {
                        if !gatedAny {
                            gatedAny = true
                            for h in held { try feedChunk(h) }
                            held = []
                        }
                        // Feed the segment plus 1.2 s of trailing silence so
                        // the transcriber sees the pause and settles it.
                        let tail = segment.start + segment.samples.count + 19200
                        feedRanges.append((segment.start, tail))
                        if locked.gateEndpointMs == nil { locked.setGateEndpoint(feedStart) }
                    }
                    if gatedAny {
                        shouldFeed = feedRanges.contains { range in
                            offset < range.end && end > range.start
                        }
                    } else {
                        held.append(Array(samples[offset..<end]))
                        shouldFeed = false
                    }
                }
                if shouldFeed { try feedChunk(Array(samples[offset..<end])) }
                offset = end
                chunk += 1
                if paced {
                    let deadline = start + Double(chunk) * 20.0
                    let sleepMs = deadline - uptimeMs()
                    if sleepMs > 0.5 { usleep(useconds_t((sleepMs - 0.3) * 1000)) }
                }
            }
            if self.options.vadGated, !gatedAny {
                for h in held { try feedChunk(h) }
            }
            continuation.finish()
        }

        try await analyzer.start(inputSequence: stream)
        _ = try? await feedTask.value
        _ = try? await analyzer.finalizeAndFinishThroughEndOfInput()
        _ = await consumer.value

        var endpoints = [String: Double]()
        if let own = locked.ownEndpointMs { endpoints["own"] = own }
        if self.options.vadGated, let gateEndpointMs = locked.gateEndpointMs,
           let speechEndFeedMs = clock.speechEndFeedMs {
            endpoints["vad_300"] = gateEndpointMs - speechEndFeedMs
        }

        let partials = locked.partials
        let finalPartial = partials.last { $0.isFinal } ?? partials.last
        return CandidateFileResult(
            entry: entry, spec: spec, partials: partials, endpointMs: endpoints,
            finalMs: finalPartial.map { $0.timeMs - (clock.speechEndFeedMs ?? 0) },
            finalText: finalPartial?.text ?? "", decodeMs: nil,
            firstPartialMs: partials.first.map { $0.timeMs - (clock.speechStartFeedMs ?? 0) },
            speechStartFeedMs: clock.speechStartFeedMs, speechEndFeedMs: clock.speechEndFeedMs,
            error: nil
        )
    }
}

/// Mutable state shared between the feed task and the result consumer.
/// The VAD handle and library pointers are only touched from the feed task or
/// before it starts, so the class is safe to share across isolation domains.
extension AppleCandidate: @unchecked Sendable {}

final class FileLocks: @unchecked Sendable {
    private let lock = NSLock()
    private var _partials = [PartialEvent]()
    private var _ownEndpointMs: Double?
    private var _gateEndpointMs: Double?

    var partials: [PartialEvent] { lock.lock(); defer { lock.unlock() }; return _partials }
    var ownEndpointMs: Double? { lock.lock(); defer { lock.unlock() }; return _ownEndpointMs }
    var gateEndpointMs: Double? { lock.lock(); defer { lock.unlock() }; return _gateEndpointMs }
    func add(_ event: PartialEvent) { lock.lock(); _partials.append(event); lock.unlock() }
    func setOwnEndpoint(_ value: Double) { lock.lock(); _ownEndpointMs = value; lock.unlock() }
    func setGateEndpoint(_ value: Double) { lock.lock(); _gateEndpointMs = value; lock.unlock() }
}