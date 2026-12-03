import Foundation

/// The app's one background URLSession. iOS runs the transfers itself: they go on while Henge is
/// suspended or the screen is locked, and the system launches Henge again to hand over a finished
/// one (HengeAppDelegate forwards that wake-up). Downloads are kept out of `.part` while they run;
/// the session only moves the finished file next to it, so a background wake-up never copies GBs.
final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate {
    static let shared = BackgroundDownloads()
    static var identifier: String {
        (Bundle.main.bundleIdentifier ?? "com.goldenshq.henge") + ".restore-download"
    }

    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        q.name = "Henge background downloads"
        return q
    }()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 48 * 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: cfg, delegate: self, delegateQueue: delegateQueue)
    }()
    private var started = false
    private var jobs: [String: Job] = [:]
    private let completionLock = NSLock()
    private var backgroundCompletion: (() -> Void)?

    private final class Job {
        let part: URL
        var baseline: Int64
        var progress: ((Int64, Int64) -> Void)?
        var continuation: CheckedContinuation<Bool, Error>?
        var task: URLSessionDownloadTask?
        var moved = false
        var partComplete = false
        var failure: Error?
        /// The transfer landed while Henge was hidden: the restore must wait for the user.
        var finishedInBackground = false

        init(part: URL, baseline: Int64) {
            self.part = part
            self.baseline = baseline
        }
    }

    /// Creates (or reconnects to) the session. Called at launch so a transfer that finished while
    /// Henge was not running is delivered and kept.
    func start() {
        guard !started else { return }
        started = true
        _ = session
        HengeLog.log("install", "background downloads ready")
    }

    /// From `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    func handleEvents(for identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.identifier else {
            DispatchQueue.main.async(execute: completionHandler)
            return
        }
        start()
        AppActivity.isActive = false
        completionLock.lock()
        backgroundCompletion = completionHandler
        completionLock.unlock()
        HengeLog.log("install", "background download wake-up")
    }

    /// Starts, or waits for, the transfer of everything past the current `part`.
    /// Returns true when the transfer finished while Henge was in the background.
    func run(url: URL, part: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> Bool {
        start()
        if RangedDownload.hasPending(part) { return false }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Bool, Error>) in
            delegateQueue.addOperation {
                if let job = self.jobs[part.path] {
                    guard job.continuation == nil else {
                        c.resume(throwing: NSError(domain: "Henge", code: 8,
                                                   userInfo: [NSLocalizedDescriptionKey: "This download is already running."]))
                        return
                    }
                    job.progress = progress
                    job.continuation = c
                    if job.moved || job.partComplete { self.finish(job, nil) }
                    return
                }
                let job = Job(part: part, baseline: RangedDownload.size(of: part))
                job.progress = progress
                job.continuation = c
                self.jobs[part.path] = job
                self.attachOrStart(job, url: url)
            }
        }
    }

    /// Cancels a transfer for `part`, if one is running. What was written stays in `.part`.
    func cancel(part: URL) {
        // The task may outlive Henge (the system runs it), so look it up by name too.
        session.getAllTasks { tasks in
            for task in tasks where task.taskDescription == part.path {
                task.cancel()
            }
        }
        delegateQueue.addOperation {
            self.jobs[part.path]?.task?.cancel()
        }
    }

    // MARK: Starting

    private func attachOrStart(_ job: Job, url: URL) {
        session.getAllTasks { tasks in
            self.delegateQueue.addOperation {
                guard self.jobs[job.part.path] === job, job.continuation != nil else { return }
                if let task = tasks.compactMap({ $0 as? URLSessionDownloadTask })
                    .first(where: { $0.taskDescription == job.part.path && $0.state == .running }) {
                    job.task = task
                    job.baseline = RangedDownload.size(of: job.part)
                    let expected = task.countOfBytesExpectedToReceive
                    if expected > 0 { job.progress?(job.baseline, job.baseline + expected) }
                    HengeLog.log("install", "waiting for the background download already running for \(job.part.lastPathComponent)")
                    return
                }
                self.startTask(job, url: url)
            }
        }
    }

    private func startTask(_ job: Job, url: URL) {
        var request = URLRequest(url: url)
        job.baseline = RangedDownload.size(of: job.part)
        if job.baseline > 0 { request.setValue("bytes=\(job.baseline)-", forHTTPHeaderField: "Range") }
        let task = session.downloadTask(with: request)
        task.taskDescription = job.part.path
        job.task = task
        task.resume()
        HengeLog.log("install", "background download of \(url.lastPathComponent) from \(ByteText.string(UInt64(job.baseline)))")
    }

    // MARK: The session's events

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let job = job(for: downloadTask) else { return }
        if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, status == 200, job.baseline > 0 {
            // The server ignored the range: this task is the whole file.
            job.baseline = 0
        }
        let have = job.baseline + totalBytesWritten
        let total = totalBytesExpectedToWrite > 0 ? job.baseline + totalBytesExpectedToWrite : 0
        job.progress?(have, total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let job = job(for: downloadTask) else { return }
        job.finishedInBackground = !AppActivity.isActive
        let http = downloadTask.response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        do {
            switch status {
            case 200:
                let size = RangedDownload.size(of: location)
                if let expected = http?.expectedContentLength, expected > 0, size != expected {
                    throw downloadError("The download ended at \(size) of \(expected) bytes.")
                }
                job.baseline = 0
                _ = try RangedDownload.placePending(from: location, part: job.part, baseline: 0, status: 200)
                job.moved = true
            case 206:
                let range = http?.value(forHTTPHeaderField: "Content-Range") ?? ""
                let (start, end) = parseRange(range)
                guard start == job.baseline else {
                    throw downloadError("Apple's server sent the wrong part of the file.")
                }
                let size = RangedDownload.size(of: location)
                if end >= start, size != end - start + 1 {
                    throw downloadError("The download ended early (\(size) bytes).")
                }
                let total = totalBytes(range)
                if total > 0 && end + 1 < total {
                    throw downloadError("Apple's server sent a shorter range than asked for.")
                }
                _ = try RangedDownload.placePending(from: location, part: job.part, baseline: job.baseline, status: 206)
                job.moved = true
            case 416:
                try? FileManager.default.removeItem(at: location)
                job.partComplete = true
                HengeLog.log("install", "the restore image was already complete")
            default:
                throw downloadError("Apple's server answered \(status).")
            }
            HengeLog.log("install", "background download finished: \(job.part.lastPathComponent)")
        } catch {
            job.failure = error
            try? FileManager.default.removeItem(at: location)
            HengeLog.log("install", "background download failed: \(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let downloadTask = task as? URLSessionDownloadTask,
              let description = task.taskDescription,
              let job = jobs[description] else { return }
        if let failure = job.failure { finish(job, failure); return }
        if job.moved || job.partComplete { finish(job, nil); return }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 416 {
            let total = totalBytes(http.value(forHTTPHeaderField: "Content-Range") ?? "")
            let have = RangedDownload.size(of: job.part)
            if total > 0 && have > total, let h = try? FileHandle(forWritingTo: job.part) {
                try? h.truncate(atOffset: UInt64(total))
                try? h.close()
            }
            if total == 0 || have >= total {
                job.partComplete = true
                finish(job, nil)
                return
            }
        }
        if let error { finish(job, error); return }
        finish(job, downloadError("The download ended without a file."))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        completionLock.lock()
        let handler = backgroundCompletion
        backgroundCompletion = nil
        completionLock.unlock()
        DispatchQueue.main.async { handler?() }
    }

    // MARK: Helpers

    /// The job for a task, or a stand-in for a transfer that outlived Henge. Its bytes are still
    /// moved next to `.part`, so opening Henge later can use them without downloading again.
    private func job(for task: URLSessionTask) -> Job? {
        guard let description = task.taskDescription else { return nil }
        if let job = jobs[description] { return job }
        let part = URL(fileURLWithPath: description)
        let job = Job(part: part, baseline: RangedDownload.size(of: part))
        jobs[description] = job
        HengeLog.log("install", "adopted a background download for \(part.lastPathComponent)")
        return job
    }

    private func finish(_ job: Job, _ error: Error?) {
        guard jobs[job.part.path] === job else { return }
        jobs.removeValue(forKey: job.part.path)
        let c = job.continuation
        job.continuation = nil
        if let error { c?.resume(throwing: error) } else { c?.resume(returning: job.finishedInBackground) }
    }

    private func parseRange(_ value: String) -> (Int64, Int64) {
        let parts = value.split(separator: " ")
        guard parts.count == 2 else { return (-1, -1) }
        let span = parts[1].split(separator: "/")
        guard let first = span.first else { return (-1, -1) }
        let bounds = first.split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else { return (-1, -1) }
        return (start, end)
    }

    private func totalBytes(_ value: String) -> Int64 {
        guard let last = value.split(separator: "/").last, let total = Int64(last) else { return 0 }
        return total
    }

    private func downloadError(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 6, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
