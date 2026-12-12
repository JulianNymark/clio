import XCTest

@testable import Clio

final class SpeakerAlignmentTests: XCTestCase {

    private typealias Diar = FluidDiarizationService.DiarizationSegment

    private func word(_ text: String, _ start: Double, _ end: Double) -> TranscriptionWord {
        TranscriptionWord(word: text, start: start, end: end, confidence: 1.0)
    }

    private func segment(
        _ words: [TranscriptionWord], start: Double, end: Double,
        text: String = "segment", speaker: String = "SPEAKER_0"
    ) -> TranscriptionSegment {
        TranscriptionSegment(
            id: 0, start: start, end: end, text: text, speaker: speaker,
            confidence: 0.9, words: words, lowConfidence: nil)
    }

    func testWordLevelSplitsAtSpeakerChange() {
        let seg = segment(
            [
                word("Hei", 0.2, 0.4), word("der,", 0.4, 0.7),
                word("Jeg", 3.1, 3.3), word("er", 3.3, 3.5), word("informant.", 3.5, 3.9),
            ],
            start: 0.2, end: 3.9,
            text: "Hei der, jeg er informant.")
        let diarization = [
            Diar(speakerId: "SPEAKER_0", startSeconds: 0, endSeconds: 3),
            Diar(speakerId: "SPEAKER_1", startSeconds: 3, endSeconds: 4),
        ]

        let result = SpeakerAlignment.attachSpeakers(to: [seg], using: diarization)

        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].speaker, "SPEAKER_0")
        XCTAssertEqual(result[0].text, "Hei der,")
        XCTAssertEqual(result[0].start, 0.2, accuracy: 0.001)
        XCTAssertEqual(result[1].speaker, "SPEAKER_1")
        XCTAssertEqual(result[1].text, "Jeg er informant.")
        XCTAssertEqual(result.map(\.id), [0, 1])
    }

    func testWordsWithoutOverlapInheritPreviousSpeaker() {
        let seg = segment(
            [
                word("Før", 0.1, 0.3), word("pause", 0.3, 0.6),
                word("etter", 3.0, 3.2), word("pause", 3.2, 3.4),
            ],
            start: 0.1, end: 3.4, text: "Før pause etter pause")
        // Only the first span has diarization; the rest is a pause.
        let diarization = [
            Diar(speakerId: "SPEAKER_1", startSeconds: 0, endSeconds: 1),
        ]

        let result = SpeakerAlignment.attachSpeakers(to: [seg], using: diarization)

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].speaker, "SPEAKER_1")
        XCTAssertEqual(result[0].text, "Før pause etter pause")
    }

    func testSegmentFallbackIgnoresBarelyOverlappingSpeaker() {
        let seg = segment([], start: 10, end: 20, text: "lang setning", speaker: "SPEAKER_0")
        // 1 s of overlap out of 10 s = 10 %, below the 20 % confidence floor.
        let diarization = [
            Diar(speakerId: "SPEAKER_1", startSeconds: 10.5, endSeconds: 11.5),
        ]

        let result = SpeakerAlignment.attachSpeakers(to: [seg], using: diarization)

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].speaker, "SPEAKER_0")
    }

    func testSegmentFallbackAssignsDominantSpeaker() {
        let seg = segment([], start: 30, end: 40, text: "spørsmål", speaker: "SPEAKER_0")
        let diarization = [
            Diar(speakerId: "SPEAKER_2", startSeconds: 30, endSeconds: 37),
        ]

        let result = SpeakerAlignment.attachSpeakers(to: [seg], using: diarization)

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].speaker, "SPEAKER_2")
    }

    func testWordAtTurnGapFollowsNextSpeaker() {
        let seg = TranscriptionSegment(
            id: 0, start: 34.5, end: 35.0,
            text: "Ja, så klart",
            speaker: "SPEAKER_0", confidence: 1.0,
            words: [word("Ja,", 34.5, 34.6), word("så", 34.6, 34.7), word("klart", 34.7, 34.8)],
            lowConfidence: nil)
        let diarization = [
            Diar(speakerId: "SPEAKER_0", startSeconds: 0, endSeconds: 34.4),
            Diar(speakerId: "SPEAKER_1", startSeconds: 34.5, endSeconds: 40),
        ]

        let result = SpeakerAlignment.attachSpeakers(to: [seg], using: diarization)

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].speaker, "SPEAKER_1")
        XCTAssertEqual(result[0].text, "Ja, så klart")
    }

    func testSameSpeakerPiecesMergeAcrossOriginalSegments() {
        let first = TranscriptionSegment(
            id: 0, start: 0.0, end: 1.0, text: "Ja,",
            speaker: "SPEAKER_1", confidence: 1.0,
            words: [word("Ja,", 0.0, 1.0)], lowConfidence: nil)
        let second = TranscriptionSegment(
            id: 1, start: 1.1, end: 2.0, text: "jeg snakker inn i en kopp.",
            speaker: "SPEAKER_1", confidence: 1.0,
            words: [word("jeg", 1.1, 1.3), word("snakker", 1.3, 1.6)],
            lowConfidence: nil)
        let diarization = [
            Diar(speakerId: "SPEAKER_1", startSeconds: 0, endSeconds: 3),
        ]

        let result = SpeakerAlignment.attachSpeakers(to: [first, second], using: diarization)

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].text, "Ja, jeg snakker inn i en kopp.")
        XCTAssertEqual(result[0].speaker, "SPEAKER_1")
    }

    func testEmptyDiarizationLeavesTranscriptUntouched() {
        let seg = segment([], start: 0, end: 5, text: "uendret")
        let result = SpeakerAlignment.attachSpeakers(to: [seg], using: [])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].text, "uendret")
        XCTAssertEqual(result[0].speaker, "SPEAKER_0")
    }

    func testWordSplitRenumbersAndKeepsLowConfidence() {
        var seg = segment(
            [word("a", 0, 1), word("b", 1, 2), word("c", 3, 4)],
            start: 0, end: 4)
        seg.lowConfidence = true
        let diarization = [
            Diar(speakerId: "SPEAKER_0", startSeconds: 0, endSeconds: 2.5),
            Diar(speakerId: "SPEAKER_1", startSeconds: 2.5, endSeconds: 4),
        ]

        let result = SpeakerAlignment.attachSpeakers(to: [seg], using: diarization)

        XCTAssertEqual(result.map(\.id), [0, 1])
        XCTAssertTrue(result.allSatisfy { $0.lowConfidence == true })
    }

    // MARK: - Interview role heuristic

    private func roleSegment(_ text: String, _ speaker: String, _ index: Int) -> TranscriptionSegment {
        TranscriptionSegment(
            id: index, start: Double(index), end: Double(index) + 0.9,
            text: text, speaker: speaker, confidence: 1.0, words: [], lowConfidence: nil)
    }

    func testObviousQuestionAsymmetryLabelsInterviewRoles() {
        let segments = [
            roleSegment("Hvordan har du det?", "SPEAKER_0", 0),
            roleSegment("Ja, jeg har det bra.", "SPEAKER_1", 1),
            roleSegment("Hva jobber du med?", "SPEAKER_0", 2),
            roleSegment("Ja, jeg er lærer.", "SPEAKER_1", 3),
            roleSegment("Når begynte du?", "SPEAKER_0", 4),
            roleSegment("Ja, i 2019.", "SPEAKER_1", 5),
            roleSegment("Det var alt.", "SPEAKER_0", 6),
            roleSegment("Ja, takk.", "SPEAKER_1", 7),
            roleSegment("Takk for praten.", "SPEAKER_1", 8),
        ]

        let result = SpeakerAlignment.assignInterviewRolesIfObvious(to: segments)

        XCTAssertEqual(result[0].speaker, "INTERVJUER")
        XCTAssertEqual(result[1].speaker, "INFORMANT")
        XCTAssertEqual(result[4].speaker, "INTERVJUER")
    }

    func testBalancedQuestionRateLeavesNeutralLabels() {
        let segments = [
            roleSegment("Hva tenker du?", "SPEAKER_0", 0),
            roleSegment("Hva mener du?", "SPEAKER_1", 1),
            roleSegment("Jeg vet ikke.", "SPEAKER_0", 2),
            roleSegment("Jeg vet ikke.", "SPEAKER_1", 3),
            roleSegment("Ok.", "SPEAKER_0", 4),
            roleSegment("Ok.", "SPEAKER_1", 5),
        ]

        let result = SpeakerAlignment.assignInterviewRolesIfObvious(to: segments)

        XCTAssertEqual(Set(result.map { $0.speaker }), ["SPEAKER_0", "SPEAKER_1"])
    }

    func testSingleSpeakerIsNeverRoleLabelled() {
        let segments = (0..<5).map { roleSegment("Hva skjer?", "SPEAKER_0", $0) }
        let result = SpeakerAlignment.assignInterviewRolesIfObvious(to: segments)
        XCTAssertEqual(Set(result.map { $0.speaker }), ["SPEAKER_0"])
    }

    // MARK: - One-voice turn-structure fallback

    private func timedSegment(
        _ text: String, _ start: Double, _ end: Double, _ index: Int
    ) -> TranscriptionSegment {
        TranscriptionSegment(
            id: index, start: start, end: end, text: text, speaker: "SPEAKER_0",
            confidence: 1.0, words: [], lowConfidence: nil)
    }

    func testTurnFallbackAlternatesOnQuestionsAndPauses() {
        let segments = [
            timedSegment("Hallo, du bor i en kopp?", 0.0, 1.0, 0),
            timedSegment("Ja, jeg snakker inn i en kopp.", 1.8, 2.8, 1),
            timedSegment("Kan du gjøre det en gang til?", 3.4, 4.4, 2),
            timedSegment("Ja, så klart kan jeg det.", 5.6, 6.6, 3),
            timedSegment("Det endrer sikkert på lyden.", 6.9, 7.9, 4),
            timedSegment("Ja, jeg håper jo det.", 8.8, 9.8, 5),
        ]

        let result = SpeakerAlignment.interviewRolesFromTurnStructure(segments)

        XCTAssertEqual(
            result.map { $0.speaker },
            ["INTERVJUER", "INFORMANT", "INTERVJUER", "INFORMANT", "INFORMANT", "INTERVJUER"])
    }

    func testTurnBoundaryCorrectionSplitsQuestionAnswerWithinLine() {
        let words = [
            word("Is", 0.0, 0.2), word("it", 0.2, 0.3), word("true", 0.3, 0.5),
            word("that", 0.5, 0.6), word("tea", 0.6, 0.8), word("is", 0.8, 0.9),
            word("required?", 0.9, 1.2),
            word("No,", 1.3, 1.5), word("you", 1.5, 1.6), word("should", 1.6, 1.8),
            word("count.", 1.8, 2.0),
        ]
        let seg = TranscriptionSegment(
            id: 0, start: 0, end: 2.0,
            text: "Is it true that tea is required? No, you should count.",
            speaker: "SPEAKER_0", confidence: 1.0, words: words, lowConfidence: nil)

        let result = SpeakerAlignment.correctTurnBoundaries([seg])

        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].speaker, "SPEAKER_0")
        XCTAssertTrue(result[0].text.hasSuffix("required?"))
        XCTAssertEqual(result[1].speaker, "SPEAKER_1")
        XCTAssertTrue(result[1].text.hasPrefix("No,"))
        XCTAssertEqual(result.map(\.id), [0, 1])
    }

    func testTurnBoundaryCorrectionFlipsAnswerSegmentAfterQuestion() {
        let question = timedSegment("Skal vi lage te?", 0.0, 1.5, 0)
        let answer = timedSegment("Ja, det skal vi.", 1.7, 3.0, 1)
        // Acoustic diarization labelled both as the same speaker.
        let sameSpeaker = [question, answer].map { segment -> TranscriptionSegment in
            var copy = segment
            copy.speaker = "SPEAKER_0"
            return copy
        }

        let result = SpeakerAlignment.correctTurnBoundaries(sameSpeaker)

        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].speaker, "SPEAKER_0")
        XCTAssertEqual(result[1].speaker, "SPEAKER_1")
    }

    func testTurnBoundaryCorrectionLeavesThreeSpeakersAlone() {
        let segments = [
            timedSegment("Hva skjer?", 0.0, 1.0, 0),
            timedSegment("Ja, dette.", 1.1, 2.0, 1),
            timedSegment("Mhm.", 2.1, 3.0, 2),
        ]
        let result = SpeakerAlignment.correctTurnBoundaries(segments)
        XCTAssertEqual(result.map { $0.speaker }, ["SPEAKER_0", "SPEAKER_1", "SPEAKER_2"])
    }

    func testCanInferTurnsRequiresDialogueStructure() {
        let dialogue = [
            timedSegment("Skal vi lage te?", 0.0, 1.0, 0),
            timedSegment("Ja, gjerne.", 2.0, 3.0, 1),
            timedSegment("Har du vann?", 4.0, 5.0, 2),
            timedSegment("Ja, det har jeg.", 6.0, 7.0, 3),
        ]
        XCTAssertTrue(SpeakerAlignment.canInferTurnsFromText(dialogue))

        let monologue = [
            timedSegment("Jeg setter på vann.", 0.0, 2.0, 0),
            timedSegment("Så venter jeg litt.", 2.0, 4.0, 1),
            timedSegment("Så heller jeg i koppen.", 4.0, 6.0, 2),
            timedSegment("Sånn, ferdig.", 6.0, 7.0, 3),
        ]
        XCTAssertFalse(SpeakerAlignment.canInferTurnsFromText(monologue))
    }
}
