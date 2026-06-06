import Foundation

/// 直接从 HuggingFace 下载单个文件（带进度）。
/// 绕过 qwen3-asr-swift 0.0.19 的 HuggingFaceDownloader——它对 >2GB 大文件会卡住。
final class QwenModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var progressHandler: (@Sendable (Double) -> Void)?
    private var continuation: CheckedContinuation<URL, Error>?

    func download(from url: URL, to dest: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        progressHandler = progress
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let tmp: URL = try await withCheckedThrowingContinuation { cont in
            continuation = cont
            session.downloadTask(with: url).resume()
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // location 在 delegate 返回后即删除，必须同步搬走。
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do { try FileManager.default.moveItem(at: location, to: tmp); continuation?.resume(returning: tmp) }
        catch { continuation?.resume(throwing: error) }
        continuation = nil
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
        if t > 0 { progressHandler?(Double(w) / Double(t)) }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { continuation?.resume(throwing: error); continuation = nil }
    }
}
