import Foundation

/// Locates and downloads the GGML transcription models Clio can run.
///
/// Two locations exist by design:
/// - **Bundled**: NB-Whisper Large (clean + verbatim) ships inside the app under
///   `WhisperCppModels/`. It is the startup-required model and is never removed.
/// - **Downloaded**: multilingual Whisper large-v3 / turbo / f16 live in
///   `<dataRoot>/models/` (`StorageLayout.modelsRoot`). They are big binary
///   files (0.6–3.1 GB) and are downloaded on demand from the official
///   `ggerganov/whisper.cpp` GGML conversions.
///
/// This is the only place that knows those URLs and the on-disk layout; the
/// engine and the settings UI both go through it.
final class WhisperModelStore {
    static let shared = WhisperModelStore()

    enum StoreError: LocalizedError {
        case notDownloadable(TranscriptionModel)
        case badResponse(Int)
        case cancelled
        case missingAfterDownload(String)

        var errorDescription: String? {
            switch self {
            case .notDownloadable(let model):
                return "\(model.displayName) kan ikke lastes ned."
            case .badResponse(let status):
                return "Nedlasting feilet (HTTP \(status)). Prøv igjen senere."
            case .cancelled:
                return "Nedlasting avbrutt."
            case .missingAfterDownload(let name):
                return "Nedlastingen fullførte, men \(name) mangler på disk."
            }
        }
    }

    private let fileManager = FileManager.default

    private init() {}

    // MARK: - Lookup

    /// URL of the GGML file for `model`, or `nil` if it is not available.
    ///
    /// For the bundled NB-Whisper model, `verbatim: true` resolves the separate
    /// verbatim checkpoint and honestly falls back to the clean one when the
    /// verbatim file is not present in this build (the settings UI discloses
    /// that). Multilingual models have no verbatim variant — the flag is
    /// ignored rather than silently changing checkpoints.
    func localURL(for model: TranscriptionModel, verbatim: Bool = false) -> URL? {
        let wantsVerbatim = verbatim && model.supportsVerbatimVariant

        if let bundledName = model.bundledFilename {
            if wantsVerbatim, let verbatimName = model.bundledVerbatimFilename,
               let url = bundleURL(filename: verbatimName) {
                return url
            }
            return bundleURL(filename: bundledName)
        }

        guard let downloadFilename = model.downloadFilename else { return nil }
        let url = StorageLayout.modelsRoot.appendingPathComponent(downloadFilename)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// True when `model` can be transcribed right now without a download.
    func isInstalled(_ model: TranscriptionModel) -> Bool {
        localURL(for: model) != nil
    }

    /// Byte size of an installed model, for the settings UI. `nil` when missing.
    func sizeOnDisk(_ model: TranscriptionModel) -> Int64? {
        guard let url = localURL(for: model),
              let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    // MARK: - Download

    /// Downloads `model` into `<dataRoot>/models/`, reporting progress in 0...1.
    /// Returns the local URL once the file is in place. Re-downloading an
    /// already-installed model returns the existing file immediately.
    func download(
        _ model: TranscriptionModel,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard let remoteURL = model.downloadURL,
              let filename = model.downloadFilename else {
            throw StoreError.notDownloadable(model)
        }
        if let existing = localURL(for: model) {
            progress(1.0)
            return existing
        }

        try fileManager.createDirectory(
            at: StorageLayout.modelsRoot, withIntermediateDirectories: true)
        let destination = StorageLayout.modelsRoot.appendingPathComponent(filename)

        let delegate = DownloadDelegate(destination: destination, progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let downloaded: URL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            delegate.continuation = continuation
            let task = session.downloadTask(with: remoteURL)
            delegate.task = task
            task.resume()
        }

        guard fileManager.fileExists(atPath: downloaded.path) else {
            throw StoreError.missingAfterDownload(filename)
        }
        progress(1.0)
        return downloaded
    }

    /// Deletes a downloaded model. Bundled models are never touched.
    func removeDownload(_ model: TranscriptionModel) throws {
        guard !model.isBundledWithApp, let filename = model.downloadFilename else { return }
        let url = StorageLayout.modelsRoot.appendingPathComponent(filename)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    // MARK: - Helpers

    private func bundleURL(filename: String) -> URL? {
        Bundle.main.url(
            forResource: filename, withExtension: nil, subdirectory: "WhisperCppModels")
    }

    /// Bridges `URLSessionDownloadTask` to async/await. Moves the file into
    /// place inside `didFinishDownloadingTo` because the temporary location is
    /// deleted as soon as that method returns.
    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        let destination: URL
        let progress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var finished = false
        var continuation: CheckedContinuation<URL, Error>?
        var task: URLSessionDownloadTask?

        init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
            self.destination = destination
            self.progress = progress
        }

        private func finish(_ result: Result<URL, Error>) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            guard totalBytesExpectedToWrite > 0 else { return }
            progress(min(1.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            guard let response = downloadTask.response as? HTTPURLResponse,
                  (200...299).contains(response.statusCode) else {
                let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? -1
                finish(.failure(StoreError.badResponse(status)))
                return
            }
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: location, to: destination)
                finish(.success(destination))
            } catch {
                finish(.failure(error))
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            guard let error else { return }
            if (error as NSError).code == NSURLErrorCancelled {
                finish(.failure(StoreError.cancelled))
            } else {
                finish(.failure(error))
            }
        }
    }
}
