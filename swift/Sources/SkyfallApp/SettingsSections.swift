import AppKit
import AVFoundation
import NaturalLanguage
import SkyfallCore
import SkyfallL10n
import SkyfallOnboarding
import SkyfallSession
import SkyfallVoice
import SwiftUI
import UniformTypeIdentifiers

// ---------------------------------------------------------------------------
// Sections of the Settings window that look after their own values. Where
// macOS holds the truth (login item, permissions, microphones) they read it
// again whenever it may have changed.
// ---------------------------------------------------------------------------

private struct Footnote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - General

struct StartAtLoginSection: View {
    @Environment(\.l10n) private var l10n
    /// Setup shows the same choice.
    let state: OnboardingState
    @State private var status = LoginItem.status
    @State private var problem: String?

    var body: some View {
        Section(l10n.string("startup.title", table: .settings)) {
            Toggle(isOn: Binding(get: { status == .on }, set: { change($0) })) {
                Text(l10n.string("startup.login", table: .settings))
                if status == .needsApproval {
                    Text(l10n.string("startup.disabled", table: .settings))
                }
            }
            if status == .needsApproval {
                Button(l10n.string("startup.open", table: .settings)) { LoginItem.openSystemSettings() }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onAppear { status = LoginItem.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = LoginItem.status
        }
    }

    private func change(_ on: Bool) {
        problem = nil
        do {
            try LoginItem.set(on)
        } catch {
            problem = l10n.format("startup.error", table: .settings, error.localizedDescription)
        }
        status = LoginItem.status
        state.setStartAtLogin(status == .on)
        if on, status == .needsApproval { LoginItem.openSystemSettings() }
    }
}

struct PermissionsSection: View {
    @Environment(\.l10n) private var l10n
    let permissions: Permissions
    /// False once the window is closed, which SwiftUI does not notice.
    let isOnScreen: () -> Bool
    let onMicrophoneAllowed: () -> Void
    @State private var granted: PermissionSnapshot
    @State private var askedForScreen = false

    init(
        permissions: Permissions, isOnScreen: @escaping () -> Bool, onMicrophoneAllowed: @escaping () -> Void
    ) {
        self.permissions = permissions
        self.isOnScreen = isOnScreen
        self.onMicrophoneAllowed = onMicrophoneAllowed
        _granted = State(initialValue: permissions.snapshot())
    }

    var body: some View {
        Section(l10n.string("permissions.title", table: .settings)) {
            row(
                l10n.string("permissions.accessibility", table: .settings),
                l10n.string("permissions.accessibility.detail", table: .settings), granted.accessibility
            ) {
                Task { await permissions.requestAccessibility() }
            }
            row(l10n.string("permissions.screen", table: .settings), screenDetail, granted.screenRecording) {
                if askedForScreen {
                    permissions.openScreenRecordingSettings()
                } else {
                    // Puts Skyfall in the list, and may show the dialog of macOS.
                    askedForScreen = true
                    permissions.requestScreenRecording()
                }
            }
            if askedForScreen, !granted.screenRecording {
                LabeledContent(l10n.string("permissions.granted", table: .settings)) {
                    Button(l10n.string("permissions.relaunch", table: .settings)) { permissions.relaunch() }
                }
            }
            row(
                l10n.string("permissions.mic", table: .settings),
                l10n.string("permissions.mic.detail", table: .settings), granted.microphone
            ) {
                Task {
                    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                        if await permissions.requestMicrophone() { onMicrophoneAllowed() }
                    } else {
                        permissions.openMicrophoneSettings()
                    }
                }
            }
        }
        .task {
            // macOS sends no message when a permission changes.
            while !Task.isCancelled {
                if isOnScreen() { granted = permissions.snapshot() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var screenDetail: String {
        askedForScreen && !granted.screenRecording
            ? l10n.string("permissions.screen.restart", table: .settings) : l10n.string("permissions.screen.detail", table: .settings)
    }

    private func row(
        _ title: String, _ detail: String, _ isGranted: Bool, allow: @escaping () -> Void
    ) -> some View {
        LabeledContent {
            if isGranted {
                Label(l10n.string("permissions.allowed", table: .settings), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button(l10n.string("permissions.allow", table: .settings), action: allow)
                    .accessibilityLabel(l10n.format("permissions.allow.label", table: .settings, title))
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

// MARK: - Actions

struct BlockedAppsSection: View {
    @Environment(\.l10n) private var l10n
    let apps: [String: String]
    let block: (_ bundleId: String, _ name: String) -> Void
    let unblock: (_ bundleId: String) -> Void

    var body: some View {
        Section {
            ForEach(apps.sorted { $0.value < $1.value }, id: \.key) { bundleId, name in
                LabeledContent(name) {
                    Button(l10n.string("remove", table: .settings)) { unblock(bundleId) }
                        .controlSize(.small)
                        .accessibilityLabel(l10n.format("actions.stopBlocking", table: .settings, name))
                }
            }
            AddAppMenu(chosen: apps, prompt: l10n.string("actions.block", table: .settings), add: block)
        } header: {
            Text(l10n.string("actions.blocked", table: .settings))
        } footer: {
            Footnote(l10n.string("actions.blocked.detail", table: .settings))
        }
    }
}

/// Picks an app that runs, or any from the disk.
struct AddAppMenu: View {
    @Environment(\.l10n) private var l10n
    /// Not offered again, by bundle id.
    let chosen: [String: String]
    /// The button of the open panel.
    let prompt: String
    let add: (_ bundleId: String, _ name: String) -> Void

    var body: some View {
        Menu(l10n.string("actions.add", table: .settings)) {
            ForEach(running, id: \.bundleId) { app in
                Button(app.name) { add(app.bundleId, app.name) }
            }
            Divider()
            Button(l10n.string("actions.choose", table: .settings)) { choose() }
        }
        .fixedSize()
    }

    private var running: [(bundleId: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0 != .current }
            .compactMap { app in
                guard let id = app.bundleIdentifier, chosen[id] == nil, let name = app.localizedName else { return nil }
                return (id, name)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.prompt = prompt
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier else { continue }
            add(id, FileManager.default.displayName(atPath: url.path).replacing(/\.app$/, with: ""))
        }
    }
}

// MARK: - Voice

struct IgnoreMacSoundRow: View {
    @Environment(\.l10n) private var l10n
    @ObservedObject var store: SnapshotStore
    let speakReplies: Bool
    @Binding var isOn: Bool

    var body: some View {
        // Shown as on while spoken replies turn it on; the choice is kept.
        Toggle(isOn: speakReplies ? .constant(true) : $isOn) {
            Text(l10n.string("voice.ignoreMac", table: .settings))
            Text(caption)
        }
        .disabled(speakReplies)
    }

    private var caption: String {
        if speakReplies || isOn, store.snapshot.micEnabled, store.snapshot.echoCancellationMissing {
            return l10n.string("voice.ignoreMac.missing", table: .settings)
        }
        return l10n.string(speakReplies ? "voice.ignoreMac.replies" : "voice.ignoreMac.detail", table: .settings)
    }
}

struct MicrophoneRows: View {
    @Environment(\.l10n) private var l10n
    @ObservedObject var store: SnapshotStore
    let onChange: () -> Void
    @State private var chosen = VoiceSettings().inputDevice
    @State private var inputs = AudioInputs.available()

    var body: some View {
        Picker(selection: Binding(get: { chosen }, set: { change($0) })) {
            Text(l10n.string("voice.default", table: .settings)).tag(String?.none)
            Divider()
            ForEach(inputs) { Text($0.name).tag(Optional($0.id)) }
            if let chosen, isMissing { Text(l10n.string("voice.disconnected", table: .settings)).tag(Optional(chosen)) }
        } label: {
            Text(l10n.string("permissions.mic", table: .settings))
            if isMissing { Text(l10n.string("voice.disconnected.detail", table: .settings)) }
        }
        .pickerStyle(.menu)
        .task {
            while !Task.isCancelled {
                inputs = AudioInputs.available()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        LabeledContent(l10n.string("voice.level", table: .settings)) {
            if store.snapshot.micEnabled {
                ProgressView(value: MicLevel.display(rms: store.snapshot.inputLevel))
                    .frame(width: 180)
                    .accessibilityLabel(l10n.string("voice.level", table: .settings))
            } else {
                Text(l10n.string("voice.off", table: .settings)).foregroundStyle(.secondary)
            }
        }
    }

    private var isMissing: Bool {
        chosen.map { id in !inputs.contains { $0.id == id } } ?? false
    }

    private func change(_ id: String?) {
        guard id != chosen else { return }
        chosen = id
        VoiceSettings().inputDevice = id
        onChange()
    }
}

struct SpeechLanguageRow: View {
    @Environment(\.l10n) private var l10n
    let engine: VoiceEngineKind
    let onChange: () -> Void
    @State private var chosen = VoiceSettings().speechLanguage
    @State private var languages: [String] = []

    var body: some View {
        Picker(selection: Binding(get: { chosen }, set: { change($0) })) {
            ForEach(choices, id: \.self) { Text(Self.name($0, l10n: l10n)).tag($0) }
        } label: {
            Text(l10n.string("voice.language", table: .settings))
            Text(engine == .appleSpeechAnalyzer
                 ? l10n.string("voice.language.detail", table: .settings)
                 : engine == .qwen3ASR
                 ? l10n.string("voice.language.qwen3ASR", table: .settings)
                 : l10n.string("voice.language.apple", table: .settings))
        }
        .pickerStyle(.menu)
        .disabled(engine != .appleSpeechAnalyzer)
        .task { languages = await AppleSpeechEngine.supportedLanguages() }
    }

    /// The chosen one is there before the list has loaded.
    private var choices: [String] {
        Set(languages + [chosen]).sorted {
            Self.name($0, l10n: l10n).localizedStandardCompare(Self.name($1, l10n: l10n)) == .orderedAscending
        }
    }

    static func name(_ language: String, l10n: L10n = .english) -> String {
        l10n.locale.localizedString(forIdentifier: language) ?? language
    }

    private func change(_ language: String) {
        guard language != chosen else { return }
        chosen = language
        VoiceSettings().speechLanguage = language
        onChange()
    }
}

/// One row of the speech corrections, also while it is half filled in.
struct SpeechCorrection: Identifiable, Equatable {
    let id = UUID()
    var heard = ""
    var meant = ""

    static func rows(_ words: [String: String]) -> [SpeechCorrection] {
        words.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { SpeechCorrection(heard: $0.key, meant: $0.value) }
    }

    /// Only complete rows; of two for the same words the later one counts.
    static func words(_ rows: [SpeechCorrection]) -> [String: String] {
        var words: [String: String] = [:]
        for row in rows {
            let heard = row.heard.trimmingCharacters(in: .whitespacesAndNewlines)
            let meant = row.meant.trimmingCharacters(in: .whitespacesAndNewlines)
            if !heard.isEmpty, !meant.isEmpty { words[heard] = meant }
        }
        return words
    }
}

struct SpeechCorrectionsSection: View {
    @Environment(\.l10n) private var l10n
    @State private var rows: [SpeechCorrection]
    @FocusState private var focused: UUID?

    init(words: [String: String] = CustomWords.load()) {
        _rows = State(initialValue: SpeechCorrection.rows(words))
    }

    var body: some View {
        Section {
            if !rows.isEmpty {
                HStack(spacing: 8) {
                    Text(l10n.string("corrections.heard", table: .settings)).frame(maxWidth: .infinity, alignment: .leading)
                    arrow.hidden()
                    Text(l10n.string("corrections.meant", table: .settings)).frame(maxWidth: .infinity, alignment: .leading)
                    removeButton {}.hidden()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            ForEach($rows) { $row in
                HStack(spacing: 8) {
                    TextField(
                        l10n.string("corrections.heard", table: .settings), text: $row.heard,
                        prompt: Text(l10n.string("corrections.heard.example", table: .settings))
                    )
                    .focused($focused, equals: row.id)
                    arrow
                    TextField(
                        l10n.string("corrections.meant", table: .settings), text: $row.meant,
                        prompt: Text(l10n.string("corrections.meant.example", table: .settings))
                    )
                    removeButton { rows.removeAll { $0.id == row.id } }
                        .accessibilityLabel(l10n.format("corrections.remove", table: .settings, row.heard))
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
            }
            Button(l10n.string("corrections.add", table: .settings)) {
                let row = SpeechCorrection()
                rows.append(row)
                // The field is there after this update.
                Task { focused = row.id }
            }
            .disabled(rows.count >= CustomWords.maxEntries)
        } header: {
            Text(l10n.string("corrections.title", table: .settings))
            Text(l10n.string("corrections.detail", table: .settings))
        } footer: {
            Footnote(l10n.string("corrections.note", table: .settings))
        }
        .onChange(of: rows) { try? CustomWords.save(SpeechCorrection.words(rows)) }
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle.fill").foregroundStyle(.secondary) }
            .buttonStyle(.plain)
    }
}

/// The voices offered for replies.
enum ReplyVoices {
    struct Choice: Identifiable, Equatable {
        let id: String
        let title: String
        let language: String
        let quality: AVSpeechSynthesisVoiceQuality

        var novelty = false

        var code: String { Locale(identifier: language).language.languageCode?.identifier ?? language }
    }

    static let kokoroLanguages: Set<String> = ["en", "zh"]
    /// The languages Skyfall takes requests in, so answers come in them.
    static let languages = ["en", "de", "es", "fr", "ko", "pl", "zh"]

    /// The language to read a reply in, as a code. App names and version
    /// numbers often appear inside Chinese replies, so the script goes first.
    static func language(of text: String) -> String {
        var han = 0, kana = 0, letters = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            if scalar.properties.isIdeographic { han += 1 }
            if (0x3040...0x30FF).contains(scalar.value) { kana += 1 }
            letters += 1
        }
        if han + kana > 0, (han + kana) * 5 >= letters { return kana > 0 ? "ja" : "zh" }
        // A word or two fits many languages; then Skyfall's own go first. Hints
        // for a clear text would only hide the languages without one.
        let hints = Dictionary(uniqueKeysWithValues: languages.map {
            (NLLanguage($0 == "zh" ? "zh-Hans" : $0), $0 == "en" ? 0.4 : 0.1)
        })
        let best = guess(text, hints: [:], least: 0.8) ?? guess(text, hints: hints, least: 0.5)
        return best.flatMap { Locale(identifier: $0.rawValue).language.languageCode?.identifier } ?? "en"
    }

    private static func guess(_ text: String, hints: [NLLanguage: Double], least: Double) -> NLLanguage? {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageHints = hints
        recognizer.processString(text)
        return recognizer.languageHypotheses(withMaximum: 1).first { $0.value >= least }?.key
    }

    /// The code with the region it is spoken in most: "pl-PL", "en-US".
    static func locale(for language: String) -> String {
        let region = Locale.Language(identifier: Locale.Language(identifier: language).maximalIdentifier).region
        return region.map { "\(language)-\($0.identifier)" } ?? language
    }

    /// What the play button says, in the languages it has a sentence for.
    static let samples = [
        "en": "Hi, I'm Skyfall. This is how I sound.",
        "de": "Hallo, ich bin Skyfall. So klinge ich.",
        "es": "Hola, soy Skyfall. Así suena mi voz.",
        "fr": "Bonjour, je suis Skyfall. Voici ma voix.",
        "it": "Ciao, sono Skyfall. Questa è la mia voce.",
        "ja": "こんにちは、Skyfallです。これが私の声です。",
        "ko": "안녕하세요, Skyfall입니다. 제 목소리는 이렇습니다.",
        "pl": "Cześć, jestem Skyfall. Tak brzmi mój głos.",
        "pt": "Olá, eu sou o Skyfall. Esta é a minha voz.",
        "zh": "你好，我是 Skyfall。这是我的声音。",
    ]

    /// A sample of what is chosen, in the language of the voice. Automatic has
    /// none of its own, so it speaks the one of the interface.
    static func sample(
        settings: VoiceSettings, interface: String, lookup: (String) -> Choice?
    ) -> (text: String, spoken: SpokenAs) {
        func sentence(_ code: String) -> String { samples[code] ?? samples["en"]! }
        if settings.replyEngine == .kokoro {
            let code = settings.kokoroSpeakerId < VoiceSettings.defaultKokoroSpeaker ? "en" : "zh"
            return (sentence(code), SpokenAs(language: code))
        }
        if let voice = settings.replyVoice.flatMap(lookup) {
            return (sentence(voice.code), SpokenAs(language: voice.code, voice: voice.id))
        }
        let code = Locale(identifier: interface).language.languageCode?.identifier ?? "en"
        return (sentence(code), SpokenAs(language: samples[code] == nil ? "en" : code))
    }

    /// Only a quality upgrade can displace the system choice. Localized
    /// names and the order of the Settings menu never enter this comparison.
    static func automatic(for language: String, systemDefault: Choice?, choices: [Choice]) -> Choice? {
        let target = locale(for: language)
        let upgrade = choices.filter {
            !$0.novelty && $0.code == language && $0.quality.rawValue > (systemDefault?.quality.rawValue ?? 0)
        }.min {
            if $0.quality != $1.quality { return $0.quality.rawValue > $1.quality.rawValue }
            if ($0.language == target) != ($1.language == target) { return $0.language == target }
            return $0.id < $1.id
        }
        return upgrade ?? systemDefault
    }

    static func choice(_ voice: AVSpeechSynthesisVoice, l10n: L10n? = nil) -> Choice {
        Choice(id: voice.identifier, title: l10n.map { title(voice, l10n: $0) } ?? "", language: voice.language,
               quality: voice.quality, novelty: voice.voiceTraits.contains(.isNoveltyVoice))
    }

    /// The voices of a language, for its submenu.
    struct Group: Identifiable, Equatable {
        /// The code of the language.
        let id: String
        let choices: [Choice]
    }

    /// A saved identifier can be available even when speechVoices() omits it.
    static func choices(
        voices: [Choice], saved: String?, preferred: [String] = Locale.preferredLanguages,
        lookup: (String) -> Choice?
    ) -> [Group] {
        let wanted = Set((languages + preferred).compactMap {
            Locale(identifier: $0).language.languageCode?.identifier
        })
        var menu = voices.filter { !$0.novelty && wanted.contains($0.code) && $0.id != saved }
        if let voice = saved.flatMap(lookup) { menu.append(voice) }
        return Dictionary(grouping: menu, by: \.code).map { code, choices in
            Group(id: code, choices: choices.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending })
        }.sorted { $0.id < $1.id }
    }

    /// The chosen voice reads its own language only: a Polish voice makes
    /// nonsense of English.
    static func resolve(
        for text: String, as spoken: SpokenAs = SpokenAs(), settings: VoiceSettings,
        lookup: (String) -> Choice?, automatic: (String) -> Choice?
    ) -> Choice? {
        if let voice = spoken.voice.flatMap(lookup) { return voice }
        let code = spoken.language ?? language(of: text)
        if let saved = settings.replyVoice.flatMap(lookup), saved.code == code { return saved }
        return automatic(code)
    }

    static func systemVoice(for text: String, as spoken: SpokenAs, settings: VoiceSettings) -> AVSpeechSynthesisVoice? {
        resolve(for: text, as: spoken, settings: settings, lookup: installed) { code in
            automatic(
                for: code, systemDefault: AVSpeechSynthesisVoice(language: locale(for: code)).map { choice($0) },
                choices: AVSpeechSynthesisVoice.speechVoices().map { choice($0) }
            )
        }.flatMap { AVSpeechSynthesisVoice(identifier: $0.id) }
    }

    static func installed(_ id: String) -> Choice? {
        AVSpeechSynthesisVoice(identifier: id).map { choice($0) }
    }

    /// "Polish"; some languages write their names in lower case.
    static func languageName(_ code: String, l10n: L10n) -> String {
        let name = l10n.locale.localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased(with: l10n.locale) + name.dropFirst()
    }

    static func speakerTitle(_ index: Int, l10n: L10n) -> String {
        let key = switch index {
        case 0, 1: "reply.speaker.us"
        case 2: "reply.speaker.uk"
        default: "reply.speaker.chinese"
        }
        return l10n.format(key, table: .settings, VoiceSettings.kokoroSpeakers[index])
    }

    static func title(_ voice: AVSpeechSynthesisVoice, l10n: L10n = .english) -> String {
        let language = l10n.locale.localizedString(forIdentifier: voice.language) ?? voice.language
        // Some names carry their quality already.
        let quality = switch voice.quality {
        case .enhanced where !voice.name.contains("("): l10n.string("reply.enhanced", table: .settings)
        case .premium where !voice.name.contains("("): l10n.string("reply.premium", table: .settings)
        default: ""
        }
        return l10n.format("reply.voice.label", table: .settings, voice.name, quality, language)
    }
}

/// Whether the sample of the voice plays now.
@MainActor
final class ReplySample: ObservableObject {
    @Published var isPlaying = false
}

struct ReplyVoiceRows: View {
    @Environment(\.l10n) private var l10n
    let speaks: Bool
    @ObservedObject var sample: ReplySample
    /// Plays the sample, or stops it.
    let playSample: () -> Void
    let engineChanged: () -> Void
    let showModels: () -> Void
    @State private var engine = VoiceSettings().replyEngine
    @State private var speaker = VoiceSettings().kokoroSpeakerId
    @State private var voice = VoiceSettings().replyVoice
    @State private var speed = VoiceSettings().replySpeed
    @State private var voices = AVSpeechSynthesisVoice.speechVoices()

    var body: some View {
        Group {
            let available = engine == .system || kokoroDirectory(modelsRoot: SkyfallCore.modelRoot()) != nil
            Picker(l10n.string("reply.engine", table: .settings), selection: $engine) {
                Text(l10n.string("reply.system", table: .settings)).tag(ReplyVoiceEngine.system)
                Text(l10n.string("reply.kokoro", table: .settings)).tag(ReplyVoiceEngine.kokoro)
            }
            .pickerStyle(.menu)
            .onChange(of: engine) {
                VoiceSettings().replyEngine = engine
                engineChanged()
            }
            if engine == .system {
                LabeledContent {
                    HStack(spacing: 8) {
                        voiceMenu
                        playButton
                    }
                } label: {
                    Text(l10n.string("reply.voice", table: .settings))
                    Text(voiceDetail)
                    Text(l10n.string("reply.more", table: .settings))
                }
                .onChange(of: voice) { VoiceSettings().replyVoice = voice }
            } else if available {
                LabeledContent {
                    HStack(spacing: 8) {
                        Picker(l10n.string("reply.speaker", table: .settings), selection: $speaker) {
                            ForEach(VoiceSettings.kokoroSpeakers.indices, id: \.self) { id in
                                Text(ReplyVoices.speakerTitle(id, l10n: l10n)).tag(Int32(id))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        playButton
                    }
                } label: {
                    Text(l10n.string("reply.speaker", table: .settings))
                    Text(l10n.string("reply.kokoro.detail", table: .settings))
                }
                .onChange(of: speaker) { VoiceSettings().kokoroSpeakerId = speaker }
            } else {
                LabeledContent(l10n.string("models.kokoro", table: .settings)) {
                    Button(l10n.string("reply.get", table: .settings), action: showModels)
                        .accessibilityLabel(l10n.string("reply.get.label", table: .settings))
                }
            }
            LabeledContent(l10n.string("reply.speed", table: .settings)) {
                Slider(
                    value: Binding(get: { speed }, set: { speed = $0; VoiceSettings().replySpeed = $0 }),
                    in: VoiceSettings.replySpeeds
                ) {
                    Text(l10n.string("reply.speed", table: .settings))
                } minimumValueLabel: {
                    Text(l10n.string("reply.slow", table: .settings)).font(.caption)
                } maximumValueLabel: {
                    Text(l10n.string("reply.fast", table: .settings)).font(.caption)
                }
                .labelsHidden()
                .foregroundStyle(.secondary)
                .frame(width: 240)
            }
        }
        .disabled(!speaks)
        .onReceive(NotificationCenter.default.publisher(
            for: AVSpeechSynthesizer.availableVoicesDidChangeNotification
        ).receive(on: DispatchQueue.main)) { _ in voices = AVSpeechSynthesisVoice.speechVoices() }
    }

    private var chosen: ReplyVoices.Choice? {
        voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }.map { ReplyVoices.choice($0, l10n: l10n) }
    }

    private var voiceDetail: String {
        guard let chosen else { return l10n.string("reply.automatic.detail", table: .settings) }
        return l10n.format(
            "reply.voice.detail", table: .settings, ReplyVoices.languageName(chosen.code, l10n: l10n)
        )
    }

    /// A language is a submenu: together they have too many voices for one list.
    private var voiceMenu: some View {
        let groups = ReplyVoices.choices(voices: voices.map { ReplyVoices.choice($0, l10n: l10n) }, saved: voice) { id in
            AVSpeechSynthesisVoice(identifier: id).map { ReplyVoices.choice($0, l10n: l10n) }
        }
        let automatic = l10n.string("reply.automatic", table: .settings)
        return Menu(voice == nil ? automatic : chosen?.title ?? l10n.string("reply.missing", table: .settings)) {
            Toggle(automatic, isOn: Binding(get: { voice == nil }, set: { _ in voice = nil }))
            Divider()
            ForEach(groups) { group in
                Menu(ReplyVoices.languageName(group.id, l10n: l10n)) {
                    ForEach(group.choices) { choice in
                        Toggle(choice.title, isOn: Binding(get: { voice == choice.id }, set: { _ in voice = choice.id }))
                    }
                }
            }
        }
        .fixedSize()
        .accessibilityLabel(l10n.string("reply.voice", table: .settings))
    }

    private var playButton: some View {
        let title = l10n.string(sample.isPlaying ? "reply.stop" : "reply.play", table: .settings)
        return Button(action: playSample) {
            Image(systemName: sample.isPlaying ? "stop.fill" : "play.fill").frame(width: 12)
        }
        .help(title)
        .accessibilityLabel(title)
    }
}

// MARK: - Privacy

struct HistorySections: View {
    @Environment(\.l10n) private var l10n
    let log: ActionLog
    let openHistory: () -> Void
    private let settings = HistorySettings()
    @State private var saves = HistorySettings().saves
    @State private var days = HistorySettings().days
    @State private var count = 0
    @State private var asked: Question?

    private enum Question {
        case clear
        case keep(days: Int, deletes: Int)
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { saves }, set: { saves = $0; settings.saves = $0 })) {
                Text(l10n.string("history.save", table: .settings))
                Text(l10n.string("history.save.detail", table: .settings))
            }
            Picker(l10n.string("history.keep", table: .settings), selection: Binding(get: { days }, set: { keep($0) })) {
                Text(l10n.string("history.forever", table: .settings)).tag(Int?.none)
                Text(dayCount(90)).tag(Optional(90))
                Text(dayCount(30)).tag(Optional(30))
                Text(dayCount(7)).tag(Optional(7))
                Text(dayCount(1)).tag(Optional(1))
            }
            .pickerStyle(.menu)
        } header: {
            Text(l10n.string("history.title", table: .settings))
        } footer: {
            Footnote(l10n.string("history.note", table: .settings))
        }
        Section {
            LabeledContent(entryCount(count)) {
                Button(l10n.string("history.open", table: .settings), action: openHistory)
                Button(l10n.string("history.finder", table: .settings)) {
                    NSWorkspace.shared.activateFileViewerSelecting([log.logURL])
                }
                .disabled(!FileManager.default.fileExists(atPath: log.logURL.path))
                Button(l10n.string("history.clear", table: .settings)) { asked = .clear }.disabled(count == 0)
            }
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in reload() }
        .alert(title, isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }), presenting: asked) {
            question in
            Button(l10n.string("delete", table: .settings), role: .destructive) {
                switch question {
                case .clear: log.clear()
                case .keep(let days, _): apply(days)
                }
                reload()
            }
            Button(l10n.string("cancel", table: .settings), role: .cancel) {}
        } message: { _ in
            Text(l10n.string("history.irreversible", table: .settings))
        }
    }

    private func entryCount(_ count: Int) -> String {
        count == 1 ? l10n.string("history.oneEntry", table: .settings)
            : l10n.format("history.entries", table: .settings, count)
    }

    private func dayCount(_ days: Int) -> String {
        days == 1 ? l10n.string("history.oneDay", table: .settings)
            : l10n.format("history.days", table: .settings, days)
    }

    private var title: String {
        switch asked {
        case .keep(let days, let deletes):
            l10n.format("history.expire", table: .settings, entryCount(deletes), dayCount(days))
        default: l10n.string("history.deleteAll", table: .settings)
        }
    }

    private func reload() {
        count = log.entries().count
    }

    private func keep(_ new: Int?) {
        let deletes = new.map { log.countOlder(thanDays: $0) } ?? 0
        if let new, deletes > 0 {
            asked = .keep(days: new, deletes: deletes)
        } else {
            apply(new)
        }
    }

    private func apply(_ new: Int?) {
        days = new
        settings.days = new
        log.expire()
        reload()
    }
}
