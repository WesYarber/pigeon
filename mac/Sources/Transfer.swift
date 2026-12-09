import Foundation
import SwiftUI

// MARK: - Transfers with progress
// URLSession's async upload/download calls don't report download progress, so
// these run one task each on a delegate. Shared by the Mac app and the iPhone
// app (see ios/project.yml). Progress callbacks are throttled to ~10 a second.

enum HTTP {
    /// Downloads a response body, reporting (received, expected) bytes as it goes.
    static func download(_ req: URLRequest,
                         progress: @escaping @Sendable (_ received: Int64, _ expected: Int64) -> Void) async throws -> (Data, HTTPURLResponse) {
        let d = Downloader(progress)
        let session = URLSession(configuration: .default, delegate: d, delegateQueue: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                d.start(c, session.dataTask(with: req))
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    /// Uploads `data` (or a file), reporting the fraction sent.
    static func upload(_ req: URLRequest, from data: Data,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> (Data, HTTPURLResponse) {
        let (body, resp) = try await URLSession.shared.upload(for: req, from: data, delegate: UploadProgress(progress))
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (body, http)
    }

    static func upload(_ req: URLRequest, fromFile file: URL,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> (Data, HTTPURLResponse) {
        let (body, resp) = try await URLSession.shared.upload(for: req, fromFile: file, delegate: UploadProgress(progress))
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (body, http)
    }
}

/// Tells the relay how much of an item this device has downloaded, so the
/// sender can show it. At most once a second, and never blocks the download.
final class ProgressReporter: @unchecked Sendable {
    private let url: URL
    private let recvToken: String
    private var last = Date.distantPast
    private let lock = NSLock()

    init(itemURL: URL, recvToken: String) {
        url = itemURL.appendingPathComponent("progress")
        self.recvToken = recvToken
    }

    func report(_ received: Int64, of total: Int64) {
        guard total > 0 else { return }
        lock.lock()
        let due = Date().timeIntervalSince(last) >= 1 || received >= total
        if due { last = Date() }
        lock.unlock()
        guard due else { return }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue(recvToken, forHTTPHeaderField: "X-Recv-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"received":\#(received),"total":\#(total)}"#.utf8)
        URLSession.shared.dataTask(with: req).resume()
    }
}

/// "12.3 MB" style sizes for progress lines.
func byteCount(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let report: @Sendable (Double) -> Void
    private var last = Date.distantPast
    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let done = totalBytesSent >= totalBytesExpectedToSend
        guard done || Date().timeIntervalSince(last) >= 0.1 else { return }
        last = Date()
        report(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}

private final class Downloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let progress: @Sendable (Int64, Int64) -> Void
    private var cont: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var data = Data()
    private var response: HTTPURLResponse?
    private var expected: Int64 = -1
    private var last = Date.distantPast
    private let lock = NSLock()

    init(_ progress: @escaping @Sendable (Int64, Int64) -> Void) { self.progress = progress }

    func start(_ c: CheckedContinuation<(Data, HTTPURLResponse), Error>, _ task: URLSessionDataTask) {
        lock.lock(); cont = c; lock.unlock()
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response as? HTTPURLResponse
        expected = response.expectedContentLength
        if expected > 0 && expected < 512 << 20 { data.reserveCapacity(Int(expected)) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        data.append(chunk)
        let n = Int64(data.count)
        if n == expected || Date().timeIntervalSince(last) >= 0.1 {
            last = Date()
            progress(n, expected)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        if let error { c?.resume(throwing: error) }
        else if let response { c?.resume(returning: (data, response)) }
        else { c?.resume(throwing: URLError(.badServerResponse)) }
    }
}

/// One upload or download in progress, for the progress bars.
struct TransferItem: Identifiable, Equatable {
    enum Direction { case up, down }
    /// Smaller items finish too quickly for a progress bar to mean anything.
    static let minimumSize: Int64 = 256 * 1024

    let id: String
    let direction: Direction
    var title: String
    /// Who it's going to (uploads); nil for downloads, whose sender is only known once decrypted.
    var peer: String?
    /// 0…1, or nil while it's being prepared (encrypting, zipping).
    var progress: Double?
    /// Bytes, when known.
    var total: Int64

    var detail: String {
        let verb = direction == .up ? "Uploading" : "Downloading"
        guard let p = progress else { return direction == .up ? "Encrypting…" : "Starting…" }
        guard total > 0 else { return "\(verb) · \(Int(p * 100))%" }
        return "\(verb) · \(byteCount(Int64(p * Double(total)))) of \(byteCount(total))"
    }
}

/// A dimmed icon with a filling pie: how far the other device has downloaded
/// something, drawn over that item's icon. Shared by the Mac and iPhone apps.
struct DownloadPie: View {
    let progress: Double
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22).fill(Color.black.opacity(0.72))
            Circle().stroke(Color.white, lineWidth: max(1.5, size * 0.05))
                .frame(width: size * 0.56, height: size * 0.56)
            // A pie: a circle stroked as thick as its radius, trimmed to the progress.
            Circle().trim(from: 0, to: max(0, min(1, progress)))
                .stroke(Color.white, lineWidth: size * 0.22)
                .rotationEffect(.degrees(-90))
                .frame(width: size * 0.22, height: size * 0.22)
        }
        .frame(width: size, height: size)
        .animation(.linear(duration: 0.4), value: progress)
        .accessibilityLabel("Downloading on the other device, \(Int(progress * 100)) percent")
    }
}
