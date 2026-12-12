import Foundation

// MARK: - Model

/// The GGML transcription models Clio can run through `WhisperCppEngine`.
///
/// Historically this enum had a single `.large` case (NB-Whisper Large only),
/// because the smaller NB-Whisper sizes were never bundled. It is now a real
/// catalogue: the bundled Norwegian model stays the default, and multilingual
/// Whisper large-v3 / large-v3-turbo can be downloaded from inside the app for
/// recordings that mix Norwegian and English.
///
/// Raw values are persisted in `transcription.defaultModel` and in
/// `RecordingMeta.transcript.engine`, so they must never change. The case
/// name for the Norwegian model was renamed from `large` to `nbWhisperLarge`
/// for clarity; the raw value is still `"large"`, and `TranscriptionModel.large`
/// remains as a source-compatibility alias.
enum TranscriptionModel: String, CaseIterable, Identifiable, Codable {
    /// Bundled q5_0 GGML of NB-Whisper Large — Norwegian-specific, default.
    case nbWhisperLarge = "large"
    /// Downloadable q5_0 GGML of OpenAI Whisper large-v3 — multilingual.
    case whisperLargeV3 = "whisper-large-v3"
    /// Downloadable q5_0 GGML of Whisper large-v3-turbo — multilingual, ~3-4x faster.
    case whisperLargeV3Turbo = "whisper-large-v3-turbo"
    /// Downloadable full-precision (f16) GGML of Whisper large-v3 — multilingual, highest accuracy.
    case whisperLargeV3Full = "whisper-large-v3-f16"

    var id: String { rawValue }

    // MARK: Source compatibility

    /// Alias kept for call sites written when NB-Whisper Large was the only
    /// model the app shipped. Persisted raw value is still `"large"`.
    static var large: TranscriptionModel { .nbWhisperLarge }

    /// Used when a persisted raw value can no longer be parsed.
    static var fallback: TranscriptionModel { .nbWhisperLarge }

    // MARK: Display

    /// Norwegian display name shown in the UI.
    var displayName: String {
        switch self {
        case .nbWhisperLarge:        return "NB-Whisper Large"
        case .whisperLargeV3:        return "Whisper Large v3"
        case .whisperLargeV3Turbo:   return "Whisper Large v3 Turbo"
        case .whisperLargeV3Full:    return "Whisper Large v3 (full presisjon)"
        }
    }

    /// Approximate RAM requirement, shown in settings.
    var estimatedRAM: String {
        switch self {
        case .nbWhisperLarge:        return "~8 GB"
        case .whisperLargeV3:        return "~8 GB"
        case .whisperLargeV3Turbo:   return "~5 GB"
        case .whisperLargeV3Full:    return "~12 GB"
        }
    }

    /// Norwegian one-line recommendation shown under the model picker.
    var modelDescription: String { recommendation }

    /// Norwegian recommendation for when to pick this model.
    var recommendation: String {
        switch self {
        case .nbWhisperLarge:
            return "Beste norske nøyaktighet (trent på 66 000 timer norsk tale). Velg denne når hele opptaket er på norsk."
        case .whisperLargeV3:
            return "Anbefalt for opptak med blandet norsk og engelsk. God balanse mellom nøyaktighet og hastighet."
        case .whisperLargeV3Turbo:
            return "Raskeste flerspråklige alternativ (3–4× raskere enn Large v3), med litt lavere nøyaktighet."
        case .whisperLargeV3Full:
            return "Høyest mulig flerspråklig nøyaktighet. Stor nedlasting og mer RAM — bruk når kvalitet går foran tid."
        }
    }

    /// Language coverage, shown as a compact label in settings.
    var languageCoverage: String {
        switch self {
        case .nbWhisperLarge:
            return "Norsk bokmål/nynorsk — engelsk bare delvis"
        default:
            return "99 språk, inkludert norsk og engelsk"
        }
    }

    /// True for the multilingual Whisper checkpoints, false for NB-Whisper.
    var isMultilingual: Bool {
        switch self {
        case .nbWhisperLarge:        return false
        default:                     return true
        }
    }

    // MARK: Weights

    /// Upstream Hugging Face identifier reported in transcript metadata.
    var sourceIdentifier: String {
        switch self {
        case .nbWhisperLarge:        return "NbAiLab/nb-whisper-large"
        case .whisperLargeV3,
             .whisperLargeV3Full:    return "openai/whisper-large-v3"
        case .whisperLargeV3Turbo:   return "openai/whisper-large-v3-turbo"
        }
    }

    /// GGML filename inside the app bundle's `WhisperCppModels/` folder.
    /// `nil` for models that are downloaded on demand.
    var bundledFilename: String? {
        switch self {
        case .nbWhisperLarge: return "ggml-nb-whisper-large-q5_0.bin"
        default:              return nil
        }
    }

    /// Separate verbatim checkpoint bundled alongside the clean NB-Whisper model.
    var bundledVerbatimFilename: String? {
        switch self {
        case .nbWhisperLarge: return "ggml-nb-whisper-large-verbatim-q5_0.bin"
        default:              return nil
        }
    }

    /// True when the "Ordrett" transcription format is actually backed by a
    /// separate checkpoint. Whisper's multilingual checkpoints have no such
    /// variant, and pretending otherwise would be a UI lie.
    var supportsVerbatimVariant: Bool { bundledVerbatimFilename != nil }

    /// Filename used inside `<dataRoot>/models/` for downloaded models.
    var downloadFilename: String? {
        switch self {
        case .nbWhisperLarge:        return nil
        case .whisperLargeV3:        return "ggml-large-v3-q5_0.bin"
        case .whisperLargeV3Turbo:   return "ggml-large-v3-turbo-q5_0.bin"
        case .whisperLargeV3Full:    return "ggml-large-v3.bin"
        }
    }

    /// Resolve URL for a downloadable model. `ggerganov/whisper.cpp` publishes
    /// official GGML conversions of the OpenAI checkpoints, so no local
    /// conversion step is needed.
    var downloadURL: URL? {
        guard let downloadFilename else { return nil }
        return URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(downloadFilename)")
    }

    /// Human-readable download size, shown before the user commits to a download.
    var approxDownloadSize: String {
        switch self {
        case .nbWhisperLarge:        return "1,1 GB (innebygd)"
        case .whisperLargeV3:        return "1,1 GB"
        case .whisperLargeV3Turbo:   return "0,6 GB"
        case .whisperLargeV3Full:    return "3,1 GB"
        }
    }

    /// Bundled models ship inside the app and cannot be removed.
    var isBundledWithApp: Bool { bundledFilename != nil }

    /// True when this model can be downloaded from inside the app.
    var isDownloadable: Bool { downloadURL != nil }
}
