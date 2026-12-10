import Foundation
import Network
import AVFoundation
import CoreMedia

/// 极简 RTSP 客户端：TCP 交织 RTP + H.264/H.265 解包 + AVSampleBufferDisplayLayer 渲染
final class RTSPClient: NSObject, ObservableObject {
    let layer = AVSampleBufferDisplayLayer()

    @Published var status = "未连接"
    @Published var errorText: String?
    @Published var activePath = "-"
    @Published var videoInfo = "-"
    @Published var fps = 0
    @Published var running = false
    @Published var log: [String] = []

    private let queue = DispatchQueue(label: "litect.rtsp")
    private var conn: NWConnection?
    private var rx = Data()
    private var cseq = 0
    private var pending: (Int, (Int, String) -> Void)?
    private var baseURL = ""
    private var sessionID = ""
    private var isH265 = false
    private var runningFlag = false

    // 参数集
    private var paramSets: [Int: Data] = [:]
    private var format: CMFormatDescription?

    // 解包缓冲
    private var fuBuffer = Data()
    private var auBuffer = Data()
    private var auSize = 0
    private var gotKeyframe = false
    private var frames = 0
    private var fpsMark = Date()
    private var resText = "-"
    private var lastTs: UInt32 = 0

    // MARK: - 对外接口

