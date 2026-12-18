import Foundation

/// Deterministic vocabulary post-processor using exact, Levenshtein, and Soundex matching.
public enum CustomWords {
    public static let defaultThreshold: Double = 0.18

    public static let builtInVocabulary: [String] = [
        "Glider", "GitHub", "ClickHouse", "Jenkins", "Slack", "Cursor", "Claude", "Claude Code",
        "Parakeet", "Anthropic", "OpenAI", "Gemini", "Xcode", "Terminal", "iTerm", "Safari",
        "Chrome", "Figma", "Linear", "Notion", "Kubernetes", "kubectl", "Terraform", "MongoDB",
        "Valkey", "Redis", "macOS", "Swift", "repo", "PR", "DM"
    ]

    // Protect frequent English words from single-word fuzzy replacement.
    private static let protectedCommonWords: Set<String> = [
        "about", "after", "again", "allow", "also", "back", "best", "call", "close", "cloud",
        "code", "copy", "data", "date", "delete", "done", "down", "edit", "exit", "file",
        "find", "first", "folder", "from", "give", "good", "have", "help", "here", "hide",
        "home", "into", "just", "keep", "last", "left", "less", "line", "link", "list",
        "load", "look", "mail", "make", "menu", "mode", "more", "move", "mute", "name",
        "next", "note", "only", "open", "over", "page", "paste", "path", "play", "quit",
        "read", "real", "redo", "rider", "right", "save", "scroll", "search", "send", "show",
        "size", "sort", "start", "stop", "switch", "sync", "take", "task", "team", "test",
        "text", "that", "them", "then", "there", "these", "this", "time", "type", "undo",
        "user", "very", "view", "wait", "what", "when", "where", "which", "wide", "wider",
        "window", "with", "word", "work", "write", "your", "zoom"
    ]

    public static func defaultVocabularyFileURL() -> URL {
        ReadinessReporter.appSupportDir().appendingPathComponent("vocabulary.txt")
    }

