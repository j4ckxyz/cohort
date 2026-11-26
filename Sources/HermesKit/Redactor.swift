import Foundation
import NaturalLanguage

/// "Hide Personal Info": masks what could identify you in a screenshot while keeping the
/// conversation readable. Names of people (found on-device with NaturalLanguage), email
/// addresses, phone numbers, postcodes, IP addresses, private hostnames, usernames in file paths
/// and anything that looks like a key or token become "•••".
public struct Redactor: Sendable {
    /// Extra words to mask wherever they appear (your server's hostnames, for example).
    public var terms: [String]
    /// Words that are never masked (your bots' names: NaturalLanguage can mistake them for people).
    public var keep: Set<String>

    public static let mask = "•••"

    public init(terms: [String] = [], keep: Set<String> = []) {
        self.terms = terms.filter { $0.count >= 3 }.sorted { $0.count > $1.count }
        self.keep = Set(keep.map { $0.lowercased() })
    }

    public func callAsFunction(_ text: String) -> String { redact(text) }

    public func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        for (re, replacement) in Self.patterns {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: replacement)
        }
        for term in terms {
            out = out.replacingOccurrences(of: term, with: Self.mask, options: [.caseInsensitive])
        }
        return maskPeople(in: out)
    }

    // MARK: Patterns

    private static let patterns: [(NSRegularExpression, String)] = [
        // Keys and tokens: sk-…, ghp_…, xox…, long hex or base64 runs.
        (#"\b(?:sk|pk|rk|ghp|gho|ghs|xox[abpr]|hf|tskey)[-_][A-Za-z0-9_\-]{8,}"#, mask),
        (#"\b[A-Fa-f0-9]{32,}\b"#, mask),
        (#"\b(?=[A-Za-z0-9+_\-]*\d)(?=[A-Za-z0-9+_\-]*[A-Za-z])[A-Za-z0-9+_\-]{40,}={0,2}"#, mask),
        // Email addresses.
        (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "\(mask)@\(mask)"),
        // Home folders: keep the shape of the path, drop the username.
        (#"/(?:home|Users)/[^/\s'"`)\]]+"#, "~"),
        // Tailnet and local hostnames.
        (#"\b[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.(?:ts\.net|local|lan|internal|home\.arpa)\b"#, mask),
        // IPv4 and IPv6 addresses.
        (#"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b"#, mask),
        (#"\b(?:[A-Fa-f0-9]{1,4}:){4,7}[A-Fa-f0-9]{1,4}\b"#, mask),
        // Phone numbers: +44 7700 900123, (415) 555-0100, 07700900123.
        (#"(?<![\w.])(?:\+\d{1,3}[\s\-]?)?(?:\(\d{2,5}\)[\s\-]?)?\d{2,5}[\s\-]?\d{3,4}[\s\-]?\d{3,4}(?!\w|\.\d)"#, mask),
        // UK postcodes (SW1A 1AA, M4 2AB).
        (#"\b[A-Z]{1,2}\d[A-Z\d]?\s?\d[A-Z]{2}\b"#, mask),
    ].compactMap { pattern, replacement in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, replacement) }
    }

    // MARK: People

    private func maskPeople(in text: String) -> String {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var ranges: [Range<String.Index>] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            let word = text[range]
            // Names look like names: "David", "Jane Doe". Not acronyms ("API") or lowercase words.
            if tag == .personalName, word.first?.isUppercase == true, word.contains(where: \.isLowercase),
               !keep.contains(word.lowercased()), !isMarkup(range, in: text) {
                ranges.append(range)
            }
            return true
        }
        guard !ranges.isEmpty else { return text }
        var out = text
        for range in ranges.reversed() { out.replaceSubrange(range, with: Self.mask) }
        return out
    }

    /// Don't touch link targets and code: `[label](url)` URLs and `inline code`.
    private func isMarkup(_ range: Range<String.Index>, in text: String) -> Bool {
        let before = text[text.startIndex..<range.lowerBound]
        return before.hasSuffix("](") || before.filter { $0 == "`" }.count % 2 == 1
    }
}
