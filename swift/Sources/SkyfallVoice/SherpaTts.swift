import CSherpaOnnx
import Darwin
import Foundation
import Synchronization

public let kokoroModelID = "kokoro-multi-lang-v1_1"

/// Also used by Settings so an incomplete installation can be downloaded again.
public func kokoroDirectory(modelsRoot: URL) -> URL? {
    let directory = modelsRoot.appendingPathComponent("voice/\(kokoroModelID)")
    for name in ["model.onnx", "voices.bin", "tokens.txt", "lexicon-zh.txt", "lexicon-us-en.txt"] {
        let url = directory.appendingPathComponent(name)
        guard let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              file.isRegularFile == true, let size = file.fileSize, size > 0 else { return nil }
    }
    return directory
}

/// Keep punctuation with its sentence, including runs like “好了？！”.
public func splitForSpeech(_ text: String) -> [String] {
    let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "e.g", "i.e", "etc", "no",
    ]
    var sentences: [String] = []
    var sentence = ""
    var boundary = false
    func flush() {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { sentences.append(trimmed) }
        sentence = ""
        boundary = false
    }
    for index in text.indices {
        let c = text[index]
        if c.isNewline { flush(); continue }
        if boundary && !"。！？.!?\"'”’」』）)]".contains(c) { flush() }
        if c == "." && !boundary {
            let next = text.index(after: index)
            let insideWord = next < text.endIndex && text[next].isASCII
                && (text[next].isLetter || text[next].isNumber)
            let word = sentence.suffix(16).reversed().prefix { $0.isASCII && ($0.isLetter || $0 == ".") }
            let token = String(word.reversed()).lowercased()
            let initials = !token.isEmpty && token.split(separator: ".").allSatisfy { $0.count == 1 }
            boundary = !insideWord && !initials && !abbreviations.contains(token)
        } else if "。！？!?".contains(c) {
            boundary = true
        }
        sentence.append(c)
    }
    flush()
    return sentences
}

/// Resolved only when loading a reply model. ASR-only builds of the library
/// must still be able to create recognizers and VADs.
private struct SherpaTtsSymbols {
    let create: @convention(c) (UnsafePointer<SherpaOnnxOfflineTtsConfig>?) -> OpaquePointer?
    let destroy: @convention(c) (OpaquePointer?) -> Void
    let sampleRate: @convention(c) (OpaquePointer?) -> Int32
    let numSpeakers: @convention(c) (OpaquePointer?) -> Int32
    let generate: @convention(c) (
        OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<SherpaOnnxGenerationConfig>?,
        SherpaOnnxGeneratedAudioProgressCallbackWithArg?, UnsafeMutableRawPointer?
    ) -> UnsafePointer<SherpaOnnxGeneratedAudio>?
    let destroyAudio: @convention(c) (UnsafePointer<SherpaOnnxGeneratedAudio>?) -> Void

    init(_ library: SherpaLibrary) throws {
        func symbol<T>(_ name: String) throws -> T {
            guard let address = dlsym(library.handle, name) else {
                throw SkyfallVoiceError("Missing TTS symbol \(name)")
            }
            return unsafeBitCast(address, to: T.self)
        }
        create = try symbol("SherpaOnnxCreateOfflineTts")
        destroy = try symbol("SherpaOnnxDestroyOfflineTts")
        sampleRate = try symbol("SherpaOnnxOfflineTtsSampleRate")
        numSpeakers = try symbol("SherpaOnnxOfflineTtsNumSpeakers")
        generate = try symbol("SherpaOnnxOfflineTtsGenerateWithConfig")
        destroyAudio = try symbol("SherpaOnnxDestroyOfflineTtsGeneratedAudio")
    }
}

/// Own the temporary file independently so failed model initialization also
/// removes it. The downloaded lexicons are never modified.
final class KokoroLexicon {
    let supplement: URL
    private(set) var words: KokoroWords

    init(englishFile: URL) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-\(UUID()).txt")
        guard !url.path.contains(",") else { throw SkyfallVoiceError("Invalid Kokoro lexicon path") }
        words = KokoroWords(lexicon: try String(contentsOf: englishFile, encoding: .utf8))
        supplement = url
        try save()
    }

    /// sherpa-onnx silently leaves out words it cannot find. True when the
    /// model has to be started again to know the new ones.
    func learn(_ text: String) throws -> Bool {
        guard words.learn(text) else { return false }
        try save()
        return true
    }

    /// Only for this user: the words are from the replies.
    private func save() throws {
        try words.supplement.write(to: supplement, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: supplement.path)
    }

    deinit { try? FileManager.default.removeItem(at: supplement) }
}

/// Confined to the synthesis actor. The library outlives both the engine and
/// every generated waveform.
private final class KokoroModel {
    let library: SherpaLibrary
    let tts: SherpaTtsSymbols
    let lexicon: KokoroLexicon
    let handle: OpaquePointer

