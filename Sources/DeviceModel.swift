import Foundation
import Combine

@MainActor
final class DeviceModel: ObservableObject {
    @Published var host: String { didSet { d.set(host, forKey: "host") } }
    @Published var connectKey: String { didSet { d.set(connectKey, forKey: "connectKey") } }
    @Published var signEnabled: Bool { didSet { d.set(signEnabled, forKey: "signEnabled") } }
    @Published var streamPath: String { didSet { d.set(streamPath, forKey: "streamPath") } }

    @Published var status: String = "未连接"
    @Published var connected = false
    @Published var deviceModelText = "-"
    @Published var firmwareText = "-"
    @Published var sdState = "-"
    @Published var log: [String] = []

    private let d = UserDefaults.standard

    init() {
        host = UserDefaults.standard.string(forKey: "host") ?? "192.168.0.1"
        connectKey = UserDefaults.standard.string(forKey: "connectKey") ?? ""
        signEnabled = UserDefaults.standard.object(forKey: "signEnabled") as? Bool ?? true
        streamPath = UserDefaults.standard.string(forKey: "streamPath") ?? "/cgi-bin/liveMJPEG"
    }

    func client(sign: Bool? = nil) -> DeviceClient {
        DeviceClient(host: host, connectKey: connectKey, signEnabled: sign ?? signEnabled)
    }

    func append(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("[\(f.string(from: Date()))] \(s)")
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    /// 依次探测三个常见网关
    func probe() async {
        connected = false
        status = "搜索中…"
        for candidate in ["192.168.0.1", "192.168.1.1", "192.72.1.1"] {
            append("探测 \(candidate)")
            do {
                let c = DeviceClient(host: candidate, connectKey: connectKey, signEnabled: false)
                let json = try await c.request("getdeviceattr.cgi", [], sign: false, timeout: 2.5)
                host = candidate
                connected = true
                status = "已连接 \(candidate)"
                applyDeviceInfo(json)
                append("命中 \(candidate)")
                return
            } catch {
                append("\(candidate) 无响应：\(error.localizedDescription)")
            }
        }
        status = "未找到记录仪（请先连设备 Wi-Fi）"
    }

    func connect() async {
        status = "连接中…"
        do {
            let json = try await client().request("getdeviceattr.cgi", [], timeout: 5)
            connected = true
            status = "已连接 \(host)"
            applyDeviceInfo(json)
            append("设备：\(deviceModelText) 固件 \(firmwareText)")
            await refreshSD()
            append("原始：\(summary(json))")
        } catch {
            connected = false
            status = "失败：\(error.localizedDescription)"
            append("连接失败：\(error.localizedDescription)")
        }
    }

    /// 部分机型需要先做一次授权确认
    func authorize(code: String) async {
        do {
            let json = try await client().request("UserconfirmByBanya.cgi",
                                                  [("value", code)],
                                                  timeout: 6)
            append("Userconfirm: \(summary(json))")
            if let k = DeviceClient.stringValue(json, ["connectKey", "ConnectKey", "key"]) {
                connectKey = k
                append("取得 connectKey：\(k)")
            }
        } catch {
            append("授权失败：\(error.localizedDescription)")
        }
    }

    private func applyDeviceInfo(_ json: Any) {
        let inner = DeviceClient.value(json, ["Result"]) ?? json
        if let m = DeviceClient.stringValue(inner, ["name", "model", "devicemodel", "product", "devtype"]) {
            deviceModelText = m
        }
        if let v = DeviceClient.stringValue(inner, ["softversion", "firmware", "version", "softver"]) {
            firmwareText = v
        }
    }

    /// SD 卡状态（SDNONE = 没插卡）
    func refreshSD() async {
        do {
            let json = try await client(sign: false).request("getsdstate.cgi", [], sign: false)
            let inner = DeviceClient.value(json, ["Result"]) ?? json
            sdState = DeviceClient.stringValue(inner, ["sdstate"]) ?? "-"
            append("SD 状态：\(sdState)")
        } catch {
            append("SD 状态读取失败：\(error.localizedDescription)")
        }
    }

    private func summary(_ json: Any) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            return s.count > 400 ? String(s.prefix(400)) + "…" : s
        }
        return String(describing: json)
    }

    var streamURL: URL? {
        let p = streamPath.hasPrefix("/") ? streamPath : "/" + streamPath
        return URL(string: "http://\(host)\(p)")
    }

    var snapshotURL: URL? {
        URL(string: "http://\(host)/cgi-bin/photo.cgi?&-cmd=capture")
    }
}
