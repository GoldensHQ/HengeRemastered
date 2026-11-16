import Foundation

/// Downloads `url` into the file `part`. The transfer itself runs in a background URLSession
/// (BackgroundDownloads), so iOS carries it on while Henge is hidden or the screen is locked.
/// A transfer that finishes while Henge is not running is moved, whole, next to `part`; the
/// foreground joins the two, which keeps `.part` resumable (#58) even after a force quit.
final class RangedDownload {
    let url: URL
    let part: URL
    /// Bytes in `part` (plus a finished background remainder) and the whole file's size once known.
    private let progress: (Int64, Int64) -> Void

    init(url: URL, part: URL, progress: @escaping (Int64, Int64) -> Void) {
        self.url = url
        self.part = part
        self.progress = progress
    }

    /// Bytes already in a part file, or 0.
    static func size(of part: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    /// Bytes of a finished background transfer waiting to be joined to `part`, or 0.
    static func pendingSize(of part: URL) -> Int64 {
        pendingFile(part).map { size(of: $0.url) } ?? 0
    }

    /// Everything downloaded for `part`, joined or not.
    static func downloaded(of part: URL) -> Int64 { size(of: part) + pendingSize(of: part) }

    /// True when a background transfer has left its bytes next to `part`.
    static func hasPending(_ part: URL) -> Bool { pendingFile(part) != nil }

    /// One attempt: fetches the rest of the file in the background. Returns once that transfer
    /// has finished; its bytes wait next to `part` until `mergePending` joins them. The result is
    /// true when the transfer finished while Henge was hidden, so the restore has to wait.
    func run() async throws -> Bool {
        try await withTaskCancellationHandler {
            try await BackgroundDownloads.shared.run(url: url, part: part, progress: progress)
        } onCancel: {
            BackgroundDownloads.shared.cancel(part: part)
        }
    }

    /// Stops the attempt in progress (what was written stays).
    func cancel() { BackgroundDownloads.shared.cancel(part: part) }

    /// Joins a finished background transfer to `part`, off the main thread. The result is the
    /// whole file. A merge cut short is rolled back to where it started next time.
    /// Returns true when `part` is now the whole file.
    static func mergePending(_ part: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> Bool {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Bool, Error>) in
            DispatchQueue.global(qos: .utility).async {
                do {
                    c.resume(returning: try mergeSync(part, progress: progress))
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
    }

    /// Deletes everything downloaded for `part`, including a finished background remainder.
    static func discardPending(_ part: URL) {
        let fm = FileManager.default
        for pending in pendingFiles(part) { try? fm.removeItem(at: pending.url) }
        try? fm.removeItem(at: mergeStart(part))
        try? fm.removeItem(at: mergeDone(part))
    }

    // MARK: The background remainder

    fileprivate struct Pending {
        let url: URL
        let baseline: Int64
        let status: Int
    }

    /// How a background task names its result: `<part>.download-<baseline>-<http status>`.
    /// The name carries what the merge needs, so a completion lost to a crash is still usable.
    static func placePending(from location: URL, part: URL, baseline: Int64, status: Int) throws -> URL {
        let fm = FileManager.default
        for old in pendingFiles(part) { try? fm.removeItem(at: old.url) }
        try? fm.removeItem(at: mergeStart(part))
        try? fm.removeItem(at: mergeDone(part))
        let name = part.lastPathComponent + ".download-\(baseline)-\(status)"
        let dest = part.deletingLastPathComponent().appendingPathComponent(name)
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: location, to: dest)
        return dest
    }

    fileprivate static func pendingFile(_ part: URL) -> Pending? {
        let all = pendingFiles(part)
        guard !all.isEmpty else { return nil }
        let current = size(of: part)
        if let exact = all.first(where: { $0.status == 200 || $0.baseline == current }) { return exact }
        return all.max { $0.baseline < $1.baseline }
    }

    fileprivate static func pendingFiles(_ part: URL) -> [Pending] {
        let dir = part.deletingLastPathComponent()
        let prefix = part.lastPathComponent + ".download-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let rest = name.dropFirst(prefix.count)
            let bits = rest.split(separator: "-")
            guard bits.count == 2, let baseline = Int64(bits[0]), let status = Int(bits[1]) else { return nil }
            return Pending(url: dir.appendingPathComponent(name), baseline: baseline, status: status)
        }
    }

    private static func mergeStart(_ part: URL) -> URL { URL(fileURLWithPath: part.path + ".merge") }
    private static func mergeDone(_ part: URL) -> URL { URL(fileURLWithPath: part.path + ".merge.done") }

    private static func mergeSync(_ part: URL, progress: (Int64, Int64) -> Void) throws -> Bool {
        let fm = FileManager.default
        let start = mergeStart(part)
        let done = mergeDone(part)

        // A merge that reached the end but was cut before cleaning up: keep its result.
        if fm.fileExists(atPath: done.path) {
            for pending in pendingFiles(part) { try? fm.removeItem(at: pending.url) }
            try? fm.removeItem(at: start)
            try? fm.removeItem(at: done)
            return true
        }
        // A merge cut short may have written a torn tail: go back to where it began.
        if let data = try? Data(contentsOf: start),
           let baseline = Int64(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
            if let h = try? FileHandle(forWritingTo: part) {
                try? h.truncate(atOffset: UInt64(max(baseline, 0)))
                try? h.close()
            }
            try? fm.removeItem(at: start)
        }

        guard let pending = pendingFile(part) else { return false }
        let pendingBytes = size(of: pending.url)
        let current = size(of: part)

        if pending.status == 200 || pending.baseline == 0 {
            // The whole file came down, or there was no prefix to keep: replace.
            try? fm.removeItem(at: part)
            try fm.moveItem(at: pending.url, to: part)
            progress(pendingBytes, pendingBytes)
            return true
        }
        guard pending.baseline == current else {
            // A leftover from a different part cannot be joined: drop it and fetch again.
            for old in pendingFiles(part) { try? fm.removeItem(at: old.url) }
            return false
        }

        let total = current + pendingBytes
        try Data("\(current)".utf8).write(to: start, options: .atomic)
        let dst = try FileHandle(forWritingTo: part)
        let src = try FileHandle(forReadingFrom: pending.url)
        do {
            _ = try dst.seekToEnd()
            var copied: Int64 = 0
            while true {
                guard let chunk = try src.read(upToCount: 8 << 20), !chunk.isEmpty else { break }
                try dst.write(contentsOf: chunk)
                copied += Int64(chunk.count)
                progress(current + copied, total)
            }
            try dst.synchronize()
            try dst.close()
            try src.close()
        } catch {
            try? dst.close()
            try? src.close()
            if let h = try? FileHandle(forWritingTo: part) {
                try? h.truncate(atOffset: UInt64(current))
                try? h.close()
            }
            try? fm.removeItem(at: start)
            throw error
        }

        try Data().write(to: done, options: .atomic)
        // If this fails, the done marker stays and the next merge drops the leftover.
        try fm.removeItem(at: pending.url)
        try? fm.removeItem(at: start)
        try? fm.removeItem(at: done)
        progress(total, total)
        return true
    }
}
