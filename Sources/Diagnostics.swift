import Foundation
import SwiftUI
import UIKit

@MainActor
final class DiagnosticsRunner: ObservableObject {
    @Published var results: [DeviceClient.ProbeResult] = []
    @Published var streamLine: String = "未探测"
    @Published var running = false
    @Published var host = ""

    func run(host: String, connectKey: String) async {
        running = true
        self.host = host
        results = []
        streamLine = "检测中…"

        let c = DeviceClient(host: host, connectKey: connectKey, signEnabled: false)
        let now = Int(Date().timeIntervalSince1970)
        let authSign = DeviceClient.md5("admin" + DeviceClient.salt)

        let paths: [String] = [
            "/cgi-bin/getdeviceattr.cgi",
            "/cgi-bin/getdeviceattr.cgi?&-timestamp=\(now)",
            "/cgi-bin/getsdstate.cgi",
            "/cgi-bin/getfilecount.cgi",
            "/cgi-bin/Config.cgi?action=get&property=Camera.Menu.FWversion",
            "/cgi-bin/Config.cgi?property=Camera.Menu.FWversion",
            "/cgi-bin/Config.cgi?action=get&property=Camera.DBFileNum.normalFront",
            "/cgi-bin/getAllMenu.cgi",
            "/cgi-bin/client.cgi?&-usr=admin&-signkey=\(authSign)",
            "/cgi-bin/getfilelist.cgi?&-start=0&-end=\(now)&-type=0",
            "/cgi-bin/newgetfilelist.cgi?&-start=0&end=\(now)&-type=0",
            "/cgi-bin/photo.cgi",
            "/cgi-bin/liveMJPEG"
        ]

        for p in paths {
            let r = await c.probeRaw(p)
            results.append(r)
        }

        // 流单独探测：只看响应头，拿到 Content-Type 就断开
        if let url = URL(string: "http://\(host)/cgi-bin/liveMJPEG") {
            streamLine = await StreamProbe().run(url)
        }
        running = false
    }

    var report: String {
        var s = "\(host)  \(UIDevice.current.systemVersion)\n"
        for r in results {
            s += "\n\(r.path)\n  status=\(r.status) ct=\(r.contentType) \(r.size)\n  \(r.body)\n"
        }
        s += "\nLIVE: \(streamLine)\n"
        return s
    }
}

/// 只请求响应头就取消，避免 MJPEG 一直挂着
final class StreamProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var cont: CheckedContinuation<String, Never>?
    private var session: URLSession?
    private var finished = false

    func run(_ url: URL) async -> String {
        await withCheckedContinuation { c in
            cont = c
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 8
            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            session = s
            s.dataTask(with: url).resume()
        }
    }

    private func finish(_ text: String) {
        guard !finished else { return }
        finished = true
        cont?.resume(returning: text)
        cont = nil
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let ct = http?.value(forHTTPHeaderField: "Content-Type") ?? ""
        let len = http?.value(forHTTPHeaderField: "Content-Length") ?? "-"
        finish("HTTP \(http?.statusCode ?? -1)  \(ct)  len=\(len)")
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish("ERR \(error?.localizedDescription ?? "unknown")")
    }
}

struct DiagnosticsView: View {
    @EnvironmentObject var device: DeviceModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var runner = DiagnosticsRunner()
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                Section("实时流") {
                    Text(runner.streamLine).font(.system(size: 12, design: .monospaced))
                }
                Section("接口探测") {
                    ForEach(runner.results) { r in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(r.path).font(.system(size: 11, design: .monospaced))
                            HStack(spacing: 8) {
                                Text("status \(r.status)")
                                Text(r.contentType).lineLimit(1)
                                Text(r.size)
                            }
                            .font(.caption2)
                            .foregroundColor(r.status == "200" ? .green : .secondary)
                            Text(r.body)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(3)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("诊断")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = runner.report
                        copied = true
                    }
                }
            }
            .overlay {
                if runner.running {
                    ProgressView("探测中…").padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .task {
                if runner.results.isEmpty {
                    await runner.run(host: device.host, connectKey: device.connectKey)
                }
            }
        }
    }
}
