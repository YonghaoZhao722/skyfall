import AVFoundation
import SkyfallL10n
import SkyfallSession
import Synchronization
import Testing
@testable import SkyfallApp

@MainActor @Suite struct ReplySpeakerTests {
    private func settings() throws -> VoiceSettings {
        let defaults = try #require(UserDefaults(suiteName: NSTemporaryDirectory() + UUID().uuidString))
        return VoiceSettings(defaults: defaults)
    }

    @Test func languageAndQuality() {
        #expect(ReplyVoices.language(of: "已打开 Safari。") == "zh")
        #expect(ReplyVoices.language(of: "这是中文。") == "zh")
        #expect(ReplyVoices.language(of: "Done — opened Safari") == "en")
        #expect(ReplyVoices.language(of: "3.14!") == "en")
        for (text, code) in [
            ("Masz trzy przypomnienia.", "pl"), ("Tienes dos correos.", "es"), ("Vous avez deux messages.", "fr"),
            ("Sie haben zwei Termine.", "de"), ("알림이 두 개 있습니다.", "ko"), ("リマインダーは二つです。", "ja"),
            ("Hai tre promemoria per oggi.", "it"), ("Você tem duas reuniões amanhã.", "pt"),
            ("Je hebt twee afspraken.", "nl"), ("Two emails from Anna Nowak and Piotr.", "en"),
            ("Tak", "pl"), ("Yes", "en"), ("Notes, Safari, Xcode", "en"),
        ] { #expect(ReplyVoices.language(of: text) == code, "\(text)") }
        #expect(["en", "zh", "pl", "ko"].map(ReplyVoices.locale) == ["en-US", "zh-CN", "pl-PL", "ko-KR"])
    }

    private typealias Voice = ReplyVoices.Choice

    @Test func automaticRequiresStrictUpgrade() {
        let eddy = Voice(id: "eddy", title: "Eddy", language: "en-US", quality: .default)
        let sam = Voice(id: "sam", title: "Samantha", language: "en-US", quality: .default)
        let ting = Voice(id: "ting", title: "Tingting", language: "zh-CN", quality: .default)
        let joke = Voice(id: "novelty", title: "", language: "en-US", quality: .premium, novelty: true)
        let enhanced = Voice(id: "english", title: "", language: "en-GB", quality: .enhanced)
        let other = Voice(id: "enhanced", title: "", language: "en-US", quality: .enhanced)
        let premium = Voice(id: "premium", title: "", language: "en-GB", quality: .premium)
        let standard = [eddy, sam, ting, joke]
        #expect(ReplyVoices.automatic(for: "en", systemDefault: sam, choices: standard) == sam)
        #expect(ReplyVoices.automatic(for: "zh", systemDefault: ting, choices: standard + [premium]) == ting)
        #expect(ReplyVoices.automatic(for: "en", systemDefault: sam, choices: standard + [enhanced]) == enhanced)
        #expect(ReplyVoices.automatic(for: "en", systemDefault: enhanced, choices: [other]) == enhanced)
        #expect(ReplyVoices.automatic(for: "en", systemDefault: enhanced, choices: [other, premium]) == premium)
        #expect(ReplyVoices.automatic(for: "zh", systemDefault: nil, choices: [enhanced]) == nil)
    }

    @Test(arguments: ["en", "zh"])
    func upgradeTiesIgnoreOrderAndDisplayNames(code: String) {
        let target = code == "en" ? "en-US" : "zh-CN"
        let other = code == "en" ? "en-GB" : "zh-TW"
        let standard = Voice(id: "standard", title: "", language: target, quality: .default)
        for title in ["Zulu", "阿"] {
            let best = Voice(id: "b", title: title, language: target, quality: .premium)
            let choices = [
                Voice(id: "a", title: "Alpha", language: other, quality: .premium),
                Voice(id: "c", title: "A", language: target, quality: .premium), best,
            ]
            for order in [choices, Array(choices.reversed())] {
                #expect(ReplyVoices.automatic(for: code, systemDefault: standard, choices: order) == best)
            }
        }
    }

    @Test("A chosen voice reads its own language; the others stay automatic")
    func chosenVoice() throws {
        let settings = try settings()
        let polish = Voice(id: "zosia", title: "Zosia", language: "pl-PL", quality: .default)
        let english = Voice(id: "one", title: "One", language: "en-US", quality: .enhanced)
        let french = Voice(id: "three", title: "Three", language: "fr-FR", quality: .default)
        let greek = Voice(id: "four", title: "Four", language: "el-GR", quality: .default)
        var installed: [Voice] = [polish, english, french, greek]
        func resolve(_ text: String, as spoken: SpokenAs = SpokenAs()) -> String? {
            ReplyVoices.resolve(for: text, as: spoken, settings: settings, lookup: { id in
                installed.first { $0.id == id }
            }, automatic: { Voice(id: "auto-\($0)", title: "", language: $0, quality: .default) })?.id
        }
        #expect(resolve("Masz trzy przypomnienia.") == "auto-pl")
        settings.replyVoice = polish.id
        #expect(resolve("Masz trzy przypomnienia.") == "zosia")
        #expect(resolve("You have three reminders.") == "auto-en")
        #expect(resolve("Done \u{2014} opened Żabka", as: SpokenAs(language: "en")) == "auto-en")
        #expect(resolve("Hi", as: SpokenAs(voice: greek.id)) == "four")

        func menu(_ preferred: [String]) -> [String] {
            ReplyVoices.choices(voices: [polish, english, french, greek], saved: settings.replyVoice, preferred: preferred) { id in
                installed.first { $0.id == id }
            }.map { "\($0.id): " + $0.choices.map(\.id).joined(separator: " ") }
        }
        #expect(menu([]) == ["en: one", "fr: three", "pl: zosia"])
        #expect(menu(["el-GR"]).first == "el: four")
        settings.replyVoice = greek.id
        #expect(menu([]).first == "el: four")
        settings.replyVoice = polish.id
        installed.removeFirst()
        #expect(resolve("Masz trzy przypomnienia.") == "auto-pl")
        #expect(settings.replyVoice == polish.id)
    }

    @Test("The sample is in the language of the voice")
    func sample() throws {
        let settings = try settings()
        func sample(_ interface: String) -> (text: String, spoken: SpokenAs) {
            ReplyVoices.sample(settings: settings, interface: interface) {
                ["zosia": Voice(id: "zosia", title: "", language: "pl-PL", quality: .default),
                 "four": Voice(id: "four", title: "", language: "el-GR", quality: .default)][$0]
            }
        }
        #expect(sample("zh-Hans") == (ReplyVoices.samples["zh"]!, SpokenAs(language: "zh")))
        settings.replyVoice = "zosia"
        #expect(sample("en") == (ReplyVoices.samples["pl"]!, SpokenAs(language: "pl", voice: "zosia")))
        settings.replyVoice = "four"
        #expect(sample("pl") == (ReplyVoices.samples["en"]!, SpokenAs(language: "el", voice: "four")))
        settings.replyVoice = "gone"
        #expect(sample("pl").spoken == SpokenAs(language: "pl"))
        settings.replyEngine = .kokoro
        #expect(sample("pl").spoken == SpokenAs(language: "zh"))
        settings.kokoroSpeakerId = 2
        #expect(sample("pl").spoken == SpokenAs(language: "en"))
        for (code, text) in ReplyVoices.samples { #expect(ReplyVoices.language(of: text) == code) }
        for code in ReplyVoices.languages { #expect(ReplyVoices.samples[code] != nil) }
    }

    @Test("The end of a sample is told once, also when the system voice takes over")
    func sampleEnds() throws {
        let settings = try settings()
        settings.replyEngine = .kokoro
        let system = Player(), neural = Player()
        let speaker = ReplySpeaker(settings: settings, system: { _ in system }, neural: { _ in neural })
        var ends = 0
        func play() { speaker.speak("Hi.", as: SpokenAs(language: "en")) { ends += 1 } }
        play()
        neural.completion?("Hi.")
        #expect(ends == 0 && speaker.isSpeaking)
        system.completion?(nil)
        #expect(ends == 1)
        play()
        speaker.stop()
        #expect(ends == 2)
        play()
        speaker.speak("You have two reminders.")
        #expect(ends == 3)
        speaker.stop()
        #expect(ends == 3)
    }

    @Test("Keys are said by name", arguments: [
        ("⌘T", "Command T"), ("⌘⇧T", "Command Shift T"), ("↩", "Return"), ("⌘[", "Command left bracket"),
        ("F5", "F5"), ("7", "7"),
    ])
    func spokenKeys(keys: String, said: String) {
        #expect(SessionDisplay.spokenKeys(keys) == said)
        let action = ProposedAction(kind: .key, p: nil, needsConfirmation: false, stage: .rule, keys: keys)
        #expect(AppDelegate.spokenDisplay.spokenConfirmation(action) == "Done \u{2014} pressed \(said)")
    }

    @Test("Kokoro is left out of languages it cannot read")
    func kokoroLanguages() throws {
        let settings = try settings()
        settings.replyEngine = .kokoro
        let system = Player(), neural = Player()
        var spoken: [SpokenAs] = []
        let speaker = ReplySpeaker(settings: settings, system: { spoken.append($0); return system }, neural: { _ in neural })
        speaker.speak("알림이 두 개 있습니다.")
        #expect(system.text != nil && neural.text == nil)
        speaker.speak("Done \u{2014} opened Żabka", language: "en")
        #expect(neural.text == "Done \u{2014} opened Żabka")
        neural.completion?("opened Żabka")
        #expect(spoken == [SpokenAs(), SpokenAs(language: "en")])
    }

    @Test func speakerNamesKeepModelOrder() {
        for id in VoiceSettings.kokoroSpeakers.indices {
            let name = VoiceSettings.kokoroSpeakers[id]
            #expect(ReplyVoices.speakerTitle(id, l10n: .english).contains(name))
            #expect(ReplyVoices.speakerTitle(id, l10n: .chinese).contains(name))
            #expect(ReplyVoices.speakerTitle(id, l10n: .english) != ReplyVoices.speakerTitle(id, l10n: .chinese))
        }
        #expect(ReplyVoices.speakerTitle(102, l10n: .chinese) == "中文 · zm_100")
    }

    private final class Player: ReplyPlayback {
        var text: String?
        var completion: ((String?) -> Void)?
        var stops = 0

        func play(_ text: String, settings: VoiceSettings, completion: @escaping (String?) -> Void) {
            self.text = text
            self.completion = completion
        }

        func stop() {
            stops += 1
            completion?(nil) // Some drivers deliver cancellation synchronously.
        }
    }

    @Test func disablingRepliesWhileIgnoringMacSoundStopsOnlySpeech() throws {
        let prefs = try settings()
        prefs.ignoresMacSound = true
        prefs.speakReplies = true
        let controller = SettingsController(l10n: .chinese, echoSettings: prefs)
        let player = Player()
        let speaker = ReplySpeaker(settings: prefs, system: { _ in player })
        var restarts = 0
        controller.onEchoCancellationChange = { restarts += 1 }
        controller.onRepliesDisabled = { speaker.resetVoice() }
        speaker.speak("Hello")
        controller.speakReplies = false
        #expect(prefs.cancelsEcho && !prefs.speakReplies)
        #expect(restarts == 0)
        #expect(!speaker.isSpeaking && player.stops == 1)
        controller.ignoresMacSound = false
        #expect(restarts == 1)
    }

    @Test(arguments: [
        "I could not read the screen.",
        "I reached the limit of 20 actions for one request. Please make a new request.",
        "The screen changed (moved). Say the request again to retry.",
    ])
    func cancelledExplanationPlaysToCompletion(_ text: String) throws {
        let isDecline = text.hasPrefix("I could")
        let proposal = ProposedAction(kind: isDecline ? .decline : .ask, p: nil,
            needsConfirmation: false, stage: .rule, text: isDecline ? text : nil, question: isDecline ? nil : text)
        var snapshot = SessionSnapshot()
        let player = Player()
        let speaker = ReplySpeaker(settings: try settings(), system: { _ in player })
        var changes: [String?] = []
        speaker.onChange = { changes.append($0) }
        let events: [SessionEvent] = [
            .requestStarted(id: "1", text: "Search"), .proposedAction(proposal),
            .responseDone(.cancelled), .state(.micMuted),
        ]
        for event in events {
            snapshot.apply(event)
            AppDelegate.speakEvent(event, snapshot: snapshot, replySpeaker: speaker)
        }
        #expect(snapshot.response == .cancelled)
        #expect(speaker.isSpeaking && player.stops == 0)
        #expect(changes == [text])
        player.completion?(nil)
        player.completion?(nil)
        #expect(changes == [text, nil])
    }

    @Test func explicitStopAndPreemptionEndEchoExactlyOnce() throws {
        let causes: [SessionEvent] = [
            .replyStopRequested, .state(.stopping), .requestStarted(id: "2", text: "Next"), .responseDone(.failed),
        ]
        for cause in causes {
            let player = Player()
            let speaker = ReplySpeaker(settings: try settings(), system: { _ in player })
            var changes: [String?] = []
            speaker.onChange = { changes.append($0) }
            speaker.speak("Explanation")
            for event in [cause, .replyStopRequested, .responseDone(.cancelled)] {
                AppDelegate.speakEvent(event, snapshot: SessionSnapshot(), replySpeaker: speaker)
                #expect(!speaker.isSpeaking)
            }
            player.completion?("late fallback")
            #expect(changes == ["Explanation", nil])
            #expect(player.stops == 1)
        }
    }

    @Test func stopAndLateCompletion() throws {
        let first = Player(), second = Player()
        var queue = [first, second]
        let speaker: any ReplySpeaking = ReplySpeaker(settings: try settings(), system: { _ in queue.removeFirst() })
        var events: [String?] = []
        speaker.onChange = { events.append($0) }
        speaker.speak(" One ")
        speaker.speak("  ")
        speaker.speak("Two")
        #expect(first.stops == 1)
        first.completion?(nil)
        #expect(speaker.isSpeaking)
        #expect(events == ["One", "Two"])
        speaker.stop()
        speaker.stop()
        second.completion?(nil)
        #expect(second.stops == 1)
        #expect(!speaker.isSpeaking)
        #expect(events == ["One", "Two", nil])
    }

    @Test func neuralFallbackKeepsOneEchoWindow() throws {
        let settings = try settings()
        settings.replyEngine = .kokoro
        let system = Player(), neural = Player()
        let speaker = ReplySpeaker(settings: settings, system: { _ in system }, neural: { _ in neural })
        var events: [String?] = []
        speaker.onChange = { events.append($0) }
        speaker.speak("你好。Hello.")
        neural.completion?("Hello.")
        neural.completion?(nil)
        #expect(system.text == "Hello.")
        #expect(speaker.isSpeaking)
        #expect(events == ["你好。Hello."])
        system.completion?(nil)
        #expect(events == ["你好。Hello.", nil])
    }

    private actor Synthesis: ReplySynthesis {
        enum Failure: Error { case unavailable }
        private(set) var generated: [String] = []
        private let gate: AsyncStream<Void>?

        init(gate: AsyncStream<Void>? = nil) { self.gate = gate }

        func generate(_ text: String, speakerId: Int32, speed: Float) async throws -> (samples: [Float], sampleRate: Int32) {
            generated.append(text)
            if let gate { for await _ in gate { break } }
            if text == "Fail." { throw Failure.unavailable }
            return ([0, 0.25, 0], 24_000)
        }

        nonisolated let cancelled = Atomic(false)
        nonisolated func cancelGeneration() { cancelled.store(true, ordering: .relaxed) }
    }

    private final class Output: ReplyAudioOutput {
        let audio = AVAudioEngine()
        var callbacks: [@MainActor @Sendable () -> Void] = []
        var failOnSchedule = false
        var stops = 0
        var stopped: Bool { stops > 0 }
        func schedule(_ samples: [Float], rate: Int32, played: @escaping @MainActor @Sendable () -> Void) throws {
            #expect(rate == 24_000)
            #expect(samples == [0, 0.25, 0])
            if failOnSchedule { throw Synthesis.Failure.unavailable }
            callbacks.append(played)
        }
        func stop() { stops += 1 }

        func waitForBuffers(_ count: Int) async throws {
            for _ in 0..<200 where callbacks.count < count { try await Task.sleep(for: .milliseconds(5)) }
            try #require(callbacks.count == count)
        }
    }

    @Test func firstSentenceFailureUsesSystemForTheWholeReply() async throws {
        let settings = try settings()
        settings.replyEngine = .kokoro
        let output = Output(), engine = Synthesis(), system = Player()
        let speaker = ReplySpeaker(settings: settings, system: { _ in system }, neural: { _ in
            SherpaTtsPlayback(engine: engine, output: output)
        })
        speaker.speak("Fail. Later.")
        for _ in 0..<200 where system.text == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(output.callbacks.isEmpty)
        #expect(system.text == "Fail. Later.")
        #expect(speaker.isSpeaking)
        system.completion?(nil)
        #expect(!speaker.isSpeaking)
    }

    @Test func waitsForLastSpeakerCallback() async throws {
        let engine = Synthesis(), output = Output()
        let playback = SherpaTtsPlayback(engine: engine, output: output)
        var completions: [String?] = []
        playback.play("First. 第二句。Third.", settings: try settings()) { completions.append($0) }
        try await output.waitForBuffers(2)
        #expect(await engine.generated == ["First.", "第二句。"])
        output.callbacks[0]()
        try await output.waitForBuffers(3)
        output.callbacks[1]()
        #expect(completions.isEmpty)
        output.callbacks[2]()
        #expect(completions == [nil])
    }

    @Test func failureSkipsPlayedPrefix() async throws {
        let engine = Synthesis(), output = Output()
        let playback = SherpaTtsPlayback(engine: engine, output: output)
        var completions: [String?] = []
        playback.play("First. Fail. Last.", settings: try settings()) { completions.append($0) }
        try await output.waitForBuffers(1)
        #expect(completions.isEmpty)
        output.callbacks[0]()
        for _ in 0..<200 where completions.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(completions == ["Fail. Last."])
        #expect(await engine.generated == ["First.", "Fail."])
    }

    @Test func stopDiscardsQueuedSpeech() async throws {
        let engine = Synthesis(), output = Output()
        let playback = SherpaTtsPlayback(engine: engine, output: output)
        playback.play("First. Second. Third.", settings: try settings()) { _ in Issue.record("Stopped reply completed") }
        try await output.waitForBuffers(2)
        playback.stop()
        for played in output.callbacks { played() }
        #expect(output.stopped)
        let wasCancelled = engine.cancelled.load(ordering: .relaxed)
        #expect(wasCancelled)
        #expect(await engine.generated == ["First.", "Second."])
    }

    private final class Center: NotificationCenter, @unchecked Sendable {
        private let active = Mutex(0)
        var count: Int { active.withLock { $0 } }

        override func addObserver(
            forName name: Notification.Name?, object obj: Any?, queue: OperationQueue?,
            using block: @escaping @Sendable (Notification) -> Void
        ) -> NSObjectProtocol {
            #expect(name == .AVAudioEngineConfigurationChange)
            #expect(obj is AVAudioEngine)
            #expect(queue == nil)
            active.withLock { $0 += 1 }
            return super.addObserver(forName: name, object: obj, queue: queue, using: block)
        }

        override func removeObserver(_ observer: Any) {
            active.withLock { $0 -= 1 }
            super.removeObserver(observer)
        }

        @MainActor func interrupt(_ output: Output) {
            post(name: .AVAudioEngineConfigurationChange, object: output.audio)
        }
    }

    private actor ManualClock {
        var delays: [Duration] = []
        var timers: [CheckedContinuation<Void, Never>] = []

        func sleep(_ delay: Duration) async {
            delays.append(delay)
            await withCheckedContinuation { timers.append($0) }
        }

        func fire() {
            for timer in timers { timer.resume() }
            timers.removeAll()
        }
    }

    private func waitFor(_ predicate: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await predicate())
    }

    @Test func interruptionDuringFirstSentenceKeepsEchoOpen() async throws {
        let center = Center(), output = Output(), system = Player(), engine = Synthesis()
        let prefs = try settings()
        prefs.replyEngine = .kokoro
        let speaker = ReplySpeaker(settings: prefs, system: { _ in system }, neural: { _ in
            SherpaTtsPlayback(engine: engine, output: output, center: center)
        })
        var changes: [String?] = []
        speaker.onChange = { changes.append($0) }
        speaker.speak("First. Second. Third.")
        try await output.waitForBuffers(2)
        center.interrupt(output)
        #expect(!output.stopped) // no teardown inside the notification
        try await waitFor { system.text != nil }
        #expect(system.text == "First. Second. Third.")
        #expect(output.stopped && center.count == 0)
        let cancelled = engine.cancelled.load(ordering: .relaxed)
        #expect(cancelled)
        #expect(changes == ["First. Second. Third."])
        system.completion?(nil)
        #expect(changes == ["First. Second. Third.", nil])
    }

    @Test func interruptionAfterFirstKeepsSecondAndThird() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First. Second. Third.", settings: try settings()) { result.append($0) }
        try await output.waitForBuffers(2)
        output.callbacks[0]()
        try await output.waitForBuffers(3)
        center.interrupt(output)
        try await waitFor { !result.isEmpty }
        #expect(result == ["Second. Third."])
    }

    @Test func interruptionWhileGenerating() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let center = Center(), engine = Synthesis(gate: gate.stream), output = Output()
        let playback = SherpaTtsPlayback(engine: engine, output: output, center: center)
        var result: [String?] = []
        playback.play("First. Second.", settings: try settings()) { result.append($0) }
        try await waitFor { await engine.generated.count == 1 }
        center.interrupt(output)
        try await waitFor { !result.isEmpty }
        gate.continuation.finish()
        let cancelled = engine.cancelled.load(ordering: .relaxed)
        #expect(cancelled)
        #expect(output.callbacks.isEmpty && center.count == 0)
        #expect(result == ["First. Second."])
    }

