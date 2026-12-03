//
//  GameDownloader.swift
//  nodeloc
//
//  Downloads a package with resume (docs/game-container-design.md §4.2):
//  an interrupted or cancelled download leaves URLSession's resume data next
//  to the cache, and the next attempt at the same package — a prewarm, or the
//  user opening the game — continues from there with a `Range` request.
//
//  The games CDN is public and must never see forum cookies, so these
//  sessions carry none. A prewarm download is Wi-Fi only (no expensive or
//  constrained networks); one the user asked for goes over anything.
//

import Foundation

nonisolated final class GameDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Request: Sendable {
        let source: URL
        /// Identifies the package (its SHA-256), so resume data is never
        /// applied to a different file.
        let key: String
        let target: URL
        let wifiOnly: Bool
    }

    private let request: Request
    private let resumeFile: URL
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var moveError: Error?

    /// Where resume data is kept between attempts.
    static func resumeDirectory(root: URL) -> URL {
        root.appending(path: ".partial", directoryHint: .isDirectory)
    }

    static func hasPartial(root: URL, key: String) -> Bool {
        FileManager.default.fileExists(atPath: resumeDirectory(root: root).appending(path: "\(key).resume").path)
    }

    /// Removes resume data older than a week (the server's validator would
    /// have changed anyway).
    static func trimPartials(root: URL) {
        let directory = resumeDirectory(root: root)
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 3600)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if date < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Downloads `request.source` to `request.target`, resuming when it can.
    static func download(_ request: Request, root: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let directory = resumeDirectory(root: root)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let downloader = GameDownloader(request: request, resumeFile: directory.appending(path: "\(request.key).resume"), onProgress: onProgress)
        let hadPartial = FileManager.default.fileExists(atPath: downloader.resumeFile.path)
        do {
            try await downloader.run(resume: true)
        } catch let error as URLError where hadPartial && !Self.isTransient(error) {
            // Stale resume data (the file changed, or the server ignores
            // Range): start over once.
            try? FileManager.default.removeItem(at: downloader.resumeFile)
            try await GameDownloader(request: request, resumeFile: downloader.resumeFile, onProgress: onProgress).run(resume: false)
        }
    }

    /// Errors that say nothing about the resume data: keep it for next time.
    private static func isTransient(_ error: URLError) -> Bool {
        [.cancelled, .notConnectedToInternet, .networkConnectionLost, .timedOut,
         .dataNotAllowed, .internationalRoamingOff, .cannotConnectToHost].contains(error.code)
    }

    private init(request: Request, resumeFile: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.request = request
        self.resumeFile = resumeFile
        self.onProgress = onProgress
    }

    private func run(resume: Bool) async throws {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.allowsExpensiveNetworkAccess = !request.wifiOnly
        configuration.allowsConstrainedNetworkAccess = !request.wifiOnly
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = continuation
                self.session = session
                let task: URLSessionDownloadTask
                if resume, let data = try? Data(contentsOf: resumeFile) {
                    task = session.downloadTask(withResumeData: data)
                } else {
                    task = session.downloadTask(with: request.source)
                }
                self.task = task
                lock.unlock()
                if Task.isCancelled {
                    cancelProducingResumeData()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            cancelProducingResumeData()
        }
    }

    private func cancelProducingResumeData() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel { [resumeFile] data in
            if let data { try? data.write(to: resumeFile, options: .atomic) }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        guard expectedTotalBytes > 0 else { return }
        onProgress(Double(fileOffset) / Double(expectedTotalBytes))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone once this returns: move it now.
        guard let http = downloadTask.response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            moveError = URLError(.badServerResponse)
            return
        }
        do {
            try? FileManager.default.removeItem(at: request.target)
            try FileManager.default.moveItem(at: location, to: request.target)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if let data = (error as? URLError)?.downloadTaskResumeData {
                try? data.write(to: resumeFile, options: .atomic)
            }
            finish(.failure(error))
        } else if let moveError {
            finish(.failure(moveError))
        } else {
            try? FileManager.default.removeItem(at: resumeFile)
            finish(.success(()))
        }
    }
}
