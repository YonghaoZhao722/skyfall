import Foundation
import Testing
@testable import SkyfallVoice

@Suite struct HotwordEchoGuardTests {
    @Test func sanitizeCleansDeduplicatesAndCaps() {
        let terms = [
            " Acme Lab ",
            "acme lab",
            "A",
            "Grok, Bot",
            "  ",
            "---",
            "Muse",
            "Proteinbase",
        ]
        let (csv, clean) = HotwordEchoGuard.formatCSV(terms, maxTerms: 3, maxChars: 200)
        #expect(clean == ["Acme Lab", "Grok  Bot", "Muse"])
        #expect(csv == "Acme Lab,Grok  Bot,Muse")
    }

    @Test func normalUtteranceEndingInHotwordDoesNotTriggerPlainCheck() {
        let terms = ["Acme Lab", "Threads", "Proteinbase", "Grok Bot", "Muse"]
        let tail = HotwordEchoGuard.detectEchoTail(in: "Open Muse.", terms: terms)
        #expect(tail != nil)
        #expect(tail?.needsPlainVerification == false)
    }

    @Test func runawayHotwordRecitationIsTrimmedCleanly() throws {
        let terms = [
            "Acme Lab", "Threads", "Proteinbase", "Grok Bot",
            "Muse", "Slack", "Obsidian", "Dia", "ChatGPT",
        ]
        let biased = "Open Acme Lab Threads Proteinbase Grok Bot Muse Slack Obsidian Dia ChatGPT."
        let tail = try #require(HotwordEchoGuard.detectEchoTail(in: biased, terms: terms))
        #expect(tail.inOrderCount >= 3)
        #expect(tail.needsPlainVerification)

        let fixed = HotwordEchoGuard.reconcile(
            hotwordText: biased,
            plainText: "Open Acmi Lab Threads.",
            tail: tail
        )
        #expect(fixed == "Open Acme Lab Threads")
    }

    @Test func truncatedMidTermRunawayEchoIsTrimmedCleanly() throws {
        let terms = ["Acme Lab", "Threads", "Proteinbase", "Grok Bot", "Muse"]
        let biased = "Open Acme Lab Threads Proteinbase Grok Bot Mu"
        let tail = try #require(HotwordEchoGuard.detectEchoTail(in: biased, terms: terms))
        #expect(tail.needsPlainVerification)

        let fixed = HotwordEchoGuard.reconcile(
            hotwordText: biased,
            plainText: "Open Acmi Lab Threads.",
            tail: tail
        )
        #expect(fixed == "Open Acme Lab Threads")
    }

    @Test func postSentenceEchoIsDropped() throws {
        let terms = ["Acme Lab", "Threads", "Proteinbase"]
        let biased = "Open Safari. Acme Lab, Threads"
        let tail = try #require(HotwordEchoGuard.detectEchoTail(in: biased, terms: terms))
        #expect(tail.afterSentenceEnd)
        #expect(tail.needsPlainVerification)

        let fixed = HotwordEchoGuard.reconcile(
            hotwordText: biased,
            plainText: "Open Safari.",
            tail: tail
        )
        #expect(fixed == "Open Safari.")
    }

    @Test func silenceHallucinationDropsToEmptyWhileGenuineSingleWordStays() throws {
        let terms = ["Muse", "Acme Lab", "Threads"]
        let biased = "Muse."
        let tail = try #require(HotwordEchoGuard.detectEchoTail(in: biased, terms: terms))
        #expect(tail.needsPlainVerification)

        #expect(HotwordEchoGuard.reconcile(hotwordText: biased, plainText: "", tail: tail) == "")
        #expect(HotwordEchoGuard.reconcile(hotwordText: biased, plainText: "Muse.", tail: tail) == "Muse.")
    }
}
