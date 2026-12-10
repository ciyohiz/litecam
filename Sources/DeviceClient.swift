import Foundation
import CryptoKit

struct DeviceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 记录仪 CGI 客户端。
/// 请求形如：http://<host>/cgi-bin/<cgi>?&-k=v&-timestamp=<ms>&-signkey=<md5>
struct DeviceClient {
    /// 逆向自 70mai 4.2.0，固定盐值
    static let salt = "73VpsAfdety8FDd0"

    var host: String
    var connectKey: String
    var signEnabled: Bool

    static func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func escape(_ s: String) -> String {
        var cs = CharacterSet.urlQueryAllowed
        cs.remove(charactersIn: "&+=?%# ")
        return s.addingPercentEncoding(withAllowedCharacters: cs) ?? s
    }

    func buildURL(_ cgi: String, _ params: [(String, String)], sign: Bool) -> URL? {
        var q = ""
        for (k, v) in params {
            q += "&-\(k)=\(Self.escape(v))"
        }
        if sign {
            q += "&-timestamp=\(Int(Date().timeIntervalSince1970 * 1000))"
            let key = connectKey.isEmpty ? Self.salt : connectKey
            q += "&-signkey=\(Self.md5(cgi + "?" + q + key))"
        }
        return URL(string: "http://\(host)/cgi-bin/\(cgi)?\(q)")
    }

    struct Reply {
        var json: Any
        var bytes: Int
        var status: Int
    }

    func requestReply(_ cgi: String,
                      _ params: [(String, String)] = [],
                      sign: Bool? = nil,
                      timeout: TimeInterval = 20) async throws -> Reply {
        let useSign = sign ?? signEnabled
        guard let url = buildURL(cgi, params, sign: useSign) else {
            throw DeviceError(message: "URL 构造失败")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw DeviceError(message: "无 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DeviceError(message: "HTTP \(http.statusCode)（\(data.count)B）")
        }
        guard !data.isEmpty else { throw DeviceError(message: "空响应") }

        // 先按原样解析（正常情况：{"ResultCode":"0","Result":[...]}）
        if let obj = try? JSONSerialization.jsonObject(with: data) {
            return Reply(json: obj, bytes: data.count, status: http.statusCode)
        }

        // 兜底：设备偶尔把多个 JSON 对象首尾相接返回 {...}{...}
        var text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("}{") {
            text = "[" + text.replacingOccurrences(of: "}{", with: "},{") + "]"
            if let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                return Reply(json: obj, bytes: data.count, status: http.statusCode)
            }
        }
        throw DeviceError(message: "非 JSON \(data.count)B：\(text.prefix(60))")
    }

    func request(_ cgi: String,
                 _ params: [(String, String)] = [],
                 sign: Bool? = nil,
                 timeout: TimeInterval = 6) async throws -> Any {
        let r = try await requestReply(cgi, params, sign: sign, timeout: timeout)
        return r.json
    }

    /// 从任意 JSON 里按候选 key 取值（大小写不敏感）
    static func value(_ json: Any, _ keys: [String]) -> Any? {
        guard let dict = json as? [String: Any] else { return nil }
        let lower = keys.map { $0.lowercased() }
        for (k, v) in dict {
            if lower.contains(k.lowercased()) { return v }
        }
        return nil
    }

    static func stringValue(_ json: Any, _ keys: [String]) -> String? {
        guard let v = value(json, keys) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    static func intValue(_ json: Any, _ keys: [String]) -> Int64? {
        guard let v = value(json, keys) else { return nil }
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }

    static func doubleValue(_ json: Any, _ keys: [String]) -> Double? {
        guard let v = value(json, keys) else { return nil }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    static func brief(_ json: Any, limit: Int = 220) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            return s.count > limit ? String(s.prefix(limit)) + "…" : s
        }
        let s = String(describing: json)
        return s.count > limit ? String(s.prefix(limit)) + "…" : s
    }

    // MARK: - 诊断

    struct ProbeResult: Identifiable {
        let id = UUID()
        var path: String
        var status: String
        var contentType: String
        var body: String
        var size: String
    }

    /// 原样请求，不做 JSON 解析，用于摸设备到底支持什么
    func probeRaw(_ path: String, timeout: TimeInterval = 4) async -> ProbeResult {
        var req = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = resp as? HTTPURLResponse
            let ct = http?.value(forHTTPHeaderField: "Content-Type") ?? ""
            let text = String(decoding: data.prefix(300), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            return ProbeResult(path: path,
                               status: "\(http?.statusCode ?? -1)",
                               contentType: ct,
                               body: text,
                               size: "\(data.count)B")
        } catch {
            return ProbeResult(path: path, status: "ERR", contentType: "",
                               body: error.localizedDescription, size: "")
        }
    }
}
