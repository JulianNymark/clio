import AVFoundation
import Foundation
import OSLog
import whisper

/// Wraps whisper.cpp (ggml-org/whisper.cpp) as an alternative to
/// `NativeTranscriptionEngine` (WhisperKit/CoreML). Runs fully in-process
/// via Metal — no subprocess, no sandbox entitlement conflict, same
/// architectural shape as the WhisperKit path this replaces/complements.
///
/// ## Why this exists
/// A real, working competing app (VG's "Jojo", confirmed via Mac App
/// Store distribution and direct binary inspection — `otool -L` shows no
/// `CoreML.framework`/`Speech.framework` linkage, and embedded debug paths
/// in the binary reference `whisper.cpp` directly) uses whisper.cpp
/// instead of WhisperKit for the same NB-Whisper models. Investigated
/// directly rather than assumed: cloned `ggml-org/whisper.cpp`, built a
/// real macOS static library + `.xcframework` from source (see
/// `Frameworks/whisper.xcframework`, `/Frameworks/README.md` for the
/// build recipe), confirmed via `nm` that real beam-search symbols are
/// compiled in, downloaded NB-Whisper's own officially-published
/// `ggml-model-q5_0.bin` weights (published directly on the
/// `NbAiLab/nb-whisper-*` HuggingFace repos — no conversion step needed,
/// unlike WhisperKit's CoreML conversion), and ran a real end-to-end
/// decode of an actual reported problem recording via `whisper-cli`: the
/// entire 101-second file was covered continuously with real beam search
/// (`-bs 5`), with none of the multi-second silent dropouts that plagued
/// the WhisperKit path all session. This class is the production Swift
/// wrapper around that validated mechanism.
///
/// ## Key difference from WhisperKit that motivated the switch
/// WhisperKit's `TranscribeTask.decodeWithFallback` hardcodes
/// `GreedyTokenSampler` unconditionally — there is no beam-search code
/// path in that dependency at all. whisper.cpp has a complete, real
/// `WHISPER_SAMPLING_BEAM_SEARCH` strategy (`whisper_full_params
/// .beam_search.beam_size`), which is NB-Whisper's own model card
/// recommendation for best accuracy (`num_beams=5`) — something
/// WhisperKit could never honor no matter how this session's decode
/// options were tuned.
actor WhisperCppEngine {
    static let shared = WhisperCppEngine()

    enum EngineError: LocalizedError {
        case modelNotInstalled(TranscriptionModel)
        case contextInitFailed
        case decodeFailed(Int32)
        case noAudioSamples
        case silentAudio(peak: Float)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .modelNotInstalled(let model):
                return "Transkripsjonsmodellen \(model.displayName) er ikke tilgjengelig. Last den ned i Innstillinger → Transkripsjon."
            case .contextInitFailed:
                return "Kunne ikke laste whisper.cpp-modell."
            case .decodeFailed(let code):
                return "whisper.cpp-transkripsjon feilet (kode \(code))."
            case .noAudioSamples:
                return "Lydfilen kunne ikke leses (0 lydsampler). WAV-konverteringen feilet – importer opptaket på nytt."
            case .silentAudio(let peak):
                let dbfs = peak > 0 ? 20 * log10(Double(peak)) : -120.0
                return "Lydsporet er nesten helt stille (toppnivå \(String(format: "%.0f", dbfs)) dBFS). Sjekk at riktig mikrofon eller kanal ble brukt i opptaket."
            case .cancelled:
                return "Transkripsjon avbrutt."
            }
        }
    }

    /// Real, mid-decode cancellation support.
    ///
    /// Found via a real user report: cancelling a transcription (via
    /// `TranscriptionService.cancel()`) never actually stopped the
    /// in-progress `whisper_full()` call — that's a single, long,
    /// synchronous C call with no cooperative `Task` cancellation checks,
    /// so Swift's `Task.cancel()` alone cannot interrupt it. It kept
    /// running to completion in the background, holding this actor's
    /// serial executor busy (and `TranscriptionService.isBusy == true`)
    /// for however long the real decode took — for a long interview,
    /// that's many minutes, matching the exact reported symptom ("en
    /// transkripsjon kjører allerede" refusing to clear, blocking
    /// re-transcription of anything).
    ///
    /// whisper.cpp/ggml has a real, built-for-this-purpose mechanism:
    /// `whisper_full_params.abort_callback`, checked by the encoder/decoder
    /// between compute steps (confirmed directly in `whisper.cpp` source —
    /// `whisper_encode_internal`/`whisper_decode_internal` return `false`
    /// the moment it returns `true`, and `whisper_full` immediately returns
    /// a distinct negative code, `-6`/`-8`, rather than continuing). This
    /// class is a plain, non-actor-isolated, lock-protected flag passed
    /// across that C boundary via `Unmanaged` — deliberately NOT stored as
    /// actor state, since a caller signalling cancellation (typically from
    /// the main actor, e.g. a "Cancel" button) must be able to flip it
    /// immediately without waiting for this actor's serial executor to
    /// free up, which is exactly what's blocked while `whisper_full` is
    /// running synchronously.
    final class CancellationToken: @unchecked Sendable {
        private let lock = NSLock()
        private var _isCancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _isCancelled
        }

        func cancel() {
            lock.lock()
            _isCancelled = true
            lock.unlock()
        }
    }

    /// A checkpoint loaded from either the app bundle or `<dataRoot>/models/`.
    /// Keys are filenames so several models can stay resident at once (the
    /// bundled NB-Whisper plus any multilingual Whisper the user downloaded).
    private struct ResolvedModel {
        let url: URL
        let identifier: String
        let isVerbatim: Bool
    }

    private var contexts: [String: OpaquePointer] = [:]

    /// Privacy-safe diagnostics for a decode: model filename, language,
    /// audio length, segment counts, decode settings. Never segment text.
    private static let decodeLogger = Logger(
        subsystem: "no.nav.cliotranscribe", category: "transcription")

    private init() {}

    // MARK: - Availability

    static var isBundled: Bool {
        WhisperModelStore.shared.isInstalled(.nbWhisperLarge)
    }

    static var isVerbatimBundled: Bool {
        guard let filename = TranscriptionModel.nbWhisperLarge.bundledVerbatimFilename else {
            return false
        }
        return Bundle.main.url(
            forResource: filename, withExtension: nil, subdirectory: "WhisperCppModels") != nil
    }

    static func isAvailable(_ model: TranscriptionModel) -> Bool {
        WhisperModelStore.shared.isInstalled(model)
    }

    /// Releases every cached whisper.cpp context, freeing their Metal
    /// residency-set entries before the process exits.
    ///
    /// Found via a real crash reported from the running app: quitting
    /// normally (not a forced kill — confirmed via the crash backtrace's
    /// `-[NSApplication terminate:]` → `exit()` path) aborted with
    /// `GGML_ASSERT([rsets->data count] == 0)` inside
    /// `ggml_metal_rsets_free` (`ggml-metal-device.m`), whose own comment
    /// reads: "if you hit this assert, most likely you haven't deallocated
    /// all Metal resources before exiting." This engine cached
    /// `whisper_context` pointers for the app's entire lifetime and never
    /// called `whisper_free` on them — `whisper.h`'s own usage example
    /// ends with exactly that call. When the process exits, a C++ global
    /// destructor tears down the shared Metal device while a still-live
    /// context's resources are registered in its residency set, tripping
    /// the assert. Call this from `AppDelegate.applicationShouldTerminate`
    /// before the process actually exits. Idempotent — safe to call with
    /// no contexts loaded.
    func shutdown() {
        for (_, ctx) in contexts {
            whisper_free(ctx)
        }
        contexts.removeAll()
    }

    private func resolve(model: TranscriptionModel, verbatim: Bool) throws -> ResolvedModel {
        let wantsVerbatim = verbatim && model.supportsVerbatimVariant
        guard let url = WhisperModelStore.shared.localURL(for: model, verbatim: wantsVerbatim) else {
            throw EngineError.modelNotInstalled(model)
        }
        // Honest disclosure, same contract as before: a requested verbatim
        // checkpoint that is not actually present resolves to the clean one.
        let isVerbatim = wantsVerbatim && url.lastPathComponent == model.bundledVerbatimFilename
        let identifier = isVerbatim
            ? "\(model.sourceIdentifier)-verbatim"
            : model.sourceIdentifier
        return ResolvedModel(url: url, identifier: identifier, isVerbatim: isVerbatim)
    }

    private func ensureContext(
        model: TranscriptionModel, verbatim: Bool
    ) throws -> (OpaquePointer, ResolvedModel) {
        let resolved = try resolve(model: model, verbatim: verbatim)
        let key = resolved.url.lastPathComponent
        if let ctx = contexts[key] { return (ctx, resolved) }

        var cparams = whisper_context_default_params()
        cparams.use_gpu = true
        cparams.flash_attn = true  // Metal-accelerated attention; matches the reference Swift example's non-simulator path.

        guard let ctx = whisper_init_from_file_with_params(resolved.url.path, cparams) else {
            throw EngineError.contextInitFailed
        }
        contexts[key] = ctx
        return (ctx, resolved)
    }

    /// Transcribes a 16kHz mono WAV file. Mirrors
    /// `NativeTranscriptionEngine.transcribe`'s parameter shape exactly so
    /// every existing call site in `TranscriptionService` (main pass,
    /// gap-fill, escalating-temperature repair) could be swapped over
    /// without changing argument lists — same underlying intent, mapped to
    /// whisper.cpp's own real equivalents instead of WhisperKit's:
    ///
    /// - `disableNoSpeechSkip` -> `no_speech_thold`/`entropy_thold`/
    ///   `logprob_thold` relaxed to effectively-disabled values, exactly
    ///   like `NativeTranscriptionEngine`'s equivalent gates.
    /// - `forcedTemperature` -> `params.temperature` fixed, `temperature_inc`
    ///   zeroed (force a single specific temperature instead of relying on
    ///   the internal escalation ladder to happen to reach it).
    /// - `temperatureFallbackCount` -> approximates a step count by setting
    ///   `temperature_inc` so the ladder reaches 1.0 in roughly that many
    ///   steps (`nil`/omitted keeps whisper.cpp's own tuned default of 5
    ///   steps at 0.2 increments — the same number WhisperKit defaults to).
    ///   `0` disables escalation entirely (pure single-temperature decode).
    /// - `beamSize`: real beam-search width
    ///   (`whisper_full_params.beam_search.beam_size`) — NB-Whisper's own
    ///   model card recommends `5` for best accuracy, and unlike WhisperKit
    ///   (which has no beam-search code path at all), whisper.cpp actually
    ///   implements it.
    func transcribe(
        wavPath: String, language: String, speakerLabel: String, durationSeconds: Double,
        model: TranscriptionModel = .nbWhisperLarge, verbatim: Bool = false,
        disableNoSpeechSkip: Bool = false, forcedTemperature: Float? = nil,
        temperatureFallbackCount: Int? = nil, beamSize: Int32? = 5,
        cancellationToken: CancellationToken? = nil
    ) async throws -> TranscriptionResult {
        let (ctx, resolved) = try ensureContext(model: model, verbatim: verbatim)

        if cancellationToken?.isCancelled == true {
            throw EngineError.cancelled
        }

        let samples = try Self.loadMonoFloatSamples(wavPath: wavPath)
        guard !samples.isEmpty else { throw EngineError.noAudioSamples }

        var peak: Float = 0
        var sumOfSquares: Double = 0
        for sample in samples {
            peak = max(peak, abs(sample))
            sumOfSquares += Double(sample) * Double(sample)
        }
        let rms = Float((sumOfSquares / Double(samples.count)).squareRoot())

        let strategy: whisper_sampling_strategy = beamSize != nil ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY
        var params = whisper_full_default_params(strategy)
        let maxThreads = Int32(max(1, min(8, ProcessInfo.processInfo.processorCount - 2)))

        params.print_realtime   = false
        params.print_progress   = false
        params.print_timestamps = false
        params.print_special    = false
        params.translate        = false
        params.n_threads        = maxThreads
        params.no_context       = true
        params.single_segment   = false
        // Word-level timing for speaker attribution: without this the
        // diarization pass can only assign whole ~10-30 s segments to one
        // speaker, which mislabels every turn boundary. whisper.cpp computes
        // per-token t0/t1 (`whisper_full_get_token_t0/t1`) when this is set;
        // `Self.words(...)` below folds tokens back into words.
        params.token_timestamps = true
        // Matches the same reasoning already applied to WhisperKit this
        // session: no per-window carryover of previous text, preventing
        // hallucination cascades across windows.
        params.suppress_blank   = true
        if let beamSize {
            params.beam_search.beam_size = beamSize
        }

        if disableNoSpeechSkip {
            params.no_speech_thold = 0.0
            params.entropy_thold = 10.0
            params.logprob_thold = -100.0
        }
        if let forcedTemperature {
            params.temperature = forcedTemperature
            params.temperature_inc = 0.0
        } else if let temperatureFallbackCount {
            params.temperature_inc = temperatureFallbackCount > 0 ? 1.0 / Float(temperatureFallbackCount) : 0.0
        } else if beamSize != nil {
            // Beam search is only meaningful at temperature 0 — that is how the
            // reference Whisper implementation behaves, and mixing whisper.cpp's
            // temperature-fallback ladder into a beam decode switches to
            // greedy-style sampling with a different decoder count mid-window.
            // That hybrid is the shape of a real bug report where the highest
            // accuracy setting finished with no output at all. Unless a caller
            // explicitly forces a temperature (only the repair path does), pin
            // beam search to a single deterministic decode.
            params.temperature = 0.0
            params.temperature_inc = 0.0
        }

        // Real, mid-decode cancellation — see `CancellationToken`'s own doc
        // comment for why this exists and why it can't just be a Task
        // cancellation check. `abort_callback` must be a capture-less
        // function so it can bridge to a C function pointer; the actual
        // per-call state travels via `abort_callback_user_data` instead.
        if let cancellationToken {
            params.abort_callback = { userData in
                guard let userData else { return false }
                let token = Unmanaged<CancellationToken>.fromOpaque(userData).takeUnretainedValue()
                return token.isCancelled
            }
            params.abort_callback_user_data = Unmanaged.passUnretained(cancellationToken).toOpaque()
        }

        var languageCString: [CChar]? = language == "auto" ? nil : Array(language.utf8CString)

        func runFull(_ params: inout whisper_full_params) -> Int32 {
            if var lang = languageCString {
                return lang.withUnsafeMutableBufferPointer { langBuf -> Int32 in
                    params.language = UnsafePointer(langBuf.baseAddress)
                    params.detect_language = false
                    return samples.withUnsafeBufferPointer { samplesBuf in
                        whisper_full(ctx, params, samplesBuf.baseAddress, Int32(samplesBuf.count))
                    }
                }
            }
            // Auto ("blandet språk"): `language = nil` + `detect_language =
            // false` makes whisper.cpp detect the language and then continue
            // decoding with it. Setting `detect_language = true` is a separate
            // "identification only" mode — `whisper_full` returns 0 right after
            // detection without emitting a single segment. That flag was the
            // real cause of empty transcripts every time Språk was Auto.
            params.language = nil
            params.detect_language = false
            return samples.withUnsafeBufferPointer { samplesBuf in
                whisper_full(ctx, params, samplesBuf.baseAddress, Int32(samplesBuf.count))
            }
        }

        var result = runFull(&params)
        var didRetryWithoutGates = false

        // A real user report: the highest accuracy level could finish with zero
        // segments — i.e. an empty transcript with no explanation. Whatever the
        // underlying cause (gates, an all-failed beam window, a quiet take),
        // returning nothing silently is never acceptable. Retry once with every
        // no-speech gate open and deterministic decoding; `TranscriptionService`
        // still turns a genuinely empty result into an explicit, visible error
        // rather than saving an empty file.
        if result == 0, whisper_full_n_segments(ctx) == 0, samples.count > 16_000 {
            didRetryWithoutGates = true
            params.no_speech_thold = 0.0
            params.entropy_thold = 10.0
            params.logprob_thold = -100.0
            params.temperature = 0.0
            params.temperature_inc = 0.0
            result = runFull(&params)
        }

        guard result == 0 else {
            // -6 / -8 / -9 are whisper.cpp's own codes for the three call
            // sites that check `abort_callback` (confirmed directly in
            // whisper.cpp source: -6 encode, -8/-9 two separate decode call
            // sites — -7 is a real, unrelated KV-cache allocation failure,
            // deliberately excluded here) — surface these as a real
            // cancellation, not a generic decode failure, so callers/UI
            // don't show a scary error for something the user deliberately
            // triggered. Directly confirmed via a standalone repro against
            // the real production model + a real 35-minute recording:
            // cancelling ~1.5s after starting made whisper_full return
            // -9 in 1.58s total, instead of running for minutes.
            if cancellationToken?.isCancelled == true, result == -6 || result == -8 || result == -9 {
                throw EngineError.cancelled
            }
            throw EngineError.decodeFailed(result)
        }

        // Report the language whisper actually used when the caller asked for
        // Auto. `whisper_full` resolves it during decoding; the raw "auto"
        // sentinel is not useful in metadata or the transcript editor.
        let resolvedLanguage: String
        if language == "auto" {
            let langID = whisper_full_lang_id(ctx)
            resolvedLanguage = langID >= 0 ? String(cString: whisper_lang_str(langID)) : "auto"
        } else {
            resolvedLanguage = language
        }

        var segments: [TranscriptionSegment] = []
        let segmentCount = whisper_full_n_segments(ctx)
        for i in 0..<segmentCount {
            let text = String(cString: whisper_full_get_segment_text(ctx, i))
            let t0 = Double(whisper_full_get_segment_t0(ctx, i)) / 100.0  // whisper.cpp reports centiseconds
            let t1 = Double(whisper_full_get_segment_t1(ctx, i)) / 100.0
            segments.append(TranscriptionSegment(
                id: Int(i), start: t0, end: t1,
                text: Self.sanitize(text),
                speaker: speakerLabel, confidence: 1.0,
                words: Self.words(ctx: ctx, segment: Int(i), segmentStart: t0, segmentEnd: t1)))
        }

        if segments.isEmpty, peak < 0.005 {
            throw EngineError.silentAudio(peak: peak)
        }

        let wordCount = segments.reduce(0) { $0 + $1.words.count }
        let realSegmentCount = segments.filter {
            let text = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty && text != NativeTranscriptionEngine.unclearAudioPlaceholder
        }.count
        Self.decodeLogger.info("decode file=\(resolved.url.lastPathComponent, privacy: .public) lang=\(language, privacy: .public) resolvedLang=\(resolvedLanguage, privacy: .public) audioSec=\(durationSeconds, privacy: .public) samples=\(samples.count, privacy: .public) segments=\(segments.count, privacy: .public) realSegments=\(realSegmentCount, privacy: .public) words=\(wordCount, privacy: .public) peak=\(Double(peak), privacy: .public) rms=\(Double(rms), privacy: .public) beam=\(String(describing: beamSize), privacy: .public) temperature=\(Double(params.temperature), privacy: .public) retriedWithoutGates=\(didRetryWithoutGates, privacy: .public)")

        return TranscriptionResult(
            version: "1.0", model: "\(resolved.identifier) (\(resolved.url.lastPathComponent))",
            language: resolvedLanguage, durationSeconds: durationSeconds, numSpeakers: 1,
            segments: segments,
            metadata: TranscriptionResultMetadata(
                inputFile: (wavPath as NSString).lastPathComponent,
                processingTimeSeconds: 0,
                modelVariant: resolved.isVerbatim ? "\(model.rawValue)-verbatim" : model.rawValue,
                computeType: "ggml-metal", device: "gpu",
                diarizationRun: false))
    }

    /// Folds whisper.cpp's token-level timestamps into words.
    ///
    /// Whisper's vocabulary is byte-level BPE: a new word starts with a token
    /// whose text begins with a space; punctuation arrives as separate tokens
    /// with no leading space and stays attached to the word before it. Special
    /// tokens (ids >= `whisper_token_eot`, which includes every control and
    /// timestamp token) carry no text and are skipped.
    ///
    /// Returns an empty array when no usable timing exists — callers then fall
    /// back to segment-level speaker assignment.
    private static func words(
        ctx: OpaquePointer, segment i: Int, segmentStart: Double, segmentEnd: Double
    ) -> [TranscriptionWord] {
        let tokenCount = whisper_full_n_tokens(ctx, Int32(i))
        guard tokenCount > 0 else { return [] }

        let eot = whisper_token_eot(ctx)
        var words: [TranscriptionWord] = []
        var text = ""
        var start: Double = 0
        var end: Double = 0
        var probabilitySum: Double = 0
        var probabilityCount = 0

        func flush() {
            let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !word.isEmpty {
                words.append(TranscriptionWord(
                    word: word,
                    start: max(segmentStart, start),
                    end: min(segmentEnd, max(start, end)),
                    confidence: probabilityCount > 0
                        ? probabilitySum / Double(probabilityCount)
                        : 1.0))
            }
            text = ""
            start = 0
            end = 0
            probabilitySum = 0
            probabilityCount = 0
        }

        for j in 0..<tokenCount {
            let tokenId = whisper_full_get_token_id(ctx, Int32(i), Int32(j))
            guard tokenId < eot else { continue }
            guard let tokenTextPtr = whisper_full_get_token_text(ctx, Int32(i), Int32(j)) else {
                continue
            }
            let raw = String(cString: tokenTextPtr)
            guard !raw.isEmpty else { continue }

            let t0 = Double(whisper_full_get_token_t0(ctx, Int32(i), Int32(j))) / 100.0
            let t1 = Double(whisper_full_get_token_t1(ctx, Int32(i), Int32(j))) / 100.0
            let probability = Double(whisper_full_get_token_p(ctx, Int32(i), Int32(j)))

            if raw.first?.isWhitespace == true, !text.isEmpty {
                flush()
            }
            let piece = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }

            if text.isEmpty {
                start = t0 >= 0 ? t0 : segmentStart
            }
            text += piece
            end = max(end, t1 >= 0 ? t1 : start)
            probabilitySum += probability
            probabilityCount += 1
        }
        flush()

        // Some decoded tokens come back with t0 == t1 (punctuation, or a
        // degenerate interpolation step), which yields zero-length words.
        // Those break speaker overlap and produce zero-duration lines that
        // flip to the other speaker for one instant. Give each such word the
        // span up to the next word, with a small floor.
        var repaired: [TranscriptionWord] = []
        repaired.reserveCapacity(words.count)
        for (index, word) in words.enumerated() {
            var start = word.start
            if let previous = repaired.last, start < previous.end {
                start = previous.end
            }
            var end = word.end
            if end <= start {
                let nextStart = index + 1 < words.count ? words[index + 1].start : segmentEnd
                end = min(segmentEnd, max(start + 0.02, nextStart))
            }
            if end <= start {
                end = start + 0.02
            }
            repaired.append(TranscriptionWord(
                word: word.word, start: start, end: end, confidence: word.confidence))
        }
        return repaired
    }

    /// Same sanitize contract as `NativeTranscriptionEngine.sanitize` (see
    /// there for the full rationale) — reuses its shared placeholder
    /// constant so both engines' output is indistinguishable to
    /// `TranscriptionService`'s repair/dedup logic regardless of which
    /// engine actually produced a given segment.
    ///
    /// Real regression found via a live user report: this originally only
    /// carried over the empty-text and letter-free checks, dropping the
    /// known-hallucination-marker stripping entirely — `<|nocaptions|>`
    /// contains real letters, so it passed straight through and was shown
    /// to the researcher as if it were actual transcript content (exactly
    /// what happened on a short 15s test recording). whisper.cpp emits
    /// this same NB-Whisper training-data artifact `NativeTranscriptionEngine`
    /// already had to handle, so it needs the identical marker list here.
    private static func sanitize(_ rawText: String) -> String {
        var text = rawText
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

    /// Loads a WAV file's samples as mono float32 in [-1, 1] — the exact
    /// input format `whisper_full` expects (matching how `whisper-cli`'s
    /// own `read_audio_data` normalizes input). Reuses the same 16-bit
    /// PCM assumption already relied on throughout Clio's pipeline (see
    /// `AudioWAVConverter`), since every caller already converts to 16kHz
    /// mono WAV before reaching either transcription engine.
    private static func loadMonoFloatSamples(wavPath: String) throws -> [Float] {
        let url = URL(fileURLWithPath: wavPath)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw EngineError.decodeFailed(-1)
        }
        while buffer.frameLength < frameCount {
            let remaining = frameCount - buffer.frameLength
            guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: remaining) else { break }
            try file.read(into: chunk, frameCount: remaining)
            if chunk.frameLength == 0 { break }
            memcpy(
                buffer.floatChannelData![0] + Int(buffer.frameLength),
                chunk.floatChannelData![0],
                Int(chunk.frameLength) * MemoryLayout<Float>.size)
            buffer.frameLength += chunk.frameLength
        }
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}
