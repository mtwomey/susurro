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
        // 3. Spelled-out cardinals with a scale word (BEA-941 board repro):
        //    "one thousand two hundred and fifty" -> "1,250". Only runs that
        //    contain hundred/thousand/million and start with a number word, so
        //    "a hundred people" and "one of them" stay words.
        t = P.sub(t, "\\b(?:\(cardWord))(?:(?:\\s+and)?\\s+(?:\(cardWord)|hundred|thousand|million))+\\b", ci: true) { g in
            let words = g[0]!.lowercased().split(whereSeparator: { $0 == " " })
            guard words.contains(where: { ["hundred", "thousand", "million"].contains($0) }),
                  words.last != "and", let n = cardinalValue(words.map(String.init)) else { return nil }
            let f = NumberFormatter()
            f.numberStyle = .decimal; f.locale = Locale(identifier: "en_US")
            return f.string(from: NSNumber(value: n))
        }
        return t
    }

    static let onesValue: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    static let tensValue: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    /// One number word: a unit/teen, a tens word, or "tens-unit" ("forty-two").
    static var cardWord: String {
        let ones = onesValue.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        let tens = tensValue.keys.joined(separator: "|")
        return "(?:(?:\(tens))(?:-(?:\(P.digitWords)))?|\(ones))"
    }

    /// Value of a cardinal word list ("one thousand two hundred and fifty");
    /// nil when the words don't form one well-ordered number.
    static func cardinalValue(_ words: [String]) -> Int? {
        var total = 0, group = 0, lastScale = Int.max, sawWord = false
        for w in words where w != "and" {
            if w == "hundred" {
                guard group > 0, group < 10 else { return nil }
                group *= 100
            } else if w == "thousand" || w == "million" {
                let scale = w == "thousand" ? 1_000 : 1_000_000
                guard group > 0, scale < lastScale else { return nil }
                total += group * scale; group = 0; lastScale = scale
            } else {
                let parts = w.split(separator: "-").map(String.init)
                var v = 0
                if let t = tensValue[parts[0]] {
                    v = t
                    if parts.count == 2 { guard let u = onesValue[parts[1]], u < 10 else { return nil }; v += u }
                } else if let u = onesValue[parts[0]], parts.count == 1 { v = u } else { return nil }
                // A unit after a unit/tens in the same group ("five six") is not one number.
                if group % 100 != 0 && !(group % 100 >= 20 && group % 10 == 0 && v < 10) { return nil }
                group += v; sawWord = true
            }
        }
        return sawWord ? total + group : nil
    }
}
