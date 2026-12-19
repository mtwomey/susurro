import Foundation

/// Cohere-only number formatting (BEA-939).
///
/// Cohere Transcribe already writes counts and money as digits ("23 apples",
/// "$15.50") but leaves clock times without AM/PM, dates and digit strings
/// spelled out ("at three thirty", "May fifth", "five five five one two one
/// two"). Runs after `ParakeetNumberRules` (AM/PM times, month + ordinal,
/// percent), and like those rules only rewrites spans with an unambiguous
/// clue, so "no one", "we may first", "at nine", "one of them" stay words.
public enum CohereNumberRules {
    typealias P = ParakeetNumberRules

    static let digitWord: [String: Character] = [
        "zero": "0", "oh": "0", "o": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
    ]
    static let digitAlt = "zero|one|two|three|four|five|six|seven|eight|nine"
    /// Words that introduce a clock time when no AM/PM follows.
    static let timeCue = "at|by|until|till|around|about|from|before|after|since"
    static let hourWords = "one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve"
    static var minute: String { "(?:o(?:h)?[- ](?:\(P.digitWords))|(?:\(P.tensWords))(?:[- ](?:\(P.digitWords)))?|\(teenWords))" }
    static let teenWords = "ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen"

    public static func apply(_ text: String) -> String {
        var t = P.apply(text)
        // 1. Time without AM/PM, only after a time cue: "at three thirty" ->
        //    "at 3:30", "by ten oh five" -> "by 10:05". "at nine" (no minutes)
        //    stays: it may be a count ("at nine of them").
        t = P.sub(t, "\\b(\(timeCue))\\s+(\(hourWords))\\s+(\(minute))(?![\\w'-])", ci: true) { g in
            let h = P.value(g[2]!)
            let mWords = g[3]!.lowercased()
            let m = mWords.hasPrefix("o") && !mWords.hasPrefix("one") ? P.value(String(mWords.drop(while: { $0 != " " && $0 != "-" }).dropFirst())) : P.value(mWords)
            guard (1...12).contains(h), (0...59).contains(m) else { return nil }
            return "\(g[1]!) \(h):\(String(format: "%02d", m))"
        }
        // 2. Digit strings: three or more single-digit words in a row (spaces,
        //    commas or hyphens between) -> "5551212", like Parakeet. A run must
        //    start with a digit word; "oh" counts only inside a run.
        let sep = "(?:,?\\s+|-)"
        t = P.sub(t, "\\b(?:\(digitAlt))(?:\(sep)(?:\(digitAlt)|oh|o)){2,}\\b", ci: true) { g in
            let words = g[0]!.lowercased().split(whereSeparator: { " ,-".contains($0) })
            let digits = words.compactMap { digitWord[String($0)] }
            guard digits.count == words.count else { return nil }
            return String(digits)
        }
        return t
    }
}
