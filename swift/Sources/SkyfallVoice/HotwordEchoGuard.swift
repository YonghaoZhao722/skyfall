import Foundation

// ---------------------------------------------------------------------------
// HotwordEchoGuard — sanitize per-stream Qwen3-ASR hotwords and strip
// context-list echoes at the tail of a transcript (adapted from VoxtMini's
// echo guard idea, extended for mid-sentence runaway list recitations).
//
// When Qwen3-ASR receives a comma-separated hotword list in its prompt head,
// it occasionally keeps reciting subsequent hotwords after finishing the
// spoken phrase (e.g. "Open Acme Lab Threads Proteinbase Grok Bot Muse...")
// or emits hotwords on silence/noise. Detecting ordered hotword runs at the
// tail and reconciling once against a plain (no-hotwords) decode eliminates
// echoes while preserving genuine hotword matches.
// ---------------------------------------------------------------------------

public enum HotwordEchoGuard {
    public static let defaultMaxTerms = 60
    public static let defaultMaxChars = 600

    private static let listMarks: Set<Character> = [
        ",", "，", "、", ";", "；", "/", " ", "\t", "\n", "\r", "\u{3000}",
    ]
    private static let sentenceEnds: Set<Character> = [
        "。", ".", "!", "！", "?", "？", "\n", "…",
    ]
    private static let fillers: Set<String> = [
        "嗯", "呃", "啊", "额", "唔", "哦", "噢", "呣",
        "um", "uh", "hmm", "mm", "ah", "er", "eh",
    ]

    public struct Match: Equatable, Sendable {
        public let termIndex: Int
        public let term: String
        public let startOffset: Int
        public let endOffset: Int
    }

    public struct EchoTail: Equatable, Sendable {
        /// Character offset in the original string where the matched tail begins
        /// (after trimming spaces right before the tail).
        public let prefixEndOffset: Int
        /// Whether the text before the tail is empty or ends with sentence punctuation.
        public let afterSentenceEnd: Bool
        /// Matched hotwords at the tail, in left-to-right order.
        public let matches: [Match]
        /// Length of the longest strictly-increasing trailing run of `termIndex`.
        public let inOrderCount: Int

        /// True when this tail should be verified against a plain (no-hotwords) decode.
        public var needsPlainVerification: Bool {
            if inOrderCount >= 3 { return true }
            if afterSentenceEnd && matches.count >= 2 && inOrderCount >= 2 { return true }
            if prefixEndOffset == 0 && !matches.isEmpty { return true }
            return false
        }
    }

