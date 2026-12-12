// SpeakerAlignment.swift
// Clio
//
// Pairs a whisper.cpp transcript with a FluidAudio diarization result.
//
// Word-level assignment (the default when whisper.cpp provided token
// timestamps): every word gets the diarization speaker whose timeline
// overlaps it the most, and consecutive words with the same speaker are
// merged into one transcript segment. This splits a Whisper segment that
// spans a turn boundary at the actual speaker change instead of labelling
// the whole 10-30 s block with one speaker — the main source of
// "why is the interviewer's question attributed to the informant?" errors.
//
// Segment-level fallback (older transcripts, or decodes where token
// timestamps were unavailable): the segment goes to the speaker covering
// the largest fraction of its duration, but only when that overlap is
// substantial — a segment that merely brushes a neighbouring turn keeps its
// existing label rather than being guessed.
//
// O(n × m) over words/segments. For a 45-minute interview that is a few
// tens of thousands of comparisons — microseconds, and far more readable
// than maintaining a sorted interval index.

import Foundation

enum SpeakerAlignment {

    /// A fragment of one transcript segment attributed to one speaker.
    private struct Piece {
        let start: Double
        let end: Double
        let text: String
        let speaker: String
        let words: [TranscriptionWord]
    }

    /// Attaches diarization-derived speaker IDs to every transcript segment,
    /// splitting segments at speaker changes when word timings allow it.
    /// Returns a new, sequentially re-numbered array; the input is untouched.
    static func attachSpeakers(
        to transcript: [TranscriptionSegment],
        using diarization: [FluidDiarizationService.DiarizationSegment]
    ) -> [TranscriptionSegment] {
        guard !diarization.isEmpty else { return transcript }

        var output: [TranscriptionSegment] = []
        output.reserveCapacity(transcript.count)
        var nextID = 0

        for segment in transcript {
            for piece in pieces(for: segment, diarization: diarization) {
                output.append(TranscriptionSegment(
                    id: nextID,
                    start: piece.start,
                    end: piece.end,
                    text: piece.text,
                    speaker: piece.speaker,
                    confidence: segment.confidence,
                    words: piece.words,
                    lowConfidence: segment.lowConfidence))
                nextID += 1
            }
        }
        return mergeAdjacentSameSpeaker(output, maxGap: 0.2)
    }

    /// Joins consecutive pieces that ended up with the same speaker across the
    /// original segment boundary, so a fast answer onset ("Ja," + "så klart
    /// kan jeg ...") renders as one line instead of one-word fragments at the
    /// same timestamp.
    private static func mergeAdjacentSameSpeaker(
        _ segments: [TranscriptionSegment], maxGap: Double
    ) -> [TranscriptionSegment] {
        var merged: [TranscriptionSegment] = []
        for segment in segments {
            if let last = merged.last, last.speaker == segment.speaker,
               segment.start <= last.end + maxGap {
                let text = [last.text, segment.text]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                merged[merged.count - 1] = TranscriptionSegment(
                    id: last.id,
                    start: last.start,
                    end: max(last.end, segment.end),
                    text: text,
                    speaker: last.speaker,
                    confidence: max(last.confidence, segment.confidence),
                    words: last.words + segment.words,
                    lowConfidence: last.lowConfidence ?? segment.lowConfidence)
            } else {
                merged.append(segment)
            }
        }
        return merged.enumerated().map { index, segment in
            TranscriptionSegment(
                id: index, start: segment.start, end: segment.end,
                text: segment.text, speaker: segment.speaker,
                confidence: segment.confidence, words: segment.words,
                lowConfidence: segment.lowConfidence)
        }
    }

    // MARK: - Segmentation

    private static func pieces(
        for segment: TranscriptionSegment,
        diarization: [FluidDiarizationService.DiarizationSegment]
    ) -> [Piece] {
        if segment.words.count >= 2 {
            let wordPieces = splitByWord(segment: segment, diarization: diarization)
            if !wordPieces.isEmpty { return wordPieces }
        }
        return [segmentPiece(segment: segment, diarization: diarization)]
    }

