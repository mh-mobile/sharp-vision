import CoreML
import Foundation

/// Downloads `Sharp.mlpackage` (served as plain files, e.g. `python -m http.server`) once,
/// compiles it on device, and keeps the compiled model in Application Support.
enum ModelDownloader {
    static let files = ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin"]

    static var compiledURL: URL {
        URL.applicationSupportDirectory.appending(path: "Sharp.mlmodelc")
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: compiledURL.path) }

    /// `progress(fileIndex, bytesWritten, bytesExpected)`
    static func install(from base: URL, progress: @escaping @Sendable (Int, Int64, Int64) -> Void) async throws {
        let fm = FileManager.default
        let package = fm.temporaryDirectory.appending(path: "Sharp.mlpackage")
        try? fm.removeItem(at: package)
        defer { try? fm.removeItem(at: package) }
        for (i, file) in files.enumerated() {
            let dest = package.appending(path: file)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await FileDownload(destination: dest) { progress(i, $0, $1) }.run(base.appending(path: file))
        }
        let compiled = try await MLModel.compileModel(at: package)
        try fm.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        try? fm.removeItem(at: compiledURL)
        try fm.moveItem(at: compiled, to: compiledURL)
        var url = compiledURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true // 1.2GB, re-downloadable
        try url.setResourceValues(values)
    }
}

/// One file download with byte-level progress (the async URLSession API doesn't report it).
private final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private var continuation: CheckedContinuation<Void, any Error>?
    private var moveError: (any Error)?

    init(destination: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func run(_ url: URL) async throws {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { continuation = $0; session.downloadTask(with: url).resume() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code): \(downloadTask.originalRequest?.url?.absoluteString ?? "")"]) }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error = error ?? moveError { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }
}