    @Test func watchdogIncludesQueuedAudioAndResumesAtMissingCallback() async throws {
        let clock = ManualClock(), output = Output(), center = Center()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center, sleep: clock.sleep)
        var result: [String?] = []
        playback.play("First. Second.", settings: try settings()) { result.append($0) }
        try await waitFor { await clock.delays.count == 2 }
        let delays = await clock.delays.sorted()
        #expect(delays == [.seconds(2) + .microseconds(125), .seconds(2) + .microseconds(250)])
        output.callbacks[0]()
        await clock.fire()
        try await waitFor { !result.isEmpty }
        #expect(result == ["Second."])
        #expect(output.stopped && center.count == 0)
        output.callbacks[1]()
        #expect(result.count == 1)
    }

    @Test func configurationChangeWinsOverQueuedBufferCallback() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First. Second.", settings: try settings()) { result.append($0) }
        try await output.waitForBuffers(2)
        center.interrupt(output)
        for callback in output.callbacks { callback() }
        #expect(result.isEmpty)
        try await waitFor { !result.isEmpty }
        #expect(result == ["First. Second."])
    }

    @Test func concurrentDeviceChangeAndPlaybackConfirmAtMostOnePrefix() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First. Second.", settings: try settings()) { result.append($0) }
        try await output.waitForBuffers(2)
        // AVAudioEngine posts off the main actor. Only the object's identity
        // is used by the posting thread.
        struct AudioBox: @unchecked Sendable { let value: AVAudioEngine }
        let audio = AudioBox(value: output.audio)
        let change = Task.detached { center.post(name: .AVAudioEngineConfigurationChange, object: audio.value) }
        output.callbacks[0]()
        await change.value
        output.callbacks[1]()
        try await waitFor { !result.isEmpty }
        #expect(result == ["First. Second."] || result == ["Second."])
        #expect(output.stops == 1 && center.count == 0)
    }

    @Test func duplicateNotificationsAndLateCallbacksCannotFinishTwice() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First.", settings: try settings()) { result.append($0) }
        try await output.waitForBuffers(1)
        center.interrupt(output)
        center.interrupt(output)
        try await waitFor { !result.isEmpty }
        output.callbacks[0]()
        center.interrupt(output)
        #expect(output.stops == 1 && center.count == 0)
        #expect(result == ["First."])
    }

    @Test func userStopBeatsPendingInterrupt() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        playback.play("First.", settings: try settings()) { _ in Issue.record("Unexpected fallback") }
        try await output.waitForBuffers(1)
        center.interrupt(output)
        playback.stop()
        playback.stop()
        await Task.yield()
        output.callbacks[0]()
        #expect(center.count == 0 && output.stops == 1)
    }

    @Test func userStopBeatsWatchdog() async throws {
        let clock = ManualClock(), output = Output(), center = Center()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center, sleep: clock.sleep)
        playback.play("First.", settings: try settings()) { _ in Issue.record("Unexpected fallback") }
        try await waitFor { await clock.delays.count == 1 }
        playback.stop()
        await clock.fire()
        await Task.yield()
        #expect(center.count == 0 && output.stops == 1)
    }

    @Test func observerFiltersOtherEnginesAndDetachesOnCompletion() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First.", settings: try settings()) { result.append($0) }
        try await output.waitForBuffers(1)
        #expect(center.count == 1)
        center.interrupt(Output())
        await Task.yield()
        #expect(result.isEmpty && !output.stopped)
        output.callbacks[0]()
        #expect(center.count == 0)
        center.interrupt(output)
        await Task.yield()
        #expect(result == [nil])
    }

    @Test func failedAudioStartupDetachesObserver() async throws {
        let center = Center(), output = Output()
        output.failOnSchedule = true
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First. Second.", settings: try settings()) { result.append($0) }
        try await waitFor { !result.isEmpty }
        #expect(result == ["First. Second."])
        #expect(center.count == 0 && output.stops == 1)
    }

    @Test func deinitDetachesObserver() async throws {
        let center = Center(), output = Output()
        var playback: SherpaTtsPlayback? = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        playback?.play("First.", settings: try settings()) { _ in Issue.record("Unexpected fallback") }
        try await output.waitForBuffers(1)
        #expect(center.count == 1)
        playback = nil
        try await waitFor { center.count == 0 }
        #expect(output.stops == 1)
    }

    @Test func newerReplyPreemptsPendingInterruptAndLateCallbacks() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First.", settings: try settings()) { _ in Issue.record("Stale completion") }
        try await output.waitForBuffers(1)
        center.interrupt(output)
        playback.play("Next.", settings: try settings()) { result.append($0) }
        try await output.waitForBuffers(2)
        output.callbacks[0]()
        #expect(result.isEmpty && center.count == 1)
        output.callbacks[1]()
        #expect(result == [nil] && center.count == 0)
    }

    @Test func outOfOrderCallbackCannotSkipUnconfirmedPrefix() async throws {
        let center = Center(), output = Output()
        let playback = SherpaTtsPlayback(engine: Synthesis(), output: output, center: center)
        var result: [String?] = []
        playback.play("First. Second.", settings: try settings()) { result.append($0) }
        try await output.waitForBuffers(2)
        output.callbacks[1]()
        output.callbacks[1]()
        center.interrupt(output)
        try await waitFor { !result.isEmpty }
        #expect(result == ["First. Second."])
    }
}