    /// Word-level split. Words without any overlapping diarization region
    /// inherit the previous word's speaker (or the segment's existing label
    /// at the start), which keeps short pauses and backchannels from
    /// oscillating between clusters.
    private static func splitByWord(
        segment: TranscriptionSegment,
        diarization: [FluidDiarizationService.DiarizationSegment]
    ) -> [Piece] {
        var pieces: [Piece] = []
        var currentSpeaker: String?
        var currentWords: [TranscriptionWord] = []
        var lastKnownSpeaker = segment.speaker

        func flush() {
            guard let speaker = currentSpeaker, !currentWords.isEmpty else { return }
            let start = currentWords.first?.start ?? segment.start
            let end = currentWords.last?.end ?? segment.end
            let rawText = currentWords.map(\.word).joined(separator: " ")
            pieces.append(Piece(
                start: max(segment.start, min(start, segment.end)),
                end: max(start, min(end, segment.end)),
                text: sanitized(rawText),
                speaker: speaker,
                words: currentWords))
        }

        for word in segment.words {
            let speaker = dominantSpeaker(
                forSpanStart: word.start, spanEnd: word.end, in: diarization
            ) ?? nearestSpeaker(
                spanStart: word.start, spanEnd: word.end, in: diarization
            ) ?? lastKnownSpeaker

            if let currentSpeaker, speaker != currentSpeaker {
                flush()
                currentWords = []
            }
            currentSpeaker = speaker
            lastKnownSpeaker = speaker
            currentWords.append(word)
        }
        flush()

        // A single run that covers the whole segment is better represented by
        // the original segment text (which includes Whisper's own punctuation
        // decisions) than by re-joining BPE words.
        if pieces.count == 1, let only = pieces.first,
           only.start <= segment.start + 0.25, only.end >= segment.end - 0.25 {
            return [Piece(
                start: segment.start, end: segment.end, text: segment.text,
                speaker: only.speaker, words: segment.words)]
        }
        return pieces
    }

    /// Segment-level fallback: only relabel when the winning speaker covers a
    /// meaningful fraction of the segment. Otherwise keep the existing label.
    private static func segmentPiece(
        segment: TranscriptionSegment,
        diarization: [FluidDiarizationService.DiarizationSegment]
    ) -> Piece {
        var piece = Piece(
            start: segment.start, end: segment.end, text: segment.text,
            speaker: segment.speaker, words: segment.words)

        let duration = max(0.001, segment.end - segment.start)
        if let best = bestOverlap(
            spanStart: segment.start, spanEnd: segment.end, in: diarization),
           best.overlap / duration >= 0.2 {
            piece = Piece(
                start: segment.start, end: segment.end, text: segment.text,
                speaker: best.speaker, words: segment.words)
        }
        return piece
    }

    // MARK: - Interview role heuristic

