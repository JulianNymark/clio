// VibeVoiceDiarizationService.swift
// Clio
//
// Model-based speaker attribution via Microsoft's VibeVoice-ASR running on
// Apple Silicon through MLX (mlx-audio-swift). This replaces neither the text
// nor the ASR: Whisper still produces the transcript, and VibeVoice only
// supplies "who spoke when" turns, which `SpeakerAlignment` maps onto the
// word timestamps.
//
// Why this engine exists: VibeVoice is a joint speech-LM trained for
// speaker-attributed ASR. Unlike embedding clustering, it keeps speaker state
// across the whole recording and uses linguistic context, so it separates
// voices that are acoustically similar (e.g. deliberate timbre distortion)
// and produces turn boundaries at the actual dialogue turns.
//
// Memory strategy: the 9B 4-bit model is ~5.3 GB on disk and grows with audio
// context, so a 90-minute interview cannot be passed in one call on a 16 GB
// Mac. Audio is therefore processed in 3-minute chunks with 15-second overlap;
// local speaker ids from each chunk are stitched to global ids using the
// overlap region, and only the non-overlapping part of each chunk is committed.
// Peak memory stays roughly constant regardless of recording length.

import AVFoundation
import Foundation
import MLX
import MLXAudioSTT
import OSLog

enum VibeVoiceDiarizationError: LocalizedError {
    case invalidRepository
    case unreadableAudio
    case emptyAudio
    case noSegments

    var errorDescription: String? {
        switch self {
        case .invalidRepository: return "VibeVoice-modellen kunne ikke lastes."
        case .unreadableAudio: return "Lydfilen kunne ikke leses for VibeVoice-utskilling."
        case .emptyAudio: return "Lydfilen inneholder ikke noe lyd for VibeVoice-utskilling."
        case .noSegments: return "VibeVoice fant ingen talersegmenter i opptaket."
        }
    }
}

/// Model-based diarization backed by VibeVoice-ASR (MLX).
@MainActor
final class VibeVoiceDiarizationService: ObservableObject {
    static let shared = VibeVoiceDiarizationService()

    enum Stage: Equatable {
        case idle
        case loadingModel
        case processing
        case completed
        case failed(String)
    }

    @Published private(set) var stage: Stage = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var isModelLoaded = false

    /// Chunk size and overlap. 3 minutes keeps the 4-bit model's peak well
    /// inside a 16 GB machine (roughly 8 GB), and the overlap is large enough
    /// for both speakers to appear in a stitching window during a normal
    /// interview exchange.
    nonisolated static let chunkSeconds: Double = 180
    nonisolated static let overlapSeconds: Double = 15
    nonisolated static let sampleRate: Int = 24_000
    nonisolated static let modelID = "mlx-community/VibeVoice-ASR-4bit"

    private let engine = VibeVoiceEngine()
    private var task: Task<[FluidDiarizationService.DiarizationSegment], Error>?
    private static let logger = Logger(
        subsystem: "no.nav.cliotranscribe", category: "diarization")

    private init() {}

    // MARK: - Public API

