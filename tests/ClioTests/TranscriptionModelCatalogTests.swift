import XCTest

@testable import Clio

final class TranscriptionModelCatalogTests: XCTestCase {

    /// Raw values are persisted in `UserDefaults` and in recording metadata.
    /// Renaming a case is fine; changing a raw value silently orphans every
    /// existing recording that recorded which engine produced its transcript.
    func testRawValuesAreStable() {
        XCTAssertEqual(TranscriptionModel.nbWhisperLarge.rawValue, "large")
        XCTAssertEqual(TranscriptionModel(rawValue: "large"), .nbWhisperLarge)
        XCTAssertEqual(TranscriptionModel.large, .nbWhisperLarge)
        XCTAssertEqual(TranscriptionModel.fallback, .nbWhisperLarge)
    }

    func testEveryModelResolvesToExactlyOneWeightsFile() {
        var filenames = Set<String>()
        for model in TranscriptionModel.allCases {
            let filename = model.bundledFilename ?? model.downloadFilename
            XCTAssertNotNil(filename, "\(model.rawValue) must name a GGML file")
            if let filename {
                XCTAssertTrue(
                    filenames.insert(filename).inserted,
                    "duplicate weights filename \(filename)")
            }
        }
    }

    func testBundledNorwegianModelIsNotDownloadable() {
        let bundled = TranscriptionModel.nbWhisperLarge
        XCTAssertTrue(bundled.isBundledWithApp)
        XCTAssertNil(bundled.downloadURL)
        XCTAssertTrue(bundled.supportsVerbatimVariant)
        XCTAssertNotNil(bundled.bundledVerbatimFilename)
        XCTAssertFalse(bundled.isMultilingual)
    }

    func testDownloadableMultilingualModels() {
        for model in TranscriptionModel.allCases where !model.isBundledWithApp {
            XCTAssertTrue(model.isDownloadable)
            XCTAssertEqual(model.downloadURL?.lastPathComponent, model.downloadFilename)
            // There is no separate verbatim checkpoint for the multilingual
            // Whisper builds — the UI must not pretend otherwise.
            XCTAssertFalse(model.supportsVerbatimVariant)
            XCTAssertNil(model.bundledVerbatimFilename)
            XCTAssertTrue(model.isMultilingual)
        }
    }
}

final class TranscriptionAccuracyLevelTests: XCTestCase {

    func testBeamWidthsAreMonotonic() {
        let widestToNarrowest: [TranscriptionAccuracyLevel] =
            [.mostAccurate, .accurate, .balanced, .fast, .fastest]
        let widths = widestToNarrowest.map(\.beamSize)
        XCTAssertEqual(widths, [8, 6, 5, 2, nil])
    }

    func testDefaultIsBalanced() {
        XCTAssertEqual(TranscriptionAccuracyLevel.default, .balanced)
        XCTAssertEqual(TranscriptionAccuracyLevel.default.beamSize, 5)
    }

    func testPersistedRawValuesAreStable() {
        XCTAssertEqual(TranscriptionAccuracyLevel.fastest.rawValue, 0)
        XCTAssertEqual(TranscriptionAccuracyLevel.mostAccurate.rawValue, 4)
        XCTAssertEqual(TranscriptionAccuracyLevel(rawValue: 2), .balanced)
    }
}