    /// The transcript UI is much more useful with "Intervjuer"/"Informant"
    /// than "T1"/"T2". A research interview has an asymmetric question rate:
    /// the interviewer asks most of the questions, the informant answers.
    /// When that asymmetry is clear and both clusters are substantial, relabel
    /// them; otherwise keep neutral `SPEAKER_n` labels (the researcher can
    /// still swap manually in the player UI).
    ///
    /// This never runs for RØDE channel-separated recordings, whose labels come
    /// from the hardware assignment.
    static func assignInterviewRolesIfObvious(
        to segments: [TranscriptionSegment]
    ) -> [TranscriptionSegment] {
        let speakers = Set(segments.map { $0.speaker })
        guard speakers.count == 2 else { return segments }

        var stats: [String: ClusterStats] = [:]
        for segment in segments {
            var cluster = stats[segment.speaker, default: ClusterStats()]
            cluster.segments += 1
            cluster.seconds += max(0, segment.end - segment.start)
            if looksLikeQuestion(segment.text) {
                cluster.questions += 1
            }
            if startsWithAnswerOpener(segment.text) {
                cluster.answerOpeners += 1
            }
            stats[segment.speaker] = cluster
        }

        let minimumSegments = max(3, Int(Double(segments.count) * 0.1))
        let ranked = speakers
            .map { speaker -> (speaker: String, stats: ClusterStats, ratio: Double) in
                let cluster = stats[speaker] ?? ClusterStats()
                return (speaker, cluster, Double(cluster.questions) / Double(max(1, cluster.segments)))
            }
            .sorted { $0.ratio > $1.ratio }
        guard ranked.count == 2 else { return segments }

        let asker = ranked[0]
        let answerer = ranked[1]
        guard asker.stats.questions >= 2,
              asker.ratio >= 0.25,
              asker.ratio - answerer.ratio >= 0.15,
              asker.stats.segments >= minimumSegments,
              answerer.stats.segments >= minimumSegments else {
            return segments
        }

        // Corroborate with a second, independent dialogue cue: answers tend to
        // open with "ja/nei/mhm" and to run longer than the questions do.
        // Without corroboration a two-monologue recording can look
        // question-asymmetric for the wrong reasons.
        let askerAverage = asker.stats.seconds / Double(max(1, asker.stats.segments))
        let answererAverage = answerer.stats.seconds / Double(max(1, answerer.stats.segments))
        let corroborated = answerer.stats.answerOpeners > asker.stats.answerOpeners
            || answererAverage >= askerAverage * 1.2
        guard corroborated else { return segments }

        return segments.map { segment in
            var updated = segment
            updated.speaker = segment.speaker == asker.speaker ? "INTERVJUER" : "INFORMANT"
            return updated
        }
    }

    private struct ClusterStats {
        var segments = 0
        var questions = 0
        var answerOpeners = 0
        var seconds: Double = 0
    }

    private static let answerOpeners: Set<String> = [
        "ja", "nei", "jo", "mhm", "mm", "åja", "ok", "okay", "stemmer",
        "vel", "hmm", "eeh", "eh", "yes", "no", "yeah", "well", "right",
    ]

    private static func startsWithAnswerOpener(_ text: String) -> Bool {
        let tokens = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
        guard let first = tokens.first else { return false }
        return answerOpeners.contains(String(first).lowercased())
    }

    /// Turn-structure fallback for the case where acoustic diarization finds a
    /// single cluster even though the researcher asked for two speakers — e.g.
    /// one person voicing both roles, or two voices too similar for the
    /// speaker embeddings. Uses only the transcript's turn structure:
    ///
    /// - a segment that reads as a question is the interviewer;
    /// - the segment after a question is the informant;
    /// - a silence of at least `pauseThreshold` seconds flips the current
    ///   speaker (a new turn), otherwise the speaker continues.
    ///
    /// This is a suggestion, not a measurement: callers mark the transcript as
    /// `speakerSource = "text-fallback"` and the UI tells the researcher to
    /// verify it and offers a swap. It never invents more than one interviewer
    /// and one informant.
    static func interviewRolesFromTurnStructure(
        _ segments: [TranscriptionSegment],
        pauseThreshold: Double = 0.55
    ) -> [TranscriptionSegment] {
        guard !segments.isEmpty else { return segments }
        var output = segments
        var speaker = "INTERVJUER"
        var previousWasQuestion = false
        var previousEnd = segments[0].start

        for index in segments.indices {
            let segment = segments[index]
            let isQuestion = looksLikeQuestion(segment.text)
            let gap = segment.start - previousEnd

            if isQuestion {
                speaker = "INTERVJUER"
            } else if previousWasQuestion {
                speaker = "INFORMANT"
            } else if gap >= pauseThreshold {
                speaker = (speaker == "INTERVJUER") ? "INFORMANT" : "INTERVJUER"
            }

            output[index].speaker = speaker
            previousWasQuestion = isQuestion
            previousEnd = max(previousEnd, segment.end)
        }
        return output
    }

