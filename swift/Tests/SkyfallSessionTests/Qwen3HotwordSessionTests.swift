import Foundation
import Testing
import SkyfallCore
import SkyfallVoice
@testable import SkyfallSession

@Suite struct Qwen3HotwordSessionTests {
    @Test func composePrioritizesCustomScreenRunningDockThenInstalled() {
        let hotwords = UnifiedVoiceSession.composeQwen3Hotwords(
            customWords: ["Grok Bot"],
            screenHints: ["Acme Lab", "Threads", "Grok Bot"],
            runningApps: ["Slack", "Dia"],
            dockApps: ["Muse", "Slack"],
            installedApps: ["Obsidian", "Muse", "Xcode"],
            maxTerms: 7,
            maxChars: 200
        )
        #expect(hotwords == ["Grok Bot", "Acme Lab", "Threads", "Slack", "Dia", "Muse", "Obsidian"])
    }

    @Test(
        "Live multi-voice regression through Qwen3-ASR + per-stream hotwords + EchoGuard",
        .enabled(
            if: ProcessInfo.processInfo.environment["SKYFALL_QWEN3_BENCH_DIR"] != nil
                && qwen3ASRDirectory(modelsRoot: SkyfallCore.modelRoot()) != nil
        )
    )
    func liveMultiVoiceQwen3HotwordRegression() throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SKYFALL_QWEN3_BENCH_DIR"]))
        let engine = try VoiceEngine(modelsRoot: SkyfallCore.modelRoot(), model: .qwen3ASR)

        let hotwordsWithScreen = [
            "Acme Lab", "Threads", "Proteinbase", "Grok Bot",
            "Muse", "Slack", "Obsidian", "Dia", "ChatGPT", "Cursor",
            "Visual Studio Code", "WeChat", "Safari", "Notes", "Spotify",
            "Raycast", "Notion", "Telegram", "Discord", "Arc", "Linear",
            "Figma", "Claude", "Xcode", "Terminal", "Chrome", "Mail", "Calendar",
        ]
        // Anti-hallucination set: ChatGPT is present, Grok Bot is absent.
        let hotwordsWithoutGrok = [
            "Acme Lab", "Threads", "Proteinbase", "Muse",
            "Slack", "Obsidian", "Dia", "ChatGPT", "Cursor",
            "Visual Studio Code", "Safari", "Notes", "Spotify",
        ]

        struct CaseSpec {
            let file: String
            let hotwords: [String]
            let mustContainAny: [String]
            let mustNotContain: [String]
        }

        let cases: [CaseSpec] = [
            CaseSpec(file: "open_muse.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Muse"], mustNotContain: ["ChatGPT", "Proteinbase"]),
            CaseSpec(file: "open_muse_uk.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Muse"], mustNotContain: ["ChatGPT", "Proteinbase"]),
            CaseSpec(file: "open_grokbot.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Grok Bot", "Grokbot"], mustNotContain: ["ChatGPT", "Button"]),
            CaseSpec(file: "check_grokbot.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Grok Bot", "Grokbot"], mustNotContain: ["ChatGPT"]),
            CaseSpec(file: "open_acmelab_threads.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Acme Lab"], mustNotContain: ["Proteinbase", "Obsidian", "ChatGPT"]),
            CaseSpec(file: "open_acmelab_uk.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Acme Lab"], mustNotContain: ["Proteinbase", "Obsidian", "ChatGPT"]),
            CaseSpec(file: "switch_proteinbase.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Proteinbase"], mustNotContain: ["ChatGPT"]),
            CaseSpec(file: "open_obsidian.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Obsidian"], mustNotContain: ["ChatGPT"]),
            CaseSpec(file: "switch_vscode.wav", hotwords: hotwordsWithScreen, mustContainAny: ["Visual Studio Code"], mustNotContain: ["ChatGPT"]),
            CaseSpec(file: "general_en.wav", hotwords: hotwordsWithScreen, mustContainAny: ["brightness"], mustNotContain: ["Acme", "Grok", "Muse", "ChatGPT"]),
            // Anti-hallucination: Grok Bot absent, ChatGPT present.
            CaseSpec(file: "open_grokbot.wav", hotwords: hotwordsWithoutGrok, mustContainAny: ["Grok", "Grog", "GROC"], mustNotContain: ["ChatGPT", "Claude"]),
        ]

        var latencies: [Double] = []
        for item in cases {
            let wavURL = dir.appendingPathComponent(item.file)
            guard FileManager.default.fileExists(atPath: wavURL.path) else {
                Issue.record("Missing fixture \(item.file)")
                continue
            }
            let samples = try WavFile.readMono16k(wavURL).samples
            let plain = try engine.recognizer.transcribe(samples)
            let t0 = DispatchTime.now()
            let text = try engine.recognizer.transcribe(samples, hotwords: item.hotwords)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000
            latencies.append(ms)
            print(String(format: "QWEN3_EN_BENCH | %4.0f ms | %-24s | plain: %-30s | hw: %@", ms, (item.file as NSString).utf8String!, (plain as NSString).utf8String!, text))
            let matched = item.mustContainAny.contains { text.localizedCaseInsensitiveContains($0) }
            #expect(matched, "Expected \(item.file) to contain one of \(item.mustContainAny), got: \(text)")
            for forbidden in item.mustNotContain {
                #expect(!text.localizedCaseInsensitiveContains(forbidden), "Unexpected hallucination '\(forbidden)' in \(item.file): \(text)")
            }
        }

        let silence = [Float](repeating: 0, count: 16_000)
        let silentOut = try engine.recognizer.transcribe(silence, hotwords: hotwordsWithScreen)
        print("QWEN3_EN_BENCH | silence | '\(silentOut)'")
        #expect(silentOut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        latencies.sort()
        if !latencies.isEmpty {
            print(String(format: "QWEN3_EN_BENCH | MEDIAN %.0f ms across %d clips", latencies[latencies.count / 2], latencies.count))
        }
    }
}
