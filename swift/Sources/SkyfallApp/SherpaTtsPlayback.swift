import AVFoundation
import SkyfallSession
import SkyfallVoice
import Synchronization

protocol ReplySynthesis: Actor {
    func generate(_ text: String, speakerId: Int32, speed: Float) async throws -> (samples: [Float], sampleRate: Int32)
    nonisolated func cancelGeneration()
    /// The whole reply, before its first sentence.
    func prepare(_ text: String) throws
}

extension ReplySynthesis {
    func prepare(_ text: String) throws {}
}

extension SherpaTtsEngine: ReplySynthesis {}

@MainActor
protocol ReplyAudioOutput: AnyObject {
    var audio: AVAudioEngine { get }
    func schedule(_ samples: [Float], rate: Int32, played: @escaping @MainActor @Sendable () -> Void) throws
    func stop()
}

/// A separate output graph. Never reconfigure the microphone or its tap.
@MainActor
private final class SpeakerOutput: ReplyAudioOutput {
    let audio = AVAudioEngine()
    private let player = AVAudioPlayerNode()

    func schedule(_ samples: [Float], rate: Int32, played: @escaping @MainActor @Sendable () -> Void) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let frames = AVAudioFrameCount(exactly: samples.count), frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.floatChannelData?[0]
        else { throw SkyfallVoiceError("Cannot allocate reply audio") }
        buffer.frameLength = frames
        channel.update(from: samples, count: samples.count)

        if player.engine == nil {
            audio.attach(player)
            #if compiler(>=6.4)
            if #available(macOS 27.0, *) {
                try audio.connectNode(player, to: audio.mainMixerNode, format: format)
            } else {
                audio.connect(player, to: audio.mainMixerNode, format: format)
            }
            #else
            audio.connect(player, to: audio.mainMixerNode, format: format)
            #endif
            try audio.start()
        }
        guard audio.isRunning else { throw SkyfallVoiceError("Reply output stopped") }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable _ in
            Task { @MainActor in played() }
        }
        if !player.isPlaying {
            #if compiler(>=6.4)
            if #available(macOS 27.0, *) {
                try player.playAudio()
            } else {
                player.play()
            }
            #else
            player.play()
            #endif
        }
    }

    func stop() {
        if player.engine != nil { player.stop() }
        audio.stop()
        audio.reset()
        if player.engine != nil { audio.detach(player) }
    }
}

/// AVAudioEngine can deliver buffer callbacks as it stops. Invalidate their
/// generation on the notification thread, before waiting for the main actor.
private final class OutputGeneration: Sendable {
    private let live = Atomic(true)
    var valid: Bool { live.load(ordering: .acquiring) }
    @discardableResult func invalidate() -> Bool { live.exchange(false, ordering: .acquiringAndReleasing) }
}

/// Generate at most one sentence ahead. Only a contiguous prefix of actual
/// .dataPlayedBack callbacks can remove text from the fallback.
@MainActor
final class SherpaTtsPlayback: ReplyPlayback {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private struct Buffer {
        let duration: Duration
        let watchdog: Task<Void, Never>
        var played = false
    }

    private let engine: any ReplySynthesis
    private let output: any ReplyAudioOutput
    private let center: NotificationCenter
    private let sleep: Sleep
    private var observer: NSObjectProtocol?
    private var generation: OutputGeneration?
    private var task: Task<Void, Never>?
    private var sentences: [String] = []
    private var confirmedCount = 0
    private var scheduled: [Int: Buffer] = [:]
    private var generating: Int?
    private var synthesisFailed = false
    private var completion: ((String?) -> Void)?
    private var speakerId: Int32 = 0
    private var speed: Float = 1

    init(
        engine: any ReplySynthesis, output: any ReplyAudioOutput = SpeakerOutput(),
        center: NotificationCenter = .default, sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.engine = engine
        self.output = output
        self.center = center
        self.sleep = sleep
    }

    isolated deinit { stop() }

    func play(_ text: String, settings: VoiceSettings, completion: @escaping (String?) -> Void) {
        stop()
        self.completion = completion
        sentences = splitForSpeech(text)
        confirmedCount = 0
        synthesisFailed = false
        speakerId = settings.kokoroSpeakerId
        speed = Float(settings.replySpeed)

        let current = OutputGeneration()
        generation = current
        observer = center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: output.audio, queue: nil
        ) { @Sendable [weak self] _ in
            // Do not even retain the engine here. Tearing it down on its
            // internal notification queue can deadlock.
            guard current.invalidate() else { return }
            Task { @MainActor [weak self] in self?.onInterrupt(current) }
        }
        advance(current)
    }

    private func advance(_ current: OutputGeneration) {
        guard current.valid, generating == nil, scheduled.count < 2 else { return }
        let index = confirmedCount + scheduled.count
        guard !synthesisFailed, index < sentences.count else {
            // Drain previously synthesized audio on OOV or generation failure.
            if scheduled.isEmpty { finish(current) }
            return
        }
        generating = index
        let sentence = sentences[index]
        let whole = index == 0 ? sentences.joined(separator: " ") : nil
        task = Task { [weak self, engine, speakerId, speed] in
            let audio: (samples: [Float], sampleRate: Int32)
            do {
                if let whole { try await engine.prepare(whole) }
                audio = try await engine.generate(sentence, speakerId: speakerId, speed: speed)
            } catch {
                guard let self, current.valid, generating == index else { return }
                generating = nil
                task = nil
                synthesisFailed = true
                advance(current)
                return
            }
            guard let self, current.valid, generating == index else { return }
            generating = nil
            task = nil
            schedule(audio.samples, rate: audio.sampleRate, index: index, current: current)
        }
    }

    private func schedule(_ samples: [Float], rate: Int32, index: Int, current: OutputGeneration) {
        guard rate > 0, !samples.isEmpty else { return onInterrupt(current) }
        let duration = Duration.seconds(Double(samples.count) / Double(rate))
        let queued = scheduled.values.reduce(Duration.zero) { $0 + $1.duration }
        let watchdog = Task { [weak self, sleep] in
            do { try await sleep(queued + duration + .seconds(2)) } catch { return }
            guard !Task.isCancelled, current.valid, self?.scheduled[index]?.played == false else { return }
            self?.onInterrupt(current)
        }
        scheduled[index] = Buffer(duration: duration, watchdog: watchdog)
        do {
            try output.schedule(samples, rate: rate) { [weak self] in
                guard let self, current.valid, scheduled[index]?.played == false else { return }
                scheduled[index]?.watchdog.cancel()
                scheduled[index]?.played = true
                while scheduled[confirmedCount]?.played == true {
                    scheduled[confirmedCount] = nil
                    confirmedCount += 1
                }
                advance(current)
            }
            advance(current)
        } catch {
            onInterrupt(current)
        }
    }

    private func onInterrupt(_ current: OutputGeneration) {
        guard generation === current else { return }
        current.invalidate()
        finish(current)
    }

    private func finish(_ current: OutputGeneration) {
        guard generation === current, let completion else { return }
        let remaining = confirmedCount < sentences.count
            ? sentences[confirmedCount...].joined(separator: " ") : nil
        stop()
        completion(remaining)
    }

    func stop() {
        guard let generation else { return }
        generation.invalidate()
        self.generation = nil
        completion = nil
        if let observer { center.removeObserver(observer) }
        observer = nil
        task?.cancel()
        task = nil
        generating = nil
        engine.cancelGeneration()
        for buffer in scheduled.values { buffer.watchdog.cancel() }
        scheduled.removeAll()
        output.stop()
        sentences.removeAll()
    }
}
