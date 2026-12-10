import SwiftUI
import AVKit

struct RecFile: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var path: String
    var size: Int64
    var duration: Double
    var time: String

    init?(dict: [String: Any]) {
        func pick(_ keys: [String]) -> Any? {
            let lower = keys.map { $0.lowercased() }
            for (k, v) in dict where lower.contains(k.lowercased()) { return v }
            return nil
        }
        func str(_ keys: [String]) -> String? {
            guard let v = pick(keys) else { return nil }
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return n.stringValue }
            return nil
        }
        let p = str(["path", "filepath", "filePath", "url", "file"])
        let n = str(["name", "filename", "fileName"])
        guard p != nil || n != nil else { return nil }
        path = p ?? ""
        name = n ?? (p! as NSString).lastPathComponent
        size = Int64(str(["size", "filesize", "fileSize"]) ?? "0") ?? 0
        duration = Double(str(["duration", "time_progress", "length"]) ?? "0") ?? 0
        time = str(["time", "starttime", "createtime", "date"]) ?? ""
    }

    var sizeText: String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: size)
    }

    var durationText: String {
        guard duration > 0 else { return "" }
        let s = Int(duration)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct PlayItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct GalleryView: View {
    @EnvironmentObject var device: DeviceModel
    @State private var files: [RecFile] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var isPhoto = false
    @State private var playing: PlayItem?
    @State private var downloading: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading && files.isEmpty {
                    ProgressView("读取列表…")
                } else if files.isEmpty {
                    ContentUnavailableViewCompat(text: errorText ?? "没有文件，点右上角刷新")
                } else {
                    List(files) { f in
                        Button {
                            Task { await downloadAndPlay(f) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(f.name).lineLimit(1)
                                    HStack(spacing: 8) {
                                        if !f.sizeText.isEmpty { Text(f.sizeText) }
                                        if !f.durationText.isEmpty { Text(f.durationText) }
                                        if !f.time.isEmpty { Text(f.time) }
                                    }
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                }
                                Spacer()
                                if downloading == f.name {
                                    ProgressView()
                                } else {
                                    Image(systemName: "play.circle")
                                        .font(.title3)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("录像")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Picker("", selection: $isPhoto) {
                        Text("视频").tag(false)
                        Text("照片").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await load() }
                    } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .refreshable { await load() }
            .sheet(item: $playing) { item in
                VideoPlayer(player: AVPlayer(url: item.url))
                    .ignoresSafeArea()
            }
        }
    }

    private func load() async {
        loading = true
        errorText = nil
        defer { loading = false }

        await device.refreshSD()
        if device.sdState == "SDNONE" || device.sdState == "SDNEEDINSERT" {
            files = []
            errorText = "记录仪没检测到存储卡（\(device.sdState)）。\n插卡并等它识别后再下拉刷新。"
            device.append("列表跳过：SD \(device.sdState)")
            return
        }

        let now = Int(Date().timeIntervalSince1970)
        let type = isPhoto ? "1" : "0"
        let signed = device.signEnabled

        // 不同固件对 cgi 名和参数要求不一样，依次试
        let attempts: [(String, [(String, String)], Bool)] = [
            ("getfilelist.cgi", [("start", "0"), ("end", "\(now)"), ("type", type)], signed),
            ("getfilelist.cgi", [("start", "0"), ("end", "\(now)"), ("type", type)], false),
            ("newgetfilelist.cgi", [("start", "0"), ("end", "\(now)"), ("type", type)], signed),
            ("newgetfilelist.cgi", [("start", "0"), ("end", "\(now)"), ("type", type)], false),
            ("getfilelist.cgi", [], signed),
            ("getfilelist.cgi", [], false)
        ]

        for (cgi, params, sign) in attempts {
            do {
                let json = try await device.client(sign: sign).request(cgi, params, sign: sign)
                let list = parse(json)
                let raw = DeviceClient.brief(json, limit: 160)
                device.append("\(cgi) sign=\(sign) → \(list.count) 条  \(raw)")
                if !list.isEmpty {
                    files = list
                    return
                }
            } catch {
                device.append("\(cgi) sign=\(sign) 失败：\(error.localizedDescription)")
            }
        }

        files = []
        errorText = "接口都返回空（SD 状态 \(device.sdState)）。去「诊断」跑一遍把结果发出来。"
    }

    private func parse(_ json: Any) -> [RecFile] {
        var raw: [[String: Any]] = []
        func scan(_ j: Any) {
            if let arr = j as? [[String: Any]] {
                raw.append(contentsOf: arr)
                return
            }
            guard let d = j as? [String: Any] else { return }
            for key in ["items", "filelist", "fileList", "files", "list", "data"] {
                if let arr = d[key] as? [[String: Any]] {
                    raw.append(contentsOf: arr)
                    return
                }
            }
            for (_, v) in d {
                if let arr = v as? [[String: Any]], !arr.isEmpty {
                    raw.append(contentsOf: arr)
                    return
                }
            }
        }
        if let inner = DeviceClient.value(json, ["Result"]) {
            scan(inner)
        } else {
            scan(json)
        }
        return raw.compactMap { RecFile(dict: $0) }
    }

    private func downloadAndPlay(_ f: RecFile) async {
        if isPhoto { return }
        downloading = f.name
        defer { downloading = nil }
        let urlString: String
        if f.path.hasPrefix("/") {
            urlString = "http://\(device.host)\(f.path)"
        } else if f.path.hasPrefix("http") {
            urlString = f.path
        } else {
            urlString = "http://\(device.host)/sd/\(f.path)"
        }
        guard let url = URL(string: urlString) else { return }
        device.append("下载 \(urlString)")
        do {
            let (tmp, _) = try await URLSession.shared.download(from: url)
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent(f.name.isEmpty ? UUID().uuidString + ".mp4" : f.name)
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
            playing = PlayItem(url: dst)
        } catch {
            device.append("下载失败：\(error.localizedDescription)")
            errorText = "下载失败：\(error.localizedDescription)"
        }
    }
}

/// iOS 16 没有 ContentUnavailableView
struct ContentUnavailableViewCompat: View {
    let text: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "film")
                .font(.system(size: 36))
                .foregroundColor(.gray)
            Text(text)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