    public static func loadFileVocabulary(from url: URL = defaultVocabularyFileURL()) -> [String] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parseVocabularyLines(raw)
    }

    public static func parseVocabularyLines(_ raw: String) -> [String] {
        raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    /// Merge built-in developer terms, user config terms, and optional vocabulary.txt entries.
    public static func effectiveVocabulary(
        userTerms: [String] = [],
        fileURL: URL? = defaultVocabularyFileURL(),
        includeBuiltIn: Bool = true
    ) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        func appendUnique(_ list: [String]) {
            for raw in list {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                let norm = normalizedKey(trimmed)
                guard !norm.isEmpty, seen.insert(norm).inserted else { continue }
                out.append(trimmed)
            }
        }
        // User terms take precedence over file terms and built-in defaults.
        appendUnique(userTerms)
        if let fileURL {
            appendUnique(loadFileVocabulary(from: fileURL))
        }
        if includeBuiltIn {
            appendUnique(builtInVocabulary)
        }
        return out
    }

    public static func apply(
        _ text: String,
        terms: [String],
        threshold: Double = defaultThreshold
    ) -> String {
        guard !text.isEmpty, !terms.isEmpty else { return text }
        let entries = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !entries.isEmpty else { return text }

        let keys: [(replacement: String, normalized: String)] = entries.flatMap { word -> [(String, String)] in
            var values = [(word, normalizedKey(word))]
            if word.contains("&") {
                values.append((word, normalizedKey(word.replacingOccurrences(of: "&", with: " and "))))
            }
            return values.filter { isSupportedASCII($0.1) }
        }
        guard !keys.isEmpty else { return text }

        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var result: [String] = []
        result.reserveCapacity(words.count)
        var index = 0

        while index < words.count {
            var best: (count: Int, replacement: String, score: Double)?
            for length in stride(from: min(3, words.count - index), through: 1, by: -1) {
                let slice = Array(words[index..<(index + length)])
                if slice.dropLast().contains(where: { !splitPunctuation($0).1.isEmpty }) { continue }
                let candidate = slice.map(normalizedKey).joined()
                guard isSupportedASCII(candidate), candidate.count <= 50 else { continue }

                let isProtectedSingle = (length == 1) && protectedCommonWords.contains(candidate)
                for (replacement, normalized) in keys {
                    if candidate == normalized {
                        if best == nil || 0.0 < best!.score {
                            best = (length, replacement, 0.0)
                        }
                        continue
                    }
                    // Short words (< 4 chars) and protected common English words require exact matches only.
                    if isProtectedSingle || candidate.count < 4 || normalized.count < 4 { continue }

                    let longest = max(candidate.count, normalized.count)
                    guard Double(abs(candidate.count - normalized.count)) <= max(2.0, Double(longest) * 0.25) else {
                        continue
                    }
                    let dist = levenshtein(candidate, normalized)
                    let rawRatio = Double(dist) / Double(longest)
                    // Require at least two-thirds character similarity before applying phonetic boost.
                    guard rawRatio <= 0.34 else { continue }

                    var score = rawRatio
                    if candidate.allSatisfy(\.isLetter),
                       normalized.allSatisfy(\.isLetter),
                       soundex(candidate) == soundex(normalized) {
                        score *= 0.3
                    }
                    if score < threshold, best == nil || score < best!.score {
                        best = (length, replacement, score)
                    }
                }
            }

            if let best {
                let first = words[index]
                let last = words[index + best.count - 1]
                let (leadPunct, _) = splitPunctuation(first)
                let (_, trailPunct) = splitPunctuation(last)
                let formatted = applyCasing(replacement: best.replacement, originalFirst: first)
                result.append(leadPunct + formatted + trailPunct)
                index += best.count
            } else {
                result.append(words[index])
                index += 1
            }
        }
        return result.joined(separator: " ")
    }

    public static func apply(
        _ text: String,
        config: GliderConfig,
        fileURL: URL? = defaultVocabularyFileURL(),
        threshold: Double = defaultThreshold
    ) -> String {
        let vocab = effectiveVocabulary(userTerms: config.customVocabulary, fileURL: fileURL)
        return apply(text, terms: vocab, threshold: threshold)
    }

    public static func normalizedKey(_ word: String) -> String {
        word.filter { $0.isLetter || $0.isNumber }.lowercased()
    }

    public static func levenshtein(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let bChars = Array(b)
        if a.isEmpty { return bChars.count }
        if bChars.isEmpty { return a.count }
        var previous = Array(0...bChars.count)
        for (i, left) in a.enumerated() {
            var row = [i + 1] + Array(repeating: 0, count: bChars.count)
            for (j, right) in bChars.enumerated() {
                row[j + 1] = min(previous[j + 1] + 1, row[j] + 1, previous[j] + (left == right ? 0 : 1))
            }
            previous = row
        }
        return previous[bChars.count]
    }

    public static func soundex(_ value: String) -> String {
        let lower = value.lowercased()
        func code(_ character: Character) -> Character {
            if "bfpv".contains(character) { return "1" }
            if "cgjkqsxz".contains(character) { return "2" }
            if "dt".contains(character) { return "3" }
            if character == "l" { return "4" }
            if "mn".contains(character) { return "5" }
            if character == "r" { return "6" }
            return "0"
        }
        guard let first = lower.first else { return "" }
        var out = String(first)
        var previous = code(first)
        for character in lower.dropFirst() {
            let next = code(character)
            if next != "0", next != previous { out.append(next) }
            previous = next
            if out.count == 4 { break }
        }
        return out.padding(toLength: 4, withPad: "0", startingAt: 0)
    }

    private static func isSupportedASCII(_ word: String) -> Bool {
        !word.isEmpty && word.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    private static func splitPunctuation(_ word: String) -> (String, String) {
        let prefix = word.prefix { !$0.isLetter && !$0.isNumber }
        let suffix = word.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed()
        return (String(prefix), String(suffix))
    }

    private static func applyCasing(replacement: String, originalFirst: String) -> String {
        let core = originalFirst.filter { $0.isLetter || $0.isNumber }
        // Preserve brand camelCase like macOS, iTerm, GitHub, ClickHouse verbatim.
        if replacement.dropFirst().contains(where: \.isUppercase) {
            return replacement
        }
        if core.count > 1 && core.allSatisfy(\.isUppercase) && replacement.allSatisfy({ $0.isLetter || $0.isWhitespace }) {
            return replacement.uppercased()
        }
        if core.first?.isUppercase == true, replacement.first?.isLowercase == true {
            return replacement.prefix(1).uppercased() + replacement.dropFirst()
        }
        return replacement
    }
}
