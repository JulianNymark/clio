import Foundation

/// "Transkripsjonsnøyaktighet" (transcription accuracy) — a real,
/// honestly-wired speed/accuracy trade-off setting.
///
/// A near-identical control existed before this session under the name
/// `numBeams`, mapped to the old Python `no-transcribe` pipeline's real
/// `num_beams` (beam search width) parameter. It was removed when Clio
/// briefly ran on WhisperKit, whose `TranscribeTask.decodeWithFallback`
/// hardcodes `GreedyTokenSampler` unconditionally — there was no
/// beam-search code path to map the setting to at all. Clio has since
/// switched its transcription engine to whisper.cpp (see
/// `WhisperCppEngine`, matching how VG's "Jojo" app does on-device
/// NB-Whisper transcription), which has a complete, real beam-search
/// implementation — so this setting is restored mapped to the SAME real
/// parameter the original Python pipeline used
/// (`whisper_full_params.beam_search.beam_size`), not a WhisperKit
/// workaround.
///
///   - `beamSize` (`whisper_full_params.beam_search.beam_size`): real beam
///     search width. `nil` = greedy (fastest, single best-token path at
///     each step). NB-Whisper's own model card recommends `5` for best
///     accuracy — used here as the `balanced` (today's default) level.
///
/// The two highest levels used to additionally re-decode *every* segment of
/// the result (`proactiveConsensusRepair`), even ones that already looked
/// fine. That was a real trap: six extra decodes per segment (two sub-clip
/// framings × three temperatures) on a full-length interview is hours of
/// work with no progress reporting, and the retry decodes at temperature
/// 0.4/0.8 were also the only place in the pipeline where beam search ran
/// with a non-zero temperature. Combined with a beam width of 8 it is the
/// most plausible cause of the reported "highest accuracy produces no
/// output" behaviour. The levels now differ in beam width only; suspect
/// segments are still repaired at every level, but good segments are never
/// re-litigated.
///
/// Uses a new `@AppStorage` key (`transcription.accuracyLevel`) rather
/// than reusing the old `transcription.numBeams` key — the old key's
/// semantics (a raw `num_beams` integer, 1-4) don't cleanly map onto this
/// enum's five levels, and silently reinterpreting a user's old persisted
/// value under a new parameter shape would be a correctness trap.
enum TranscriptionAccuracyLevel: Int, CaseIterable, Identifiable, Codable {
    case fastest = 0
    case fast = 1
    case balanced = 2
    case accurate = 3
    case mostAccurate = 4

    var id: Int { rawValue }

    static let `default`: TranscriptionAccuracyLevel = .balanced

    /// Norwegian display name shown in the settings picker.
    var displayName: String {
        switch self {
        case .fastest:      return "Raskest – mer manuell retting"
        case .fast:         return "Rask – anbefalt"
        case .balanced:     return "Middels – god balanse"
        case .accurate:     return "Treg – høy nøyaktighet"
        case .mostAccurate: return "Svært treg – best mulig"
        }
    }

    /// Norwegian description shown under the picker — describes the real
    /// beam-search behavior now backing each level.
    var levelDescription: String {
        switch self {
        case .fastest:
            return "Grådig søk (ingen beam search). Raskest, men forvent flere feil du må rette manuelt."
        case .fast:
            return "Beam search med bredde 2. God hastighet, brukbar kvalitet."
        case .balanced:
            return "Beam search med bredde 5 – NB-Whisper sin egen anbefaling for best nøyaktighet. Anbefalt for de fleste intervjuer."
        case .accurate:
            return "Beam search med bredde 6. Noe tregere enn Middels; bruk når du vil ha et ekstra søk etter beste formulering."
        case .mostAccurate:
            return "Beam search med bredde 8. Tregest, men vurderer flest mulige tokenbaner per avsnitt."
        }
    }

    /// `whisper_full_params.beam_search.beam_size` — real beam-search
    /// width. `nil` selects whisper.cpp's greedy strategy instead (no
    /// beam search at all, fastest).
    var beamSize: Int32? {
        switch self {
        case .fastest:      return nil
        case .fast:         return 2
        case .balanced:     return 5  // NB-Whisper's own recommendation
        case .accurate:     return 6
        case .mostAccurate: return 8
        }
    }
}
