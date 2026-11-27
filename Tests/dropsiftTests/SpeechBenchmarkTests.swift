import Testing
@testable import dropsift

@Test("ASR scoring counts substitutions, deletions and insertions")
func speechScoringUsesEditDistance() {
    let value = SpeechAccuracy.score(reference: "the red fox jumps", hypothesis: "the blue fox")
    #expect(value.wordEdits == 2)
    #expect(value.referenceWords == 4)
    #expect(value.wer == 0.5)
    #expect(SpeechAccuracy.distance(["a", "b"], ["a", "new", "b"]) == 1)
    #expect(SpeechAccuracy.distance([String](), ["a"]) == 1)
}

@Test("ASR scoring ignores capitalization/punctuation, preserves letters and digits")
func speechScoringNormalizationIsExplicit() {
    let value = SpeechAccuracy.score(reference: "Friday, CAFÉ 42!", hypothesis: "friday café 42")
    #expect(value.wer == 0)
    #expect(value.cer == 0)
    #expect(SpeechAccuracy.score(reference: "alpha", hypothesis: "").wer == 1)
    #expect(SpeechAccuracy.score(reference: "alpha", hypothesis: "alpha beta gamma").wer == 2)
}
