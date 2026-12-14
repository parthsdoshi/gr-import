import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Streams a file into a `.part` file and resumes with an HTTP `Range` request
/// after a drop. If the camera ignores `Range` (answers 200), it restarts from
/// zero; the result is correct either way.
public final class ResumableDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public typealias Progress = @Sendable (_ bytes: Int64, _ total: Int64?) -> Void

    private final class Job {
        let partURL: URL
        let offset: Int64
        var handle: FileHandle?
        var written: Int64
        var total: Int64?
        var status = 0
        var error: Error?
        let progress: Progress?
        var lastReport = Date.distantPast
        let continuation: CheckedContinuation<Int64, Error>
        init(partURL: URL, offset: Int64, progress: Progress?, continuation: CheckedContinuation<Int64, Error>) {
            self.partURL = partURL; self.offset = offset; self.written = offset
            self.progress = progress; self.continuation = continuation
        }
    }

    private var session: URLSession!
    private var jobs: [Int: Job] = [:]
    private let lock = NSLock()
    private let queue = OperationQueue()

    /// - Parameter idleTimeout: seconds without a byte before the transfer counts as dropped.
    public init(idleTimeout: TimeInterval = 15, maxConnections: Int = 4) {
        super.init()
        queue.maxConcurrentOperationCount = 1
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = idleTimeout
        cfg.timeoutIntervalForResource = 6 * 60 * 60
        cfg.httpMaximumConnectionsPerHost = maxConnections
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        #if os(iOS)
        cfg.waitsForConnectivity = false
        cfg.allowsCellularAccess = false
        #endif
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
    }

    deinit { session.invalidateAndCancel() }

    static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Downloads `url` into `partURL`, continuing from whatever is already there.
    /// Returns the final size. Throws `CameraError.unreachable` on a drop (bytes kept).
    public func download(_ url: URL, to partURL: URL, progress: Progress? = nil) async throws -> Int64 {
        let fm = FileManager.default
        if !fm.fileExists(atPath: partURL.path) { fm.createFile(atPath: partURL.path, contents: nil) }
        let offset = Self.fileSize(partURL)
        var req = URLRequest(url: url)
        if offset > 0 { req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: req)
        let result: Int64 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int64, Error>) in
                lock.lock()
                jobs[task.taskIdentifier] = Job(partURL: partURL, offset: offset, progress: progress, continuation: cont)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return result
    }

    private func job(_ task: URLSessionTask) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs[task.taskIdentifier]
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let job = job(dataTask), let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); return
        }
        job.status = http.statusCode
        do {
            switch http.statusCode {
            case 206:
                // Content-Range: bytes START-END/TOTAL
                let cr = http.value(forHTTPHeaderField: "Content-Range") ?? ""
                let (start, total) = Self.parseContentRange(cr)
                if start != job.offset {
                    throw CameraError.badResponse("range start \(start ?? -1) ≠ \(job.offset)")
                }
                job.total = total
                let h = try FileHandle(forWritingTo: job.partURL)
                h.seekToEndOfFile()
                job.handle = h
            case 200:
                // Fresh download (or the server ignored our Range): start over.
                let h = try FileHandle(forWritingTo: job.partURL)
                h.truncateFile(atOffset: 0)
                job.handle = h
                job.written = 0
                job.total = http.expectedContentLength > 0 ? http.expectedContentLength : nil
            case 416:
                // Range not satisfiable: we probably already have everything.
                let (_, total) = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range") ?? "")
                if let total, total == job.offset {
                    job.total = total
                } else {
                    // Corrupt/oversized part: drop it so the retry starts clean.
                    let h = try FileHandle(forWritingTo: job.partURL)
                    h.truncateFile(atOffset: 0)
                    try? h.close()
                    throw CameraError.unreachable("part file reset after 416")
                }
            default:
                throw CameraError.http(status: http.statusCode, body: "")
            }
            completionHandler(.allow)
        } catch {
            job.error = error
            completionHandler(.cancel)
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let job = job(dataTask), let h = job.handle else { return }
        h.write(data)
        job.written += Int64(data.count)
        let now = Date()
        if now.timeIntervalSince(job.lastReport) > 0.1 {
            job.lastReport = now
            job.progress?(job.written, job.total)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let job = jobs.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let job else { return }
        try? job.handle?.synchronize()
        try? job.handle?.close()
        if let e = job.error {
            job.continuation.resume(throwing: e); return
        }
        if let error {
            job.continuation.resume(throwing: CameraError.from(error)); return
        }
        if job.status == 416 {
            job.continuation.resume(returning: job.offset); return
        }
        let size = Self.fileSize(job.partURL)
        if let total = job.total, size != total {
            job.continuation.resume(throwing: CameraError.unreachable("short read \(size)/\(total)")); return
        }
        job.progress?(size, job.total ?? size)
        job.continuation.resume(returning: size)
    }

    static func parseContentRange(_ s: String) -> (start: Int64?, total: Int64?) {
        // "bytes 100-199/1000" or "bytes */1000"
        let parts = s.replacingOccurrences(of: "bytes", with: "").trimmingCharacters(in: .whitespaces).split(separator: "/")
        guard parts.count == 2 else { return (nil, nil) }
        let total = Int64(parts[1])
        let range = parts[0].split(separator: "-")
        let start = range.first.flatMap { Int64($0) }
        return (start, total)
    }
}