    /// Clean, deduplicate, and bound hotwords for Qwen3-ASR's comma-separated
    /// per-stream option. Commas are replaced so a single term never splits.
    public static func sanitize(
        _ terms: [String],
        maxTerms: Int = defaultMaxTerms,
        maxChars: Int = defaultMaxChars
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        var totalChars = 0
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ",，、;；"))

        for raw in terms {
            guard result.count < maxTerms else { break }
            let cleaned = raw
                .replacingOccurrences(of: ",", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: trimSet)
            guard !cleaned.isEmpty else { continue }
            // Skip single ASCII characters that cause noisy false matches.
            if cleaned.count == 1, cleaned.unicodeScalars.allSatisfy(\.isASCII) { continue }
            guard cleaned.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let key = cleaned.lowercased()
            guard seen.insert(key).inserted else { continue }
            let addedChars = cleaned.count + (result.isEmpty ? 0 : 1)
            if !result.isEmpty, totalChars + addedChars > maxChars { break }
            totalChars += addedChars
            result.append(cleaned)
        }
        return result
    }

    /// Format hotwords as an ASCII comma-separated string along with the
    /// exact sanitized term array in the same order.
    public static func formatCSV(
        _ terms: [String],
        maxTerms: Int = defaultMaxTerms,
        maxChars: Int = defaultMaxChars
    ) -> (csv: String, terms: [String]) {
        let clean = sanitize(terms, maxTerms: maxTerms, maxChars: maxChars)
        return (clean.joined(separator: ","), clean)
    }

    /// Detect a suffix of `text` composed of terms from `terms` (with list or
    /// sentence punctuation between them). Returns `nil` when `text` does not
    /// end in any term from `terms`.
    public static func detectEchoTail(in text: String, terms: [String]) -> EchoTail? {
        guard !text.isEmpty, !terms.isEmpty else { return nil }
        let chars = Array(text)
        let folded = chars.map(foldChar)
        let keys: [[Character]] = terms.map { term in
            term.compactMap { ch in ch.isWhitespace ? nil : foldChar(ch) }
        }

        let endPunctuation = listMarks.union(sentenceEnds)
        var pos = skipBack(chars, from: chars.count, set: endPunctuation)

        // If decoding was truncated mid-term at the end of a runaway list,
        // skip the trailing partial fragment when it prefixes a known term.
        let beforePartial = pos
        var wordStart = pos
        while wordStart > 0 && !endPunctuation.contains(chars[wordStart - 1]) {
            wordStart -= 1
        }
        if wordStart > 0 && wordStart < pos {
            let fragment = Array(folded[wordStart..<pos])
            if !fragment.isEmpty && keys.contains(where: { $0.count > fragment.count && $0.starts(with: fragment) }) {
                let candidatePos = skipBack(chars, from: wordStart, set: listMarks)
                if longestMatchBack(folded: folded, end: candidatePos, keys: keys) != nil {
                    pos = candidatePos
                } else {
                    pos = beforePartial
                }
            }
        }

        var reverseMatches: [Match] = []
        var earliestStart = pos
        while pos > 0 {
            guard let (idx, start) = longestMatchBack(folded: folded, end: pos, keys: keys) else {
                break
            }
            reverseMatches.append(Match(termIndex: idx, term: terms[idx], startOffset: start, endOffset: pos))
            earliestStart = start
            let next = skipBack(chars, from: start, set: listMarks)
            if next == start {
                // Allow a sentence mark only if another term stands immediately before it.
                let acrossSentence = skipBack(chars, from: start, set: endPunctuation)
                if acrossSentence == start { break }
                pos = acrossSentence
            } else {
                pos = next
            }
        }

        guard !reverseMatches.isEmpty else { return nil }
        let matches = Array(reverseMatches.reversed())
        let prefixEnd = skipBack(chars, from: earliestStart, set: [" ", "\t", "\u{3000}"])
        let afterSentenceEnd = prefixEnd == 0 || sentenceEnds.contains(chars[prefixEnd - 1])

        // Longest strictly-increasing trailing run of term indices (matches context order).
        var inOrder = 1
        if matches.count >= 2 {
            var i = matches.count - 1
            while i > 0 && matches[i - 1].termIndex < matches[i].termIndex {
                inOrder += 1
                i -= 1
            }
        }

        return EchoTail(
            prefixEndOffset: prefixEnd,
            afterSentenceEnd: afterSentenceEnd,
            matches: matches,
            inOrderCount: inOrder
        )
    }

    /// Reconcile a hotword-biased transcript that triggered `detectEchoTail`
    /// against a plain (no-hotwords) decode of the same audio.
    public static func reconcile(
        hotwordText: String,
        plainText: String,
        tail: EchoTail
    ) -> String {
        let chars = Array(hotwordText)
        let prefix = String(chars[..<tail.prefixEndOffset])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let plainCount = spokenTokens(plainText)
        if plainCount == 0 {
            return prefix
        }

        let plainFolded = foldNoSpace(plainText)
        let prefixFolded = foldNoSpace(prefix)
        let prefixTokens = spokenTokens(prefix)

        // When the entire text is a single hotword (or short sequence) and
        // plain heard real speech of comparable length, keep what fits.
        var keptCount = 0
        var tokensSoFar = prefixTokens

        // Index where the strictly-increasing trailing echo run begins.
        let runawayStart = tail.inOrderCount >= 3 ? (tail.matches.count - tail.inOrderCount) : tail.matches.count

        // Find the last matched term corroborated literally in plainText
        // (occurring more times in plainText than in prefix) within a tight
        // token budget of plainCount.
        var lastCorroborated = -1
        var runningTokens = prefixTokens
        for (index, match) in tail.matches.enumerated() {
            runningTokens += spokenTokens(match.term)
            let foldedTerm = foldNoSpace(match.term)
            if !foldedTerm.isEmpty,
               countOccurrences(of: foldedTerm, in: plainFolded) > countOccurrences(of: foldedTerm, in: prefixFolded),
               runningTokens <= plainCount + 2
            {
                lastCorroborated = index
            }
        }

        for (index, match) in tail.matches.enumerated() {
            let termTokens = spokenTokens(match.term)
            if index <= lastCorroborated {
                keptCount = index + 1
                tokensSoFar += termTokens
                continue
            }
            // Before any runaway echo starts, keep matched terms while we
            // still haven't reached plainText's spoken word count (preserves
            // phonetic fixes like "LogLive" -> "Lark Lab").
            if tokensSoFar < plainCount && (index < runawayStart || index < tail.matches.count - 2) {
                keptCount = index + 1
                tokensSoFar += termTokens
                continue
            }
            // If there's no runaway list and plain heard at least as many words
            // as keeping this match would require, allow it.
            if tail.inOrderCount < 3, !tail.afterSentenceEnd, tokensSoFar + termTokens <= plainCount {
                keptCount = index + 1
                tokensSoFar += termTokens
                continue
            }
            break
        }

        if keptCount == 0 {
            return prefix
        }
        if keptCount == tail.matches.count {
            return hotwordText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let cutOffset = tail.matches[keptCount - 1].endOffset
        return String(chars[..<cutOffset]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Count spoken words/characters: each CJK character counts as 1, each
    /// Latin/digit word counts as 1; common fillers do not count.
    public static func spokenTokens(_ text: String) -> Int {
        var count = 0
        var word = ""
        func flush() {
            guard !word.isEmpty else { return }
            if !fillers.contains(word.lowercased()) { count += 1 }
            word.removeAll(keepingCapacity: true)
        }
        for ch in text {
            if isLatinWordChar(ch) {
                word.append(ch)
            } else if ch.isLetter || ch.isNumber {
                flush()
                if !fillers.contains(String(ch)) { count += 1 }
            } else {
                flush()
            }
        }
        flush()
        return count
    }

    // MARK: - Helpers

    private static func foldChar(_ ch: Character) -> Character {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return Character(String(ch).lowercased())
        }
        let value = scalar.value
        let normalized: Unicode.Scalar
        if value >= 0xFF01 && value <= 0xFF5E, let ascii = Unicode.Scalar(value - 0xFEE0) {
            normalized = ascii
        } else {
            normalized = scalar
        }
        return Character(String(normalized).lowercased())
    }

    private static func isLatinWordChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        return scalar.value < 0x2E80 && (ch.isLetter || ch.isNumber)
    }

    private static func skipBack(_ chars: [Character], from index: Int, set: Set<Character>) -> Int {
        var i = index
        while i > 0 && set.contains(chars[i - 1]) {
            i -= 1
        }
        return i
    }

    private static func longestMatchBack(
        folded: [Character],
        end: Int,
        keys: [[Character]]
    ) -> (index: Int, start: Int)? {
        var best: (index: Int, start: Int, length: Int)?
        for (index, key) in keys.enumerated() {
            guard !key.isEmpty else { continue }
            if let start = matchBack(folded: folded, end: end, key: key) {
                if best == nil || key.count > best!.length {
                    best = (index, start, key.count)
                }
            }
        }
        return best.map { ($0.index, $0.start) }
    }

    private static func matchBack(folded: [Character], end: Int, key: [Character]) -> Int? {
        var i = end
        var k = key.count - 1
        while k >= 0 {
            if k < key.count - 1 {
                while i > 0 && folded[i - 1].isWhitespace {
                    i -= 1
                }
            }
            if i == 0 || folded[i - 1] != key[k] {
                return nil
            }
            i -= 1
            k -= 1
        }
        if i > 0 && isLatinWordChar(key[0]) && isLatinWordChar(folded[i - 1]) {
            return nil
        }
        return i
    }

    private static func foldNoSpace(_ text: String) -> String {
        String(text.compactMap { ch in
            ch.isWhitespace ? nil : foldChar(ch)
        })
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var range = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: range) {
            count += 1
            range = found.upperBound..<haystack.endIndex
        }
        return count
    }
}
