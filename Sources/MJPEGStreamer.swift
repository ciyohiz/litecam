import Foundation
import UIKit

/// 解析 multipart/x-mixed-replace 的 MJPEG 流，按 JPEG 的 SOI/EOI 切帧
final class MJPEGStreamer: NSObject, ObservableObject {
    @Published var image: UIImage?
    @Published var running = false
    @Published var errorText: String?
    @Published var frameCount = 0

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()

    private let soi = Data([0xFF, 0xD8])
    private let eoi = Data([0xFF, 0xD9])

    func start(url: URL) {
        stop()
        errorText = nil
        image = nil
        frameCount = 0
        buffer.removeAll()

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 86400
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        task = s.dataTask(with: url)
        task?.resume()
        running = true
    }

    func stop() {
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil
        session = nil
        running = false
    }

    deinit { session?.invalidateAndCancel() }
}

extension MJPEGStreamer: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        if buffer.count > 16 * 1024 * 1024 {
            buffer.removeFirst(buffer.count - 8 * 1024 * 1024)
        }

        while true {
            guard let start = buffer.range(of: soi) else {
                if buffer.count > 2 { buffer.removeFirst(buffer.count - 2) }
                return
            }
            if start.lowerBound > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<start.lowerBound)
            }
            guard let end = buffer.range(of: eoi) else { return }
            let jpeg = buffer.subdata(in: buffer.startIndex..<end.upperBound)
            buffer.removeSubrange(buffer.startIndex..<end.upperBound)

            guard let img = UIImage(data: jpeg) else { continue }
            DispatchQueue.main.async {
                self.image = img
                self.frameCount += 1
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        DispatchQueue.main.async {
            self.running = false
            if let e = error, (e as NSError).code != NSURLErrorCancelled {
                self.errorText = e.localizedDescription
            }
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            DispatchQueue.main.async { self.errorText = "HTTP \(http.statusCode)" }
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }
}
