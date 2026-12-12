import Foundation

/// Compound words written with a capital starting each of their words, such as the class names
/// "CorpusGraph" and "MuseApplication", split into those words for every voice: "Corpus Graph",
/// "Muse Application". Said as one word, a voice guesses at it from its spelling.
///
/// A word is split where another word in it starts: at a capital after a lowercase letter
/// ("CorpusGraph"), and at a capital before a lowercase letter after a capital or a digit, so an
/// acronym stays whole ("URLSession" is "URL Session", "Base64Encoder" "Base64 Encoder"). An "s"
/// that ends the word makes the capitals before it plural, not a word of its own: "APIs" stays,
/// and "MyAPIs" is "My APIs".
///
/// By default only a word that starts with a capital is split. Kokoro also splits lower camel
/// case when its dictionary lacks the word. Words in capitals ("NASA") and ordinary words stay
/// whole. So does a word that would leave a letter by itself, which is more likely an
/// abbreviation than words: "PhD", "GHz", "OAuth",
/// "LaTeX". So does the plural of a short one: a letter and the "s" that ends the word, after
/// pieces of two letters at most, as in "PhDs" and "NaNs", but not "SaveAs". A word with a letter
/// or digit outside ASCII stays as it is too.
///
/// Pronunciations also match the pieces of compounds that start with a capital. A pronunciation
/// for the whole compound takes precedence.
enum CompoundWords {
    /// A compound in the original text and the same word with spaces between its parts.
    struct Split {
        let range: Range<String.Index>
        let text: String
    }

    private static var wordPattern: Regex<Substring> { #/[\p{L}\p{N}]+/# }

    /// Every capitalized compound that would split, in order of appearance.
    static func splits(in text: String) -> [Split] {
        text.matches(of: wordPattern).compactMap { match in
            guard let parts = parts(in: match.output, includingLowercaseWordsWhere: { _ in false }) else { return nil }
            return Split(range: match.range, text: parts.joined(separator: " "))
        }
    }

    /// `text` with its compound words split into their words, a space between.
    static func split(
        _ text: String,
        includingLowercaseWordsWhere include: (Substring) -> Bool = { _ in false }
    ) -> String {
        text.replacing(wordPattern) { match in
            parts(in: match.output, includingLowercaseWordsWhere: include)?.joined(separator: " ") ?? String(match.output)
        }
    }

    private static func parts(
        in word: Substring, includingLowercaseWordsWhere include: (Substring) -> Bool
    ) -> [String]? {
        guard word.allSatisfy(\.isASCII), word.contains(where: \.isUppercase), let first = word.first,
              first.isUppercase || (first.isLowercase && include(word)) else { return nil }
        let parts = words(in: word)
        return parts.count > 1 ? parts : nil
    }

    /// The words `word` is made of: just itself, unless it is a compound.
    private static func words(in word: Substring) -> [String] {
        let letters = Array(word)
        var words: [String] = []
        var start = 0
        for index in letters.indices.dropFirst() where startsWord(at: index, in: letters) {
            words.append(String(letters[start..<index]))
            start = index
        }
        words.append(String(letters[start...]))
        guard words.count > 1 else { return words }
        let last = words[words.count - 1]
        let isShortPlural = last.count == 2 && last.hasSuffix("s") && words.dropLast().allSatisfy { $0.count <= 2 }
        guard !words.contains(where: { $0.count == 1 }), !isShortPlural else {
            return [String(word)]
        }
        return words
    }

    /// Whether another word starts at `index`, after the start of `letters`.
    private static func startsWord(at index: Int, in letters: [Character]) -> Bool {
        guard letters[index].isUppercase else { return false }
        if letters[index - 1].isLowercase { return true }
        // After a capital or a digit, a capital starts a word only with a lowercase letter after
        // it, and an "s" that ends the word makes the capitals before it plural.
        let next = index + 1
        guard next < letters.endIndex, letters[next].isLowercase else { return false }
        return !(letters[next] == "s" && next == letters.endIndex - 1)
    }
}