    func start(host: String) {
        stop()
        log.removeAll()
        errorText = nil
        running = true
        runningFlag = true
        status = "连接 \(host):554…"
        note("连接 \(host):554")
        layer.videoGravity = .resizeAspect

        let c = NWConnection(host: NWEndpoint.Host(host), port: 554, using: .tcp)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self, self.runningFlag else { return }
            switch st {
            case .ready:
                self.note("TCP 就绪")
                self.tryPath(host: host, paths: ["/liveRTSP/av1", "/liveRTSP/av2", "/liveRTSP/av4",
                                                 "/liveRTSP/v1", "/liveRTSP/av3", "/livestream/12"])
            case .failed(let e):
                self.fail("TCP 失败：\(e.localizedDescription)")
            case .waiting(let e):
                self.note("等待：\(e.localizedDescription)")
            default:
                break
            }
        }
        c.start(queue: queue)
        receiveLoop()
    }

    func stop() {
        runningFlag = false
        running = false
        pending = nil
        rx.removeAll()
        conn?.cancel()
        conn = nil
        sessionID = ""
        paramSets.removeAll()
        format = nil
        fuBuffer.removeAll()
        auBuffer.removeAll()
        auSize = 0
        gotKeyframe = false
        status = "已停止"
    }

    private func setStatus(_ s: String) {
        DispatchQueue.main.async { self.status = s }
    }

    private func note(_ s: String) {
        DispatchQueue.main.async {
            self.log.append(s)
            if self.log.count > 80 { self.log.removeFirst(self.log.count - 80) }
        }
    }

    private func fail(_ s: String) {
        DispatchQueue.main.async {
            self.errorText = s
            self.status = s
            self.running = false
        }
        note(s)
        runningFlag = false
        conn?.cancel()
    }

    // MARK: - RTSP 握手

    private func tryPath(host: String, paths: [String]) {
        guard runningFlag else { return }
        guard let p = paths.first else { fail("所有 RTSP 路径都无响应") ; return }
        DispatchQueue.main.async { self.activePath = p }
        setStatus("DESCRIBE \(p)")
        note("DESCRIBE \(p)")
        describe(path: p, host: host) { [weak self] code, sdp in
            guard let self, self.runningFlag else { return }
            if code == 200, !sdp.isEmpty {
                if self.parseSDP(sdp) {
                    self.setup()
                } else {
                    self.note("SDP 解析失败")
                    self.tryPath(host: host, paths: Array(paths.dropFirst()))
                }
            } else {
                self.note("\(p) → \(code)")
                self.tryPath(host: host, paths: Array(paths.dropFirst()))
            }
        }
    }

    private func describe(path: String, host: String, done: @escaping (Int, String) -> Void) {
        baseURL = "rtsp://\(host):554\(path)"
        request("DESCRIBE \(baseURL) RTSP/1.0\r\nAccept: application/sdp\r\n", done)
    }

    private func request(_ head: String, _ done: @escaping (Int, String) -> Void) {
        cseq += 1
        let body = head + "CSeq: \(cseq)\r\nUser-Agent: LiteCam/1.2\r\n\r\n"
        pending = (cseq, done)
        guard let d = body.data(using: .utf8), let c = conn else {
            done(-1, "")
            return
        }
        c.send(content: d, completion: .contentProcessed { _ in })
    }

    private func setup() {
        var control = trackControl
        if control.isEmpty { control = "" }
        let trackURL: String
        if control.lowercased().hasPrefix("rtsp://") {
            trackURL = control
        } else if control.isEmpty {
            trackURL = baseURL
        } else {
            trackURL = baseURL.hasSuffix("/") ? baseURL + control : baseURL + "/" + control
        }
        setStatus("SETUP")
        note("SETUP \(trackURL)")
        request("SETUP \(trackURL) RTSP/1.0\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n",
                { [weak self] code, head in
            guard let self, self.runningFlag else { return }
            if code != 200 {
                self.fail("SETUP 失败 \(code)")
                return
            }
            if let s = self.headerValue(head, "session") {
                self.sessionID = s.split(separator: ";").first.map { String($0) } ?? s
            }
            self.play()
        })
    }

    private func play() {
        setStatus("PLAY")
        note("PLAY session=\(sessionID)")
        request("PLAY \(baseURL) RTSP/1.0\r\nSession: \(sessionID)\r\nRange: npt=0.000-\r\n",
                { [weak self] code, _ in
            guard let self, self.runningFlag else { return }
            if code != 200 {
                self.fail("PLAY 失败 \(code)")
                return
            }
            DispatchQueue.main.async {
                self.status = "播放中 \(self.activePath)"
                self.running = true
            }
            self.note("播放中")
        })
    }

    private var trackControl = ""

    // MARK: - SDP

    private func parseSDP(_ sdp: String) -> Bool {
        let lines = sdp.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var payloadType = "96"
        var codec = ""
        var fmtp = ""
        trackControl = ""

        for l in lines {
            if l.hasPrefix("m=video") {
                let parts = l.components(separatedBy: " ")
                if let last = parts.last { payloadType = last }
            } else if l.hasPrefix("a=rtpmap:") {
                let v = String(l.dropFirst("a=rtpmap:".count))
                let seg = v.components(separatedBy: " ")
                if seg.count >= 2, seg[0] == payloadType {
                    codec = seg[1].uppercased()
                }
            } else if l.hasPrefix("a=fmtp:") {
                let v = String(l.dropFirst("a=fmtp:".count))
                if v.hasPrefix(payloadType + " ") || v.hasPrefix(payloadType) {
                    fmtp = v
                }
            } else if l.hasPrefix("a=control:") {
                trackControl = String(l.dropFirst("a=control:".count))
            }
        }

        isH265 = codec.contains("H265") || codec.contains("HEVC")
        let codecName = isH265 ? "H.265" : "H.264"
        DispatchQueue.main.async { self.videoInfo = codecName }

        // 参数集
        if let range = fmtp.range(of: "sprop-") {
            let sprop = String(fmtp[range.lowerBound...])
            for item in sprop.components(separatedBy: ";") {
                let kv = item.components(separatedBy: "=")
                guard kv.count == 2 else { continue }
                let key = kv[0].trimmingCharacters(in: .whitespaces)
                let val = kv[1].trimmingCharacters(in: .whitespaces)
                switch key {
                case "sprop-parameter-sets":
                    for part in val.split(separator: ",") {
                        guard let d = Data(base64Encoded: String(part)) else { continue }
                        let nalType = isH265 ? Int((d.first ?? 0) >> 1) & 0x3F : Int((d.first ?? 0) & 0x1F)
                        paramSets[nalType] = d
                    }
                case "sprop-vps":
                    if let d = Data(base64Encoded: val) { paramSets[32] = d }
                case "sprop-sps":
                    if let d = Data(base64Encoded: val) { paramSets[33] = d }
                case "sprop-pps":
                    if let d = Data(base64Encoded: val) { paramSets[34] = d }
                default:
                    break
                }
            }
            rebuildFormat()
        } else {
            note("SDP 无 sprop，从码流里取参数集")
        }
        note("SDP: \(codecName) control=\(trackControl)")
        return !codec.isEmpty
    }

    private func rebuildFormat() {
        let sets: [Data]
        if isH265 {
            guard let v = paramSets[32], let s = paramSets[33], let pp = paramSets[34] else { return }
            sets = [v, s, pp]
        } else {
            guard let s = paramSets[7], let pp = paramSets[8] else { return }
            sets = [s, pp]
        }
        let storage = sets.map { UnsafeMutablePointer<UInt8>.allocate(capacity: $0.count) }
        for (i, s) in sets.enumerated() {
            s.copyBytes(to: storage[i], count: s.count)
        }
        defer { storage.forEach { $0.deallocate() } }
        let ptrs = storage.map { UnsafePointer<UInt8>($0) }
        var sizes = sets.map { $0.count }
        var f: CMFormatDescription?

        if isH265 {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                                                               parameterSetCount: ptrs.count,
                                                               parameterSetPointers: ptrs,
                                                               parameterSetSizes: &sizes,
                                                               nalUnitHeaderLength: 4,
                                                               extensions: nil,
                                                               formatDescriptionOut: &f)
        } else {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                                                               parameterSetCount: ptrs.count,
                                                               parameterSetPointers: ptrs,
                                                               parameterSetSizes: &sizes,
                                                               nalUnitHeaderLength: 4,
                                                               formatDescriptionOut: &f)
        }
        if let f {
            format = f
            let dim = CMVideoFormatDescriptionGetDimensions(f)
            DispatchQueue.main.async { self.resText = "\(dim.width)x\(dim.height)" }
            note("分辨率 \(dim.width)x\(dim.height)")
        }
    }

    // MARK: - 接收

    private func receiveLoop() {
        guard runningFlag, let c = conn else { return }
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, self.runningFlag else { return }
            if let d = data, !d.isEmpty {
                self.rx.append(d)
                self.drain()
            }
            if let e = error {
                self.fail("接收错误：\(e.localizedDescription)")
                return
            }
            if done {
                self.note("连接被关闭")
                return
            }
            self.receiveLoop()
        }
    }

    private func drain() {
        while runningFlag {
            guard !rx.isEmpty else { return }
            if rx[rx.startIndex] == 0x24 {          // '$' 交织帧
                guard rx.count >= 4 else { return }
                let i = rx.startIndex
                let len = Int(rx[i + 2]) << 8 | Int(rx[i + 3])
                guard rx.count >= 4 + len else { return }
                let pkt = rx.subdata(in: i + 4..<i + 4 + len)
                rx = Data(rx.dropFirst(4 + len))
                handleRTP(pkt)
                continue
            }
            let sep = Data("\r\n\r\n".utf8)
            guard let r = rx.range(of: sep) else { return }
            let head = String(decoding: rx.subdata(in: rx.startIndex..<r.lowerBound), as: UTF8.self)
            let clen = Int(headerValue(head, "content-length") ?? "0") ?? 0
            let total = r.upperBound + clen
            guard total <= rx.endIndex else { return }
            let body = rx.subdata(in: r.upperBound..<total)
            rx = Data(rx.dropFirst(rx.startIndex.distance(to: total)))

            let first = head.components(separatedBy: "\r\n").first ?? ""
            let code = statusCode(first)
            let cseqStr = headerValue(head, "cseq") ?? ""
            let gotCseq = Int(cseqStr.trimmingCharacters(in: .whitespaces)) ?? -1
            if let p = pending, p.0 == gotCseq {
                pending = nil
                p.1(code, String(decoding: body, as: UTF8.self))
            }
        }
    }

    private func statusCode(_ line: String) -> Int {
        let parts = line.components(separatedBy: " ")
        if parts.count >= 2, let c = Int(parts[1]) { return c }
        return -1
    }

    private func headerValue(_ head: String, _ name: String) -> String? {
        for l in head.components(separatedBy: "\r\n") {
            let kv = l.components(separatedBy: ":")
            if kv.count >= 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == name {
                return kv.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: - RTP

    private func handleRTP(_ pkt: Data) {
        guard pkt.count > 12 else { return }
        let i = pkt.startIndex
        let marker = (pkt[i + 1] & 0x80) != 0
        let ts = (UInt32(pkt[i + 4]) << 24) | (UInt32(pkt[i + 5]) << 16) | (UInt32(pkt[i + 6]) << 8) | UInt32(pkt[i + 7])
        var off = 12 + Int(pkt[i] & 0x0F) * 4
        if (pkt[i] & 0x10) != 0, off + 4 <= pkt.count {
            let extLen = Int(pkt[i + off + 2]) << 8 | Int(pkt[i + off + 3])
            off += 4 + extLen * 4
        }
        guard off < pkt.count else { return }
        let payload = pkt.subdata(in: i + off..<pkt.endIndex)
        if ts != lastTs {
            if auSize > 0 { flushAU(lastTs) }
            lastTs = ts
        }
        if isH265 { depackH265(payload) } else { depackH264(payload) }
        if marker && auSize > 0 { flushAU(ts) }
    }

    private func appendNAL(_ nal: Data) {
        guard let first = nal.first else { return }
        if isH265 {
            let t = Int((first >> 1) & 0x3F)
            if t == 32 || t == 33 || t == 34 {
                paramSets[t] = nal
                if format == nil { rebuildFormat() }
            }
            if t >= 16 && t <= 21 { gotKeyframe = true }
        } else {
            let t = Int(first & 0x1F)
            if t == 7 || t == 8 {
                paramSets[t] = nal
                if format == nil { rebuildFormat() }
            }
            if t == 5 { gotKeyframe = true }
        }
        var len = UInt32(nal.count).bigEndian
        auBuffer.append(Data(bytes: &len, count: 4))
        auBuffer.append(nal)
        auSize += 1
    }

    private func depackH264(_ p: Data) {
        guard let b0 = p.first else { return }
        let t = Int(b0 & 0x1F)
        let i = p.startIndex
        if t >= 1 && t <= 23 {
            appendNAL(p)
        } else if t == 24 {
            var k = i + 1
            while k + 2 <= p.endIndex {
                let sz = Int(p[k]) << 8 | Int(p[k + 1])
                k += 2
                if k + sz > p.endIndex { break }
                appendNAL(p.subdata(in: k..<k + sz))
                k += sz
            }
        } else if t == 28 {
            guard p.count > 2 else { return }
            let b1 = p[i + 1]
            let start = (b1 & 0x80) != 0
            let end = (b1 & 0x40) != 0
            let hdr = (b0 & 0xE0) | (b1 & 0x1F)
            if start { fuBuffer = Data([hdr]) }
            fuBuffer.append(p.subdata(in: i + 2..<p.endIndex))
            if end {
                let nal = fuBuffer
                fuBuffer = Data()
                appendNAL(nal)
            }
        }
    }

    private func depackH265(_ p: Data) {
        guard p.count > 2 else { return }
        let i = p.startIndex
        let b0 = p[i]
        let t = Int((b0 >> 1) & 0x3F)
        if t <= 47 {
            appendNAL(p)
        } else if t == 48 {
            var k = i + 2
            while k + 2 <= p.endIndex {
                let sz = Int(p[k]) << 8 | Int(p[k + 1])
                k += 2
                if k + sz > p.endIndex { break }
                appendNAL(p.subdata(in: k..<k + sz))
                k += sz
            }
        } else if t == 49 {
            let b1 = p[i + 1]
            let b2 = p[i + 2]
            let start = (b2 & 0x80) != 0
            let end = (b2 & 0x40) != 0
            let fuType = b2 & 0x3F
            if start {
                fuBuffer = Data([(b0 & 0x81) | (fuType << 1), b1])
            }
            fuBuffer.append(p.subdata(in: i + 3..<p.endIndex))
            if end {
                let nal = fuBuffer
                fuBuffer = Data()
                appendNAL(nal)
            }
        }
    }

    private func flushAU(_ ts: UInt32) {
        defer {
            auBuffer = Data()
            auSize = 0
        }
        guard auSize > 0, gotKeyframe, let fmt = format, !auBuffer.isEmpty else { return }

        let len = auBuffer.count
        let mem = malloc(len)
        guard let mem else { return }
        auBuffer.copyBytes(to: mem.assumingMemoryBound(to: UInt8.self), count: len)

        var bb: CMBlockBuffer?
        let st = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                    memoryBlock: mem,
                                                    blockLength: len,
                                                    blockAllocator: kCFAllocatorMalloc,
                                                    customBlockSource: nil,
                                                    offsetToData: 0,
                                                    dataLength: len,
                                                    flags: 0,
                                                    blockBufferOut: &bb)
        guard st == noErr, let bb else { free(mem); return }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(ts), timescale: 90000),
                                        decodeTimeStamp: .invalid)
        var size = len
        var sb: CMSampleBuffer?
        let st2 = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                            dataBuffer: bb,
                                            formatDescription: fmt,
                                            sampleCount: 1,
                                            sampleTimingEntryCount: 1,
                                            sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1,
                                            sampleSizeArray: &size,
                                            sampleBufferOut: &sb)
        guard st2 == noErr, let sb else { return }
        CMSetAttachment(sb, key: kCMSampleAttachmentKey_DisplayImmediately,
                        value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)

        DispatchQueue.main.async {
            if self.layer.status == .failed { self.layer.flush() }
            self.layer.enqueue(sb)
            self.frames += 1
            let now = Date()
            if now.timeIntervalSince(self.fpsMark) >= 1 {
                self.fps = self.frames
                self.frames = 0
                self.fpsMark = now
                self.videoInfo = "\(self.isH265 ? "H.265" : "H.264") \(self.resText) \(self.fps)fps"
            }
        }
    }
}