    /// Downloads/loads the model without running a diarization. Used by the
    /// settings pane so the researcher can pull the 5.3 GB once, deliberately.
    func prepareModel() async throws {
        stage = .loadingModel
        progress = 0
        do {
            try await engine.load()
            isModelLoaded = true
            stage = .idle
            progress = 1
        } catch {
            stage = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Returns canonical `SPEAKER_n` turns covering the whole recording.
    func diarize(
        audioURL: URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [FluidDiarizationService.DiarizationSegment] {
        task?.cancel()
        let newTask = Task { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.run(audioURL: audioURL, onProgress: onProgress)
        }
        task = newTask
        defer { task = nil }
        return try await newTask.value
    }

    func cancel() {
        task?.cancel()
        task = nil
        stage = .idle
        progress = 0
    }

    /// Frees the 5.3 GB model (download stays cached) for long non-VibeVoice
    /// sessions or memory pressure.
    func releaseModel() async {
        await engine.unload()
        isModelLoaded = false
    }

    // MARK: - Pipeline

    private func run(
        audioURL: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> [FluidDiarizationService.DiarizationSegment] {
        stage = .loadingModel
        progress = 0.02
        do {
            try await engine.load()
            isModelLoaded = true
        } catch {
            isModelLoaded = false
            stage = .failed(error.localizedDescription)
            throw error
        }

        stage = .processing
        let samples = try await Task.detached(priority: .userInitiated) {
            try Self.loadMono24k(url: audioURL)
        }.value
        guard !samples.isEmpty else {
            stage = .failed(VibeVoiceDiarizationError.emptyAudio.errorDescription ?? "tom lyd")
            throw VibeVoiceDiarizationError.emptyAudio
        }

        let chunkSamples = Int(Self.chunkSeconds * Double(Self.sampleRate))
        let overlapSamples = Int(Self.overlapSeconds * Double(Self.sampleRate))
        let strideSamples = max(1, chunkSamples - overlapSamples)
        let totalSeconds = Double(samples.count) / Double(Self.sampleRate)

        var globalSegments: [FluidDiarizationService.DiarizationSegment] = []
        var knownGlobals: [String] = []
        var nextGlobal = 0
        var committedEnd: Double = 0
        var start = 0

        while start < samples.count {
            try Task.checkCancellation()
            let end = min(start + chunkSamples, samples.count)
            let chunkStart = Double(start) / Double(Self.sampleRate)
            let chunkEnd = Double(end) / Double(Self.sampleRate)
            let slice = Array(samples[start..<end])

            let output: STTOutput
            do {
                output = try await engine.generate(samples: slice)
            } catch {
                stage = .failed(error.localizedDescription)
                throw error
            }

            let locals = Self.parse(output)
            let mapping = Self.mapLocalSpeakers(
                locals: locals,
                globals: globalSegments,
                chunkStart: chunkStart,
                overlapEnd: min(committedEnd, chunkEnd),
                knownGlobals: &knownGlobals,
                nextGlobal: &nextGlobal)

            for segment in locals {
                let absoluteStart = chunkStart + segment.start
                let absoluteEnd = min(totalSeconds, chunkStart + segment.end)
                guard absoluteEnd > committedEnd + 0.01 else { continue }
                let clippedStart = max(absoluteStart, committedEnd)
                guard let speaker = mapping[segment.speaker] else { continue }
                globalSegments.append(FluidDiarizationService.DiarizationSegment(
                    speakerId: speaker,
                    startSeconds: max(0, clippedStart),
                    endSeconds: max(clippedStart, absoluteEnd)))
            }

            committedEnd = max(committedEnd, chunkEnd)
            progress = 0.05 + 0.9 * (chunkEnd / totalSeconds)
            onProgress?(progress)

            if end >= samples.count { break }
            start += strideSamples
        }

        let merged = Self.mergeAdjacent(globalSegments)
        guard !merged.isEmpty else {
            stage = .failed(VibeVoiceDiarizationError.noSegments.errorDescription ?? "ingen segmenter")
            throw VibeVoiceDiarizationError.noSegments
        }

        progress = 1
        stage = .completed
        Self.logger.info(
            "vibevoice diarization file=\(audioURL.lastPathComponent, privacy: .public) seconds=\(totalSeconds, privacy: .public) chunks=\(Int(ceil(totalSeconds / max(1, Self.chunkSeconds - Self.overlapSeconds))), privacy: .public) speakers=\(Set(merged.map { $0.speakerId }).count, privacy: .public) segments=\(merged.count, privacy: .public)")
        return merged
    }

    // MARK: - Parsing / stitching

    private struct ParsedSegment {
        let start: Double
        let end: Double
        let speaker: String
    }

    private static func parse(_ output: STTOutput) -> [ParsedSegment] {
        guard let raw = output.segments else { return [] }
        return raw.compactMap { item -> ParsedSegment? in
            guard let start = doubleValue(item["start"]),
                  let end = doubleValue(item["end"]),
                  let speaker = stringValue(item["speaker_id"]),
                  end > start else { return nil }
            return ParsedSegment(start: start, end: end, speaker: speaker)
        }
    }

    private static func mapLocalSpeakers(
        locals: [ParsedSegment],
        globals: [FluidDiarizationService.DiarizationSegment],
        chunkStart: Double,
        overlapEnd: Double,
        knownGlobals: inout [String],
        nextGlobal: inout Int
    ) -> [String: String] {
        var scores: [String: [String: Double]] = [:]
        if overlapEnd > chunkStart {
            for local in locals {
                let start = chunkStart + local.start
                let end = chunkStart + local.end
                let overlapStart = max(start, chunkStart)
                let overlapStop = min(end, overlapEnd)
                guard overlapStop > overlapStart else { continue }
                for global in globals where global.startSeconds < overlapStop && global.endSeconds > overlapStart {
                    let overlap = min(overlapStop, global.endSeconds) - max(overlapStart, global.startSeconds)
                    if overlap > 0 {
                        scores[local.speaker, default: [:]][global.speakerId, default: 0] += overlap
                    }
                }
            }
        }

        var pairs: [(local: String, global: String, score: Double)] = []
        for (local, matches) in scores {
            for (global, score) in matches {
                pairs.append((local, global, score))
            }
        }
        pairs.sort { $0.score > $1.score }

        var mapping: [String: String] = [:]
        var usedGlobals = Set<String>()
        for pair in pairs where pair.score >= 0.2 {
            guard mapping[pair.local] == nil, !usedGlobals.contains(pair.global) else { continue }
            mapping[pair.local] = pair.global
            usedGlobals.insert(pair.global)
        }

        // First-appearance order keeps new ids deterministic.
        var seen = Set<String>()
        var orderedLocals: [String] = []
        for local in locals where seen.insert(local.speaker).inserted {
            orderedLocals.append(local.speaker)
        }

        for local in orderedLocals where mapping[local] == nil {
            if knownGlobals.count == 2, mapping.count == 1,
               let unused = knownGlobals.first(where: { !usedGlobals.contains($0) }) {
                mapping[local] = unused
                usedGlobals.insert(unused)
            } else {
                let id = "SPEAKER_\(nextGlobal)"
                nextGlobal += 1
                knownGlobals.append(id)
                mapping[local] = id
                usedGlobals.insert(id)
            }
        }
        return mapping
    }

    private static func mergeAdjacent(
        _ segments: [FluidDiarizationService.DiarizationSegment]
    ) -> [FluidDiarizationService.DiarizationSegment] {
        let sorted = segments.sorted { $0.startSeconds < $1.startSeconds }
        var merged: [FluidDiarizationService.DiarizationSegment] = []
        for segment in sorted {
            if let last = merged.last,
               last.speakerId == segment.speakerId,
               segment.startSeconds <= last.endSeconds + 0.15 {
                merged[merged.count - 1] = FluidDiarizationService.DiarizationSegment(
                    speakerId: last.speakerId,
                    startSeconds: last.startSeconds,
                    endSeconds: max(last.endSeconds, segment.endSeconds))
            } else {
                merged.append(segment)
            }
        }
        return merged
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let value as Double: return value
        case let value as Float: return Double(value)
        case let value as Int: return Double(value)
        case let value as NSNumber: return value.doubleValue
        case let value as String: return Double(value)
        default: return nil
        }
    }

    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let value as String: return value
        case let value as Int: return String(value)
        case let value as NSNumber: return String(value.intValue)
        default: return nil
        }
    }

    // MARK: - Audio

    /// Reads any AVFoundation-readable file as 24 kHz mono float samples — the
    /// input VibeVoice expects. Kept separate from `AudioWAVConverter` because
    /// that one targets whisper's 16 kHz PCM16 WAV.
    nonisolated private static func loadMono24k(url: URL) throws -> [Float] {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: url)
        } catch {
            throw VibeVoiceDiarizationError.unreadableAudio
        }
        let sourceFormat = input.processingFormat
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false),
            let converter = AVAudioConverter(from: sourceFormat, to: target) else {
            throw VibeVoiceDiarizationError.unreadableAudio
        }

        let inputCapacity: AVAudioFrameCount = 65_536
        let outCapacity = AVAudioFrameCount(
            max(1, min(262_144, Int(Double(inputCapacity) * target.sampleRate / max(1, sourceFormat.sampleRate))) + 1024))
        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(input.length) * target.sampleRate / max(1, sourceFormat.sampleRate)))

        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputCapacity) else {
                outStatus.pointee = .noDataNow
                return nil
            }
            do {
                try input.read(into: buffer)
            } catch {
                outStatus.pointee = .endOfStream
                return nil
            }
            if buffer.frameLength == 0 {
                outStatus.pointee = .endOfStream
                return nil
            }
            outStatus.pointee = .haveData
            return buffer
        }

        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCapacity) else {
                break
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error, withInputFrom: inputBlock)
            if let error { throw error }
            if let channel = output.floatChannelData?[0], output.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(
                    start: channel, count: Int(output.frameLength)))
            }
            if status == .endOfStream || status == .error { break }
        }
        return samples
    }
}

/// Owns the (non-Sendable) MLX model and serialises generation off the main
/// actor. Loading and generation are synchronous MLX work.
private actor VibeVoiceEngine {
    private var model: VibeVoiceASRModel?

    func load() async throws {
        if model != nil { return }
        do {
            model = try await VibeVoiceASRModel.fromPretrained(VibeVoiceDiarizationService.modelID)
        } catch {
            throw VibeVoiceDiarizationError.invalidRepository
        }
    }

    func generate(samples: [Float]) throws -> STTOutput {
        guard let model else { throw VibeVoiceDiarizationError.invalidRepository }
        let audio = MLXArray(samples)
        let parameters = STTGenerateParameters(maxTokens: 8192, verbose: false)
        return model.generate(audio: audio, generationParameters: parameters)
    }

    func unload() {
        model = nil
    }
}