    init(root: URL, directory: URL, lexicon: KokoroLexicon) throws {
        guard let path = sherpaLibraryPath(modelsRoot: root), !directory.path.contains(",") else {
            throw SkyfallVoiceError("Kokoro runtime or model path unavailable")
        }
        library = try SherpaLibrary(path: path.path)
        tts = try SherpaTtsSymbols(library)
        self.lexicon = lexicon

        var strings: [UnsafeMutablePointer<CChar>] = []
        defer { for pointer in strings { free(pointer) } }
        func keep(_ value: String) throws -> UnsafePointer<CChar> {
            guard let pointer = strdup(value) else { throw SkyfallVoiceError("TTS allocation failed") }
            strings.append(pointer)
            return UnsafePointer(pointer)
        }
        func file(_ name: String) -> String { directory.appendingPathComponent(name).path }

        var config = SherpaOnnxOfflineTtsConfig()
        config.model.num_threads = 2
        config.model.provider = try keep("cpu")
        config.model.kokoro.model = try keep(file("model.onnx"))
        config.model.kokoro.voices = try keep(file("voices.bin"))
        config.model.kokoro.tokens = try keep(file("tokens.txt"))
        config.model.kokoro.length_scale = 1
        // v2 ignores data_dir. Use the bilingual lexicons for raw text.
        config.model.kokoro.lexicon = try keep([
            file("lexicon-zh.txt"), file("lexicon-us-en.txt"), lexicon.supplement.path,
        ].joined(separator: ","))
        if FileManager.default.fileExists(atPath: file("dict")) {
            config.model.kokoro.dict_dir = try keep(file("dict"))
        }
        let rules = ["date-zh.fst", "number-zh.fst", "phone-zh.fst"].map(file)
            .filter { FileManager.default.fileExists(atPath: $0) }
        if !rules.isEmpty { config.rule_fsts = try keep(rules.joined(separator: ",")) }
        config.max_num_sentences = 1
        config.silence_scale = 1
        guard let handle = tts.create(&config) else { throw SkyfallVoiceError("Kokoro load failed") }
        self.handle = handle
    }

    deinit { tts.destroy(handle) }
}

/// Serializes all native operations, including cold model loading, off the UI
/// actor. Cancellation must not wait behind the synchronous generation call.
public actor SherpaTtsEngine {
    private let modelsRoot: URL
    private var model: KokoroModel?
    private var lexicon: KokoroLexicon?
    private nonisolated let cancelled = Atomic<Bool>(false)

    public init(modelsRoot: URL) { self.modelsRoot = modelsRoot }

    public nonisolated func cancelGeneration() {
        cancelled.store(true, ordering: .relaxed)
    }

    /// Loads the model with every word of `text`. Given the whole reply first,
    /// a new name costs one start of the model and no pause between sentences.
    public func prepare(_ text: String) throws {
        guard let directory = kokoroDirectory(modelsRoot: modelsRoot) else {
            throw SkyfallVoiceError("Kokoro is not installed")
        }
        let lexicon = try lexicon ?? KokoroLexicon(englishFile: directory.appendingPathComponent("lexicon-us-en.txt"))
        self.lexicon = lexicon
        guard try lexicon.learn(KokoroWords.plain(text)) || model == nil else { return }
        model = nil // Never two in memory.
        model = try KokoroModel(root: modelsRoot, directory: directory, lexicon: lexicon)
    }

    /// Render one sentence. The caller can enqueue it while rendering the next.
    public func generate(_ text: String, speakerId: Int32, speed: Float) throws -> (samples: [Float], sampleRate: Int32) {
        cancelled.store(false, ordering: .relaxed)
        try Task.checkCancellation()
        let text = KokoroWords.plain(text)
        try prepare(text)
        guard let model, speakerId >= 0, speakerId < model.tts.numSpeakers(model.handle),
              speed.isFinite, speed > 0, !text.isEmpty, !text.utf8.contains(0)
        else { throw SkyfallVoiceError("Invalid Kokoro synthesis parameters") }
        guard !cancelled.load(ordering: .relaxed) else { throw CancellationError() }
        try Task.checkCancellation()

        var options = SherpaOnnxGenerationConfig()
        options.sid = speakerId
        options.speed = speed
        options.silence_scale = 1
        // The callback only polls cancellation. Read the waveform once, from
        // the returned audio, never retaining a borrowed callback pointer.
        let generateFn = model.tts.generate
        let ttsHandle = model.handle
        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = text.withCString {
            generateFn(ttsHandle, $0, &options, { _, _, _, context in
                guard let context else { return 0 }
                let engine = Unmanaged<SherpaTtsEngine>.fromOpaque(context).takeUnretainedValue()
                return engine.cancelled.load(ordering: .relaxed) ? 0 : 1
            }, context)
        }
        defer { if let result { model.tts.destroyAudio(result) } }
        guard !cancelled.load(ordering: .relaxed) else { throw CancellationError() }
        try Task.checkCancellation()
        guard let audio = result?.pointee, let samples = audio.samples, audio.n > 0,
              audio.sample_rate > 0, audio.sample_rate == model.tts.sampleRate(model.handle)
        else { throw SkyfallVoiceError("Kokoro returned no playable audio") }
        return (Array(UnsafeBufferPointer(start: samples, count: Int(audio.n))), audio.sample_rate)
    }
}