    /// Re-slices transcript lines at dialogue turn boundaries that the
    /// acoustic diarizer missed.
    ///
    /// Diarization works on multi-second chunks. When two people talk in quick
    /// succession — or overlap — a chunk can legitimately contain two turns,
    /// and labelling that whole line with one speaker is wrong no matter how
    /// precise the word timings are. The transcript itself carries the missing
    /// signal: a question followed by an answer opener ("Ja", "Nei", "No", …)
    /// is a turn change. This pass splits the line there and gives the answer
    /// to the other speaker. It also applies across adjacent segments.
    ///
    /// Only runs when the transcript has exactly two speakers, so it can never
    /// invent a third. Pieces without a detected turn change keep the original
    /// segment text verbatim.
    static func correctTurnBoundaries(
        _ segments: [TranscriptionSegment]
    ) -> [TranscriptionSegment] {
        let speakers = Set(segments.map { $0.speaker })
        guard speakers.count == 2 else { return segments }
        let ordered = speakers.sorted()
        let other: (String) -> String = { $0 == ordered[0] ? ordered[1] : ordered[0] }

        var output: [TranscriptionSegment] = []
        var nextID = 0
        var previous: TranscriptionSegment?

        for segment in segments {
            var pieces = splitByTurnCues(segment, other: other)

            if let previous, var first = pieces.first,
               previous.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?"),
               first.start - previous.end <= 2.0,
               startsWithAnswerOpener(first.text),
               first.speaker == previous.speaker {
                first.speaker = other(previous.speaker)
                pieces[0] = first
            }

            for piece in pieces {
                output.append(TranscriptionSegment(
                    id: nextID,
                    start: piece.start,
                    end: piece.end,
                    text: piece.text,
                    speaker: piece.speaker,
                    confidence: segment.confidence,
                    words: piece.words,
                    lowConfidence: segment.lowConfidence))
                nextID += 1
            }
            previous = output.last
        }
        return mergeAdjacentSameSpeaker(output, maxGap: 0.2)
    }

    private typealias TurnPiece = (
        speaker: String, start: Double, end: Double,
        text: String, words: [TranscriptionWord]
    )

    private static func splitByTurnCues(
        _ segment: TranscriptionSegment,
        other: (String) -> String
    ) -> [TurnPiece] {
        guard segment.words.count >= 2 else {
            return [(segment.speaker, segment.start, segment.end, segment.text, segment.words)]
        }

        var pieces: [TurnPiece] = []
        var words: [TranscriptionWord] = []
        var speaker = segment.speaker

        func flush() {
            guard !words.isEmpty else { return }
            let start = words.first?.start ?? segment.start
            let end = words.last?.end ?? segment.end
            let text = sanitized(words.map(\.word).joined(separator: " "))
            pieces.append((
                speaker: speaker,
                start: max(segment.start, min(start, segment.end)),
                end: max(start, min(end, segment.end)),
                text: text,
                words: words))
            words = []
        }

        for word in segment.words {
            if let previousWord = words.last {
                let gap = word.start - previousWord.end
                let previousAsked = previousWord.word.contains("?")
                let answerStarts = startsWithAnswerOpener(word.word)
                if previousAsked, answerStarts, gap <= 1.5 {
                    flush()
                    speaker = other(speaker)
                }
            }
            words.append(word)
        }
        flush()

        if pieces.count == 1, let only = pieces.first {
            return [(segment.speaker, segment.start, segment.end, segment.text, only.words)]
        }
        return pieces
    }

    /// True when the transcript has enough dialogue structure to infer turns
    /// without acoustics: at least two question segments and at least four
    /// segments overall. Used to decide whether the one-voice/degenerate
    /// fallback is safe to apply.
    static func canInferTurnsFromText(_ segments: [TranscriptionSegment]) -> Bool {
        guard segments.count >= 4 else { return false }
        return segments.filter { looksLikeQuestion($0.text) }.count >= 2
    }

    private static func looksLikeQuestion(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("?") { return true }
        let firstWord = trimmed
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
            .first.map(String.init)?.lowercased() ?? ""
        return questionStarters.contains(firstWord)
    }

