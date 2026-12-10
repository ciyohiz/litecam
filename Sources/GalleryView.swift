import SwiftUI
import AVKit

struct RecFile: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var dir: String
    var size: Int64
    var duration: Double
    var detail: String

    init?(dict: [String: Any]) {
        func str(_ keys: [String]) -> String? {
            let lower = keys.map { $0.lowercased() }
            for (k, v) in dict where lower.contains(k.lowercased()) {
                if let s = v as? String { return s }
                if let n = v as? NSNumber { return n.stringValue }
            }
            return nil
        }
        guard let n = str(["name"]), !n.isEmpty else { return nil }
        name = n
        dir = str(["path"]) ?? ""
        size = Int64(str(["size"]) ?? "0") ?? 0
        // duration 单位是毫秒
        duration = (Double(str(["duration"]) ?? "0") ?? 0) / 1000.0
        let w = str(["width"]) ?? ""
        let h = str(["height"]) ?? ""
        let codec = (str(["videoencode"]) ?? "").uppercased()
        let fps = str(["fps"]).map { "\($0)fps" } ?? ""
        let dim = (w.isEmpty || h.isEmpty) ? "" : "\(w)x\(h)"
        detail = [dim, codec, fps].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var sizeText: String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: size)
    }

    var durationText: String {
        guard duration > 0 else { return "" }
        // 实测该固件的 duration 单位是厘秒（11300 = 113 秒），不是毫秒
        let s = Int(duration / 100)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 文件名形如 NO20261210-201815-001330F
    var timeText: String {
        let parts = name.components(separatedBy: "-")
        guard parts.count >= 2, parts[0].count >= 10 else { return name }
        let d = String(parts[0].suffix(8))
        let t = parts[1]
        guard d.count == 8, t.count >= 6 else { return name }
        let idx = d.index(d.startIndex, offsetBy: 4)
        return "\(d[d.startIndex..<idx])/\(d[idx...]) \(t.prefix(2)):\(t.dropFirst(2).prefix(2))"
    }

    func url(host: String) -> URL? {
        var p = dir
        if !p.hasPrefix("/") { p = "/" + p }
        if !p.hasSuffix("/") { p += "/" }
        return URL(string: "http://\(host)\(p)\(name)")
    }

    /// 加一次性 query，避免 AVPlayer 复用缓存里的旧 moov
    func liveURL(host: String, token: Int) -> URL? {
        guard let base = url(host: host)?.absoluteString else { return nil }
        return URL(string: base + "?t=\(token)")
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
    @State private var debug = ""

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
                            guard let u = f.url(host: device.host) else { return }
                            device.append("播放 \(u.lastPathComponent)")
                            playing = PlayItem(url: u)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.timeText).font(.body)
                                    HStack(spacing: 8) {
                                        Text(f.durationText)
                                        Text(f.sizeText)
                                        Text(f.detail)
                                    }
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    Text(f.name)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(.secondary.opacity(0.7))
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "play.circle").font(.title3)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .safeAreaInset(edge: .bottom) {
                        if !debug.isEmpty {
                            Text(debug)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(.thinMaterial)
                        }
                    }
                }
            }
            .navigationTitle(files.isEmpty ? "录像" : "录像 \(files.count)")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Picker("", selection: $isPhoto) {
                        Text("视频").tag(false)
                        Text("照片").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                    .onChange(of: isPhoto) { _ in
                        Task { await load() }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await load() }
                    } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .refreshable { await load() }
            .sheet(item: $playing) { item in
                NavigationStack {
                    VideoPlayer(player: AVPlayer(url: item.url))
                        .ignoresSafeArea()
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("关闭") { playing = nil }
                            }
                        }
                }
            }
            .task {
                if files.isEmpty { await load() }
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
            errorText = "记录仪没检测到存储卡（\(device.sdState)）。\n插卡并等它识别后再刷新。"
            device.append("列表跳过：SD \(device.sdState)")
            return
        }

        // 实测：视频 type=0，照片 type=3（目录 mnt/sd/Photo/Front/*.JPG）；
        // type=1/2 在本固件上返回空数组，保留作为其他机型的兜底。
        let types = isPhoto ? ["3", "1", "2"] : ["0"]
        do {
            var list: [RecFile] = []
            var lastRep: DeviceClient.Reply?
            var usedType = types[0]
            for t in types {
                let rep = try await device.client(sign: false)
                    .requestReply("getfilelist.cgi",
                                  [("start", "0"), ("end", "9999"), ("type", t)],
                                  sign: false,
                                  timeout: 25)
                lastRep = rep
                let l = parse(rep.json).sorted { $0.name > $1.name }
                if !l.isEmpty { list = l; usedType = t; break }
            }
            guard let rep = lastRep else { return }
            debug = "HTTP \(rep.status) · \(rep.bytes)B · \(list.count) 条"
            device.append("列表 type=\(usedType) → \(list.count) 条 / \(rep.bytes)B")
            files = list
            if list.isEmpty {
                errorText = "设备返回 0 条（\(rep.bytes)B）\n\(DeviceClient.brief(rep.json, limit: 200))"
            }
        } catch {
            files = []
            errorText = "读取失败：\(error.localizedDescription)\n主机 \(device.host)，请确认手机连的是记录仪 Wi-Fi"
            device.append("列表失败：\(error.localizedDescription)")
        }
    }

    private func parse(_ json: Any) -> [RecFile] {
        // 兼容三种形状：{"Result":[...]} / {"Result":{"Result":[...]}} / [[{"Result":[...]}]]
        if let arr = json as? [[String: Any]] {
            var out: [RecFile] = []
            for d in arr {
                out += parse(d)
            }
            return out
        }
        guard let dict = json as? [String: Any] else { return [] }
        let inner = DeviceClient.value(dict, ["Result"]) ?? dict
        if let arr = inner as? [[String: Any]] {
            let direct = arr.compactMap { RecFile(dict: $0) }
            if !direct.isEmpty { return direct }
            var out: [RecFile] = []
            for d in arr { out += parse(d) }
            return out
        }
        if let d = inner as? [String: Any] {
            for (_, v) in d {
                if let arr = v as? [[String: Any]] {
                    let direct = arr.compactMap { RecFile(dict: $0) }
                    if !direct.isEmpty { return direct }
                }
            }
        }
        return []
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
