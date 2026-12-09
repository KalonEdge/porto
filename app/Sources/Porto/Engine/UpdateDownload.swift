import Foundation

/// The download of a release's archive, straight into `Porto.zip.partial`, so
/// that one that stops (the network, quitting Porto) goes on from where it
/// stopped: the next attempt asks the server for the rest only (`Range`), and
/// only if the file there is still the one the first part came from
/// (`If-Range` with the validator the server gave). A server that sends the
/// whole file again is taken at its word and the part is replaced. Either way
/// the caller checks the finished file against the release.
final class UpdateDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Which release, from which address, a partial file is of, and how the
    /// server named that file (its ETag, or else when it was last changed).
    struct Record: Codable, Equatable {
        var sha256: String
        var size: Int
        var url: String
        var validator: String?

        func matches(_ manifest: UpdateManifest) -> Bool {
            sha256 == manifest.sha256 && size == manifest.size && url == manifest.url.absoluteString
        }

        static func read(_ file: URL) -> Record? {
            guard let data = try? Data(contentsOf: file), data.count < 4096 else { return nil }
            return try? JSONDecoder().decode(Record.self, from: data)
        }

        func write(to file: URL) {
            try? JSONEncoder().encode(self).write(to: file, options: .atomic)
        }
    }

    /// What was kept can't be continued (the server no longer has that file,
    /// or answered with another part than asked for): drop it and fetch again.
    struct StartOver: Error {}

    private let feed: UpdateSource.Feed
    private let staging: UpdateStaging
    private let expected: Int64
    private let offset: Int64
    private var record: Record
    private let progress: @Sendable (Int64, Int64) -> Void

    private let lock = NSLock()
    // Guarded by `lock`.
    private var continuation: CheckedContinuation<Void, Error>?
    private var ending: Result<Void, Error>?
    private var handle: FileHandle?
    private var received: Int64 = 0

    private init(feed: UpdateSource.Feed, staging: UpdateStaging, expected: Int64, offset: Int64, record: Record,
                 progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.feed = feed
        self.staging = staging
        self.expected = expected
        self.offset = offset
        self.record = record
        self.progress = progress
    }

    /// Returns once `staging.partial` holds as many bytes as the release says.
    /// Throws `CancellationError` at once when the task is cancelled, the
    /// connection's own error when it drops (the part stays), `StartOver`, or
    /// an `UpdateError` for an answer that can't be the release.
    static func fetch(_ manifest: UpdateManifest, feed: UpdateSource.Feed, staging: UpdateStaging,
                      configuration: URLSessionConfiguration = .ephemeral,
                      progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        var record = Record(sha256: manifest.sha256, size: manifest.size, url: manifest.url.absoluteString, validator: nil)
        var have: Int64 = 0
        if let kept = Record.read(staging.partialRecord), kept.matches(manifest) {
            have = UpdateStaging.size(of: staging.partial)
            record = kept
        }
        if have == Int64(manifest.size) { return }
        if have == 0 || have > Int64(manifest.size) {
            // Nothing to continue. The file first, then the record that says whose it is.
            try? fm.removeItem(at: staging.partialRecord)
            try? fm.removeItem(at: staging.partial)
            have = 0
            record.validator = nil
        }

        var request = URLRequest(url: manifest.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("Porto/\(AppInfo.version) (macOS)", forHTTPHeaderField: "User-Agent")
        // As it is stored, so that offsets are offsets into the file.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if have > 0 {
            request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range")
            if let validator = record.validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        }

        let download = UpdateDownload(feed: feed, staging: staging, expected: Int64(manifest.size), offset: have, record: record, progress: progress)
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if download.begin(continuation) { task.resume() }
            }
        } onCancel: {
            // Cancel stops here and now; whatever the connection still says is ignored.
            download.finish(.failure(CancellationError()))
            task.cancel()
        }
    }

    /// False when the download already ended (cancelled before it began).
    private func begin(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        if let ending {
            lock.unlock()
            continuation.resume(with: ending)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    /// The download's one end: the first call counts.
    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard ending == nil else { lock.unlock(); return }
        ending = result
        let waiting = continuation
        continuation = nil
        try? handle?.close()
        handle = nil
        lock.unlock()
        waiting?.resume(with: result)
    }

    private func stop(_ task: URLSessionTask, _ error: Error) {
        finish(.failure(error))
        task.cancel()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map { UpdateSource.allowsRedirect(to: $0, feed: feed) } == true ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            stop(dataTask, UpdateError.unreadable)
            return completionHandler(.cancel)
        }
        var start: Int64 = 0
        switch http.statusCode {
        case 200:
            break   // the whole file, whatever was asked for
        case 206:
            // "bytes <first>-<last>/<total>": it has to be the rest of this file.
            let range = (http.value(forHTTPHeaderField: "Content-Range") ?? "").dropFirst("bytes ".count)
            let first = range.split(separator: "-").first.flatMap { Int64($0) }
            let total = range.split(separator: "/").last.flatMap { Int64($0) }
            guard offset > 0, first == offset, total == nil || total == expected else {
                stop(dataTask, StartOver())
                return completionHandler(.cancel)
            }
            start = offset
        case 416:
            stop(dataTask, StartOver())
            return completionHandler(.cancel)
        default:
            stop(dataTask, UpdateError.server(http.statusCode))
            return completionHandler(.cancel)
        }
        // A server that says how much is coming has to be sending this release.
        if http.expectedContentLength >= 0, start + http.expectedContentLength != expected {
            stop(dataTask, UpdateError.mismatch)
            return completionHandler(.cancel)
        }

        let fm = FileManager.default
        if start == 0 {
            try? fm.removeItem(at: staging.partialRecord)
            fm.createFile(atPath: staging.partial.path, contents: nil)
        }
        // A strong ETag names these exact bytes; a weak one can't be used to continue.
        let tag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.hasPrefix("W/") ? nil : $0 }
        record.validator = tag ?? http.value(forHTTPHeaderField: "Last-Modified")
        record.write(to: staging.partialRecord)

        guard let handle = try? FileHandle(forWritingTo: staging.partial), (try? handle.seekToEnd()) == UInt64(start) else {
            stop(dataTask, StartOver())
            return completionHandler(.cancel)
        }
        lock.lock()
        let ended = ending != nil
        if !ended {
            self.handle = handle
            received = start
        }
        lock.unlock()
        if ended { try? handle.close() }
        completionHandler(ended ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard ending == nil, let handle else { lock.unlock(); return }
        let wrote: Bool = (try? handle.write(contentsOf: data)) != nil
        received += Int64(data.count)
        let now = received
        lock.unlock()
        guard wrote else { return stop(dataTask, CocoaError(.fileWriteUnknown)) }
        // More than the release holds is not the release.
        guard now <= expected else { return stop(dataTask, UpdateError.mismatch) }
        progress(now, expected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure((error as NSError).code == NSURLErrorCancelled ? CancellationError() : error))
            return
        }
        lock.lock()
        let now = received
        lock.unlock()
        // An answer that ended early without an error is a dropped connection.
        finish(now == expected ? .success(()) : .failure(URLError(.networkConnectionLost)))
    }
}
