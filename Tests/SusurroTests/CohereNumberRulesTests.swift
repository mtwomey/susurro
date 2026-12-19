import Testing
@testable import SusurroCore

@Suite struct CohereNumberRulesTests {
    @Test(arguments: [
        // Board repro (BEA-939): Cohere clean output -> Parakeet-like.
        ("I bought 23 apples for $15.50 at three thirty on May fifth, and, I think we should call five five five one two one two.",
         "I bought 23 apples for $15.50 at 3:30 on May 5th, and, I think we should call 5551212."),
        ("We should call five five five, one two one two.", "We should call 5551212."),
        ("Dial nine one one.", "Dial 911."),
        ("My PIN is four oh seven two.", "My PIN is 4072."),
        ("Zip code six oh six one one.", "Zip code 60611."),
        ("Meet me by ten oh five.", "Meet me by 10:05."),
        // Cohere spells the zero "o" (BEA-939 say clip).
        ("Meet me by ten o five. My PIN is four o seven two.", "Meet me by 10:05. My PIN is 4072."),
        ("Lunch is at twelve forty-five today.", "Lunch is at 12:45 today."),
        ("Around eleven fifteen we leave.", "Around 11:15 we leave."),
        ("Call me at nine forty five AM.", "Call me at 9:45 a.m."),
        ("The meeting is at three thirty PM on january twenty second.", "The meeting is at 3:30 p.m. on January 22nd."),
        ("Due on December first.", "Due on December 1st."),
        ("Rates rose three percent.", "Rates rose 3%."),
        // BEA-941 board repro (v03): spelled-out cardinal with a scale word.
        ("The invoice for one thousand two hundred and fifty is due on March third.",
         "The invoice for 1,250 is due on March 3rd."),
        ("We shipped three hundred units.", "We shipped 300 units."),
        ("It cost twelve thousand three hundred and fifty dollars.", "It cost 12,350 dollars."),
        ("About two million forty-two thousand people.", "About 2,042,000 people."),
    ])
    func rewritesTimesDatesAndDigitStrings(input: String, expected: String) {
        #expect(CohereNumberRules.apply(input) == expected)
    }

    @Test(arguments: [
        "I have one of the best ideas, and no one came.",
        "We may first need to check.",
        "Call me at nine.",
        "A hundred people came, and one of them stayed.",
        "Thousands of them, hundreds more.",
        "One of them left at two.",
        "A couple of people came at seven.",
        "Give me one or two minutes.",
        "She came second in March.",
        "I bought 23 apples for $15.50 at 3:30 on May 5th.",
        "We should call 5551212.",
        "At three thirty-year-olds were there.",
        "It costs five fifty.",
        "Two people, one dog.",
        "I'll be in Chicago from the fifth to the ninth of June.",
    ])
    func leavesOrdinarySpeechAndFormattedTextAlone(input: String) {
        #expect(CohereNumberRules.apply(input) == input)
    }
}