    private static let questionStarters: Set<String> = [
        // Norwegian
        "hva", "hvordan", "hvorfor", "hvor", "hvem", "hvilken", "hvilke", "hvilket",
        "når", "kan", "kunne", "har", "hadde", "er", "var", "vil", "skal", "synes",
        "opplever", "tenker", "føler", "mener",
        // English (mixed-language interviews)
        "what", "how", "why", "where", "who", "when", "do", "did", "does",
        "can", "could", "would", "is", "are", "was", "were",
    ]

    // MARK: - Overlap helpers

    /// Speaker whose diarization segment overlaps `[spanStart, spanEnd]` the
    /// most. Returns nil when nothing overlaps.
    static func dominantSpeaker(
        forSpanStart start: Double, spanEnd end: Double,
        in diarization: [FluidDiarizationService.DiarizationSegment]
    ) -> String? {
        bestOverlap(spanStart: start, spanEnd: end, in: diarization)?.speaker
    }

    /// Back-compat with the previous public API name.
    static func dominantSpeaker(
        forSegmentStart start: Double, segmentEnd end: Double,
        in diarization: [FluidDiarizationService.DiarizationSegment]
    ) -> String? {
        dominantSpeaker(forSpanStart: start, spanEnd: end, in: diarization)
    }

    private static func bestOverlap(
        spanStart: Double, spanEnd: Double,
        in diarization: [FluidDiarizationService.DiarizationSegment]
    ) -> (speaker: String, overlap: Double)? {
        var bestOverlap: Double = 0
        var bestSpeaker: String?
        for ds in diarization {
            let overlap = min(spanEnd, ds.endSeconds) - max(spanStart, ds.startSeconds)
            if overlap > bestOverlap {
                bestOverlap = overlap
                bestSpeaker = ds.speakerId
            }
        }
        guard let bestSpeaker, bestOverlap > 0 else { return nil }
        return (bestSpeaker, bestOverlap)
    }

    /// For a word that falls just outside every diarization turn (a short gap
    /// between turns, common at a fast answer onset), pick the nearest turn
    /// instead of inheriting the previous speaker. Ties prefer a turn that
    /// starts at or after the word, which is the new speaker rather than the
    /// tail of the previous one.
    private static func nearestSpeaker(
        spanStart: Double, spanEnd: Double,
        in diarization: [FluidDiarizationService.DiarizationSegment],
        maxDistance: Double = 0.4
    ) -> String? {
        var best: (speaker: String, distance: Double, startsAfter: Bool)?
        for ds in diarization {
            let distance: Double
            if spanEnd <= ds.startSeconds {
                distance = ds.startSeconds - spanEnd
            } else if spanStart >= ds.endSeconds {
                distance = spanStart - ds.endSeconds
            } else {
                continue
            }
            guard distance <= maxDistance else { continue }
            let startsAfter = ds.startSeconds >= spanStart
            if let current = best {
                if distance < current.distance - 0.05 {
                    best = (ds.speakerId, distance, startsAfter)
                } else if abs(distance - current.distance) <= 0.05, startsAfter, !current.startsAfter {
                    best = (ds.speakerId, distance, startsAfter)
                }
            } else {
                best = (ds.speakerId, distance, startsAfter)
            }
        }
        return best?.speaker
    }

    /// Keeps the transcript free of NB-Whisper's literal "no captions"
    /// training artefacts, matching `WhisperCppEngine.sanitize`.
    private static func sanitized(_ raw: String) -> String {
        var text = raw
        for marker in NativeTranscriptionEngine.knownHallucinationMarkers {
            text = text.replacingOccurrences(
                of: marker, with: "", options: [.caseInsensitive])
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return NativeTranscriptionEngine.unclearAudioPlaceholder }
        guard trimmed.contains(where: { $0.isLetter }) else {
            return NativeTranscriptionEngine.unclearAudioPlaceholder
        }
        return trimmed
    }
}
