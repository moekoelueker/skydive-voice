import Foundation

/// FluidAudio 0.15.6 finds a word in the Misaki lexicon only as written, and the
/// lexicon lists base forms. Plurals, possessives, past tenses and -ing forms would
/// otherwise fall through to the BART letter-to-sound model, which misreads some of
/// them ("that's" as θˈæts). Misaki's own US suffix rules (hexgrad/misaki, en.py,
/// Apache-2.0) rebuild those forms from the base form's lexicon phonemes, and the
/// results are handed to FluidAudio's public custom lexicon. No vendor code changes.
struct Inflections {
    /// Lower-cased word to its lexicon phonemes.
    private let base: [String: String]
    private let limit: Int
    /// Everything handed to FluidAudio so far in this session.
    private(set) var entries: [String: String] = [:]

    init(base: [String: String], limit: Int = 4_096) {
        self.base = base
        self.limit = max(1, limit)
    }

    /// The whole override map when `text` adds a word, else nil. Setting the map
    /// rebuilds FluidAudio's phonemizer, so unchanged text must not touch it.
    mutating func update(for text: String) -> [String: String]? {
        let found = Self.overrides(for: text, base: base)
        let fresh = found.filter { entries[$0.key] != $0.value }
        guard !fresh.isEmpty else { return nil }
        if entries.count + fresh.count > limit { entries = found } else { entries.merge(fresh) { $1 } }
        return entries
    }

    static func overrides(for text: String, base: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        let words = text.split { !($0.isLetter || $0 == "'" || $0 == "\u{2019}") }
        for raw in words {
            let word = key(String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "'\u{2019}")))
            if let phonemes = phonemes(for: word, base: base) { result[word] = phonemes }
        }
        return result
    }

    static func key(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
    }

    /// Phonemes for an inflected word whose base form is known. Nil for a word the
    /// lexicon already has or one no rule explains.
    static func phonemes(for word: String, base: [String: String]) -> String? {
        let word = key(word)
        guard !word.isEmpty, word.allSatisfy({ $0.isLetter || $0 == "'" }), base[word] == nil else { return nil }
        return withS(word, base) ?? withEd(word, base) ?? withIng(word, base)
    }

    /// Vowels plus ɹ. A following t becomes the flap ɾ in US English.
    private static let flapping: Set<Character> = Set("AIOWYiuæɑəɛɪɹʊʌ")

    private static func stem(_ word: String, dropping count: Int, adding suffix: String = "",
                             _ base: [String: String]) -> String? {
        base[String(word.dropLast(count)) + suffix]
    }

    // -s: plurals, third person and possessives.
    private static func withS(_ word: String, _ base: [String: String]) -> String? {
        guard word.count >= 3, word.hasSuffix("s") else { return nil }
        var found: String?
        if !word.hasSuffix("ss") { found = stem(word, dropping: 1, base) }
        if found == nil, word.hasSuffix("'s") || (word.count > 4 && word.hasSuffix("es") && !word.hasSuffix("ies")) {
            found = stem(word, dropping: 2, base)
        }
        if found == nil, word.count > 4, word.hasSuffix("ies") { found = stem(word, dropping: 3, adding: "y", base) }
        guard let found, let last = found.last else { return nil }
        if "ptkfθ".contains(last) { return found + "s" }
        if "szʃʒʧʤ".contains(last) { return found + "ᵻz" }
        return found + "z"
    }

    // -ed: past tense and participles.
    private static func withEd(_ word: String, _ base: [String: String]) -> String? {
        guard word.count >= 4, word.hasSuffix("d") else { return nil }
        var found: String?
        if !word.hasSuffix("dd") { found = stem(word, dropping: 1, base) }
        if found == nil, word.count > 4, word.hasSuffix("ed"), !word.hasSuffix("eed") { found = stem(word, dropping: 2, base) }
        // A doubled final consonant (stopped, planned), the same pattern Misaki uses for -ing.
        if found == nil, word.count > 5, word.hasSuffix("ed"), doubled(word.dropLast(2)) { found = stem(word, dropping: 3, base) }
        // -ied from -y (tried, verified).
        if found == nil, word.count > 4, word.hasSuffix("ied") { found = stem(word, dropping: 3, adding: "y", base) }
        guard let found, let last = found.last else { return nil }
        if "pkfθʃsʧ".contains(last) { return found + "t" }
        if last == "d" { return found + "ᵻd" }
        if last != "t" { return found + "d" }
        if found.count < 2 { return found + "ɪd" }
        if flapping.contains(found[found.index(found.endIndex, offsetBy: -2)]) { return String(found.dropLast()) + "ɾᵻd" }
        return found + "ᵻd"
    }

    // -ing: progressive forms.
    private static func withIng(_ word: String, _ base: [String: String]) -> String? {
        guard word.count >= 5, word.hasSuffix("ing") else { return nil }
        var found: String?
        // A single vowel and a single consonant before -ing means a silent e (hoping, rating,
        // biting); the short vowel would have doubled the consonant (hopping). Try hope before
        // hop then (Neon audio 5).
        if silentE(word.dropLast(3)) { found = stem(word, dropping: 3, adding: "e", base) }
        if found == nil, word.count > 5 { found = stem(word, dropping: 3, base) }
        if found == nil { found = stem(word, dropping: 3, adding: "e", base) }
        if found == nil, word.count > 5, doubled(word.dropLast(3)) || word.hasSuffix("cking") {
            found = stem(word, dropping: 4, base)
        }
        guard let found else { return nil }
        if found.count > 1, found.last == "t", flapping.contains(found[found.index(found.endIndex, offsetBy: -2)]) {
            return String(found.dropLast()) + "ɾɪŋ"
        }
        return found + "ɪŋ"
    }

    private static func silentE(_ stem: Substring) -> Bool {
        let letters = Array(stem)
        guard letters.count >= 3 else { return false }
        let vowels = "aeiou"
        let last = letters[letters.count - 1], middle = letters[letters.count - 2], before = letters[letters.count - 3]
        return !vowels.contains(last) && !"wxy".contains(last) && vowels.contains(middle) && !vowels.contains(before)
    }
    private static func doubled(_ stem: Substring) -> Bool {
        guard stem.count >= 2, let last = stem.last, "bcdgklmnprstvxz".contains(last) else { return false }
        return stem[stem.index(stem.endIndex, offsetBy: -2)] == last
    }

    /// The lower-cased map of FluidAudio's us_lexicon_cache.json with each word's
    /// phoneme tokens joined. Empty when the file is missing or unreadable.
    static func baseForms(from url: URL) -> [String: String] {
        struct Lexicon: Decodable { let lower: [String: [String]] }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let lexicon = try? JSONDecoder().decode(Lexicon.self, from: data) else { return [:] }
        return lexicon.lower.compactMapValues { $0.isEmpty ? nil : $0.joined() }
    }
}
