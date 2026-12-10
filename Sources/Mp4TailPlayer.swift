import Foundation
import AVFoundation
import CoreMedia
import UIKit

/// 直接从记录仪正在写的 MP4 里按帧取数，喂给 AVSampleBufferDisplayLayer 连续播放。
///
/// 依据（本机实测）：文件头是 ftyp+moov，moov 随写入实时更新，样本表（stsz/stco/stss）
/// 始终覆盖到当前写指针；mdat 里的样本是 4 字节长度前缀的 NAL，可直接当 AVCC 数据用。
/// 所以每 0.4 秒重取一次文件头刷新样本表，把新增的样本按时间戳喂给显示层即可，
/// 无需 seek、无需换 player，画面连续，落后约 1~3 秒。
@MainActor
final class Mp4TailPlayer: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status = "待开始"
    @Published private(set) var fps: Int = 0
    @Published private(set) var resText = "-"
    @Published private(set) var behind: Double = 0
    @Published private(set) var log: [String] = []

    let layer = AVSampleBufferDisplayLayer()

    private var task: Task<Void, Never>?
    private var host = ""
    private var client: DeviceClient?
    private var frames = 0
    private var fpsMark = Date()
    private var sessionBase: Double = 0     // 已喂过的时间，秒

    // 节拍器：读到的帧先进缓冲，再由 30fps 定时器逐帧送出，
    // 避免"设备一秒一小块 → 一秒钟内把 30 帧瞬间放完"的快进。
    private var pending: [(Data, CMVideoFormatDescription, Int64)] = []
    private var feedTimer: DispatchSourceTimer?
    private var ptsNext: Int64 = 0
    private var stalledSeconds: Double = 0
    private var lastFetchMs: Int = 0
    private var maxGap: Double = 0
    private var gapMark = Date()

    private let timescale: Int32 = 30000
    private let frameDur: Int64 = 1000       // 30000 / 30
    private let bufferCap = 60               // 最多缓冲 2 秒

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    func start(client: DeviceClient, host: String) {
        guard !running else { return }
        self.client = client
        self.host = host
        running = true
        frames = 0
        fps = 0
        sessionBase = 0
        log.removeAll()
        status = "启动中…"
        startPacer()
        task = Task { [weak self] in
            await self?.run()
        }
    }

    func stop() {
        running = false
        task?.cancel()
        task = nil
        stopPacer()
        layer.flush()
        status = "已停止"
    }

    // MARK: - 节拍器

    private func startPacer() {
        pending.removeAll()
        ptsNext = 0
        stalledSeconds = 0
        feedTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: 1.0 / 30.0, leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            guard !self.pending.isEmpty else {
                self.stalledSeconds += 1.0 / 30.0
                if self.stalledSeconds > self.maxGap { self.maxGap = self.stalledSeconds }
                return
            }
            let item = self.pending.removeFirst()
            self.enqueue(item.0, fmt: item.1, pts: self.ptsNext, dur: self.frameDur)
            self.ptsNext += self.frameDur
            self.sessionBase = Double(self.ptsNext) / Double(self.timescale)
            self.stalledSeconds = 0
        }
        t.resume()
        feedTimer = t
    }

    private func stopPacer() {
        feedTimer?.cancel()
        feedTimer = nil
        pending.removeAll()
    }

    // MARK: - 主循环

    private func run() async {
        var currentName = ""
        var parser = MoovParser()
        var fedIndex = 0
        var lastSize = 0
        var staleTicks = 0
        var lastHeadFetch = Date.distantPast
        var headWindow = 98303

        while running && !Task.isCancelled {
            // 1. 取正在录制的那一条
            guard let file = await activeFile() else {
                status = "取不到正在录制的文件"
                await sleep(1.2)
                continue
            }
            if file.name != currentName {
                if !currentName.isEmpty { note("切换文件 \(file.name)") }
                currentName = file.name
                parser = MoovParser()
                fedIndex = 0
                lastSize = 0
                staleTicks = 0
                lastHeadFetch = .distantPast
                pending.removeAll()
                status = "接入 \(file.name)"
            }
            guard let mediaURL = file.url(host: host) else { await sleep(1.0); continue }
            let size = Int(file.size)

            // 2. 重建样本表：只在"手上没有可喂的样本"时才重读头，且至少间隔 0.9 秒，
            //    避免每 0.4 秒拉 96~512KB 头把单线程 thttpd 压死。
            let idle = parser.samples.isEmpty || fedIndex >= parser.samples.count
            let sinceHead = Date().timeIntervalSince(lastHeadFetch)
            if idle && sinceHead > 0.9 || sinceHead > 3.0 {
                lastHeadFetch = Date()
                if let head = await range(mediaURL, 0, headWindow), !head.isEmpty {
                    var p = MoovParser()
                    if p.parse(head) {
                        parser = p
                        if resText == "-" { resText = p.resText }
                        // 样本表没覆盖到文件末尾，说明头窗口不够，放大重试
                        if let last = parser.samples.last {
                            let covered = last.offset + last.size
                            if size - covered > 8_000_000, headWindow < 262143 {
                                headWindow = min(262143, headWindow * 2)
                                lastHeadFetch = .distantPast
                            }
                        }
                    } else if parser.samples.isEmpty {
                        note("moov 解析失败（\(head.count)B）")
                        if headWindow < 262143 { headWindow = min(262143, headWindow * 2) }
                        await sleep(0.6)
                        continue
                    }
                }
            }

            // 3. 首次接入：从最后一个关键帧开始，最多回退 1.2 秒
            if fedIndex == 0 && !parser.samples.isEmpty {
                let fps0 = max(1, parser.fps)
                let back = Int(Double(fps0) * 1.2)
                var idx = parser.samples.count - back
                if idx < 0 { idx = 0 }
                idx = parser.keyframeIndex(atOrBefore: idx)
                fedIndex = idx
                note("从第 \(idx)/\(parser.samples.count) 帧开始 · \(parser.codecName) \(parser.resText)")
                status = "播放中"
            }

            // 4. 取新增样本并喂给显示层
            let count = parser.samples.count

            // 4a. 断流追赶：缓冲空了超过 2 秒、且后面还积着一堆没喂的样本，
            //     就别一帧帧补了 —— 直接跳到最近 1 秒的关键帧，画面立刻跟上。
            if pending.isEmpty && stalledSeconds > 2.0 && count > fedIndex + parser.fps {
                let target = count - parser.fps
                let k = max(parser.keyframeIndex(atOrBefore: target), fedIndex)
                note("空档 \(String(format: "%.1f", stalledSeconds))s，跳到第 \(k)/\(count) 帧追赶")
                fedIndex = k
                layer.flush()
            }

            if count > fedIndex {
                let first = parser.samples[fedIndex]
                let last = parser.samples[count - 1]
                let start = first.offset
                let end = last.offset + last.size - 1
                if end < size {
                    let tFetch = Date()
                    if let chunk = await range(mediaURL, start, end) {
                        lastFetchMs = Int(Date().timeIntervalSince(tFetch) * 1000)
                        var fed = 0
                        while fedIndex < count {
                            let s = parser.samples[fedIndex]
                            let rel = s.offset - start
                            guard rel >= 0, rel + s.size <= chunk.count else { break }
                            let data = chunk.subdata(in: rel..<(rel + s.size))
                            if let fmt = parser.format, !data.isEmpty {
                                pending.append((data, fmt, frameDur))
                            }
                            fedIndex += 1
                            fed += 1
                        }
                        if fed > 0 {
                            // 缓冲过深就丢最旧的，保证落后不超过 2 秒
                            if pending.count > bufferCap {
                                pending.removeFirst(pending.count - bufferCap)
                            }
                            status = String(format: "连续 · 缓冲 %.1fs · 读 %dms · 最大空档 %.1fs",
                                            Double(pending.count) / 30.0, lastFetchMs, maxGap)
                        }
                    }
                } else {
                    // 样本表领先于实际文件长度，稍后再来
                }
            }

            // 5. 文件是否还在长
            if size > lastSize {
                lastSize = size
                staleTicks = 0
            } else {
                staleTicks += 1
            }
            if staleTicks > 8 {
                // 老化：可能切文件或暂停录制，重查列表
                currentName = ""
            }

            behind = max(0, Double(parser.samples.count - fedIndex + pending.count) / Double(max(1, parser.fps)))
            // 最大空档按 30 秒窗口滚动，方便在界面上看"最近有没有断流"
            if Date().timeIntervalSince(gapMark) > 30 {
                gapMark = Date()
                maxGap = 0
            }
            tickFPS()
            await sleep(0.5)
        }
    }

    private func enqueue(_ data: Data, fmt: CMVideoFormatDescription, pts: Int64, dur: Int64) {
        let len = data.count
        guard let mem = malloc(len) else { return }
        data.copyBytes(to: mem.assumingMemoryBound(to: UInt8.self), count: len)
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
        var timing = CMSampleTimingInfo(duration: CMTime(value: dur, timescale: timescale),
                                        presentationTimeStamp: CMTime(value: pts, timescale: timescale),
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
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sb)
        frames += 1
    }

    private func tickFPS() {
        let now = Date()
        if now.timeIntervalSince(fpsMark) >= 1 {
            let f = Int(Double(frames) / now.timeIntervalSince(fpsMark))
            fps = f
            frames = 0
            fpsMark = now
        }
    }

    private func sleep(_ s: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, s) * 1_000_000_000))
    }

    private func note(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("[\(f.string(from: Date()))] \(s)")
        if log.count > 120 { log.removeFirst(log.count - 120) }
    }

    private func activeFile() async -> RecFile? {
        guard let client else { return nil }
        do {
            let json = try await client.request("getfilelist.cgi",
                                                [("start", "0"), ("end", "0"), ("type", "0")],
                                                sign: false)
            let inner = DeviceClient.value(json, ["Result"]) ?? json
            if let arr = inner as? [[String: Any]] {
                return arr.compactMap { RecFile(dict: $0) }.first
            }
            if let d = inner as? [String: Any] {
                for (_, v) in d {
                    if let arr = v as? [[String: Any]] {
                        if let f = arr.compactMap({ RecFile(dict: $0) }).first { return f }
                    }
                }
            }
        } catch {
            note("列表失败：\(error.localizedDescription)")
        }
        return nil
    }

    private func range(_ url: URL, _ from: Int, _ to: Int) async -> Data? {
        var req = URLRequest(url: url)
        req.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
        req.timeoutInterval = 4
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 206 || http.statusCode == 200 else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
}

// MARK: - MP4 解析

struct Mp4Sample {
    var offset: Int
    var size: Int
}

struct MoovParser {
    var samples: [Mp4Sample] = []
    var syncSamples: [Int] = []        // 0 基
    var fps: Int = 30
    var resText = "-"
    var codecName = "H.265"
    var format: CMVideoFormatDescription?

    func keyframeIndex(atOrBefore idx: Int) -> Int {
        guard !syncSamples.isEmpty else { return idx }
        var best = syncSamples[0]
        for s in syncSamples where s <= idx { best = s }
        return best
    }

    // box 遍历
    private func boxes(_ d: Data, _ from: Int, _ to: Int) -> [(String, Int, Int)] {
        var out: [(String, Int, Int)] = []
        var off = from
        while off + 8 <= to {
            let size = Int(be32(d, off))
            guard size >= 8, off + size <= to else { break }
            let type = beStr(d, off + 4, 4)
            out.append((type, off, size))
            off += size
        }
        return out
    }

    private func child(_ d: Data, _ list: [(String, Int, Int)], _ type: String) -> (String, Int, Int)? {
        list.first { $0.0 == type }
    }

    mutating func parse(_ d: Data) -> Bool {
        let top = boxes(d, 0, d.count)
        guard let moov = top.first(where: { $0.0 == "moov" }) else { return false }
        let traks = boxes(d, moov.1 + 8, moov.1 + moov.2).filter { $0.0 == "trak" }
        guard !traks.isEmpty else { return false }

        // 找视频轨
        var stbl: (String, Int, Int)?
        var timescale: UInt32 = 30000
        var sampleDelta: UInt32 = 0
        for t in traks {
            let kids = boxes(d, t.1 + 8, t.1 + t.2)
            guard let mdia = kids.first(where: { $0.0 == "mdia" }) else { continue }
            let mkids = boxes(d, mdia.1 + 8, mdia.1 + mdia.2)
            guard let hdlr = mkids.first(where: { $0.0 == "hdlr" }) else { continue }
            let handler = beStr(d, hdlr.1 + 16, 4)
            guard handler == "vide" else { continue }
            if let mdhd = mkids.first(where: { $0.0 == "mdhd" }) {
                timescale = be32(d, mdhd.1 + 20)
            }
            if let minf = mkids.first(where: { $0.0 == "minf" }) {
                let ikids = boxes(d, minf.1 + 8, minf.1 + minf.2)
                if let s = ikids.first(where: { $0.0 == "stbl" }) {
                    stbl = s
                    _ = sampleDelta
                }
            }
            break
        }
        guard let stbl else { return false }
        let s = boxes(d, stbl.1 + 8, stbl.1 + stbl.2)

        // stsd → hvcC / avcC
        if let stsd = s.first(where: { $0.0 == "stsd" }) {
            let entries = boxes(d, stsd.1 + 16, stsd.1 + stsd.2)
            if let e = entries.first {
                let codec = e.0
                codecName = (codec == "avc1" || codec == "avc3") ? "H.264" : "H.265"
                let cfgList = boxes(d, e.1 + 86, e.1 + e.2)
                let cfg = cfgList.first { $0.0 == "hvcC" || $0.0 == "avcC" }
                if let cfg {
                    makeFormat(d, cfg.0, cfg.1 + 8, cfg.2 - 8)
                }
            }
        }

        // stsz
        guard let stsz = s.first(where: { $0.0 == "stsz" }) else { return false }
        let fixed = Int(be32(d, stsz.1 + 12))
        let count = Int(be32(d, stsz.1 + 16))
        guard count > 0, count < 200000 else { return false }
        var sizes = [Int]()
        sizes.reserveCapacity(count)
        if fixed == 0 {
            var p = stsz.1 + 20
            for _ in 0..<count {
                guard p + 4 <= d.count else { return false }
                sizes.append(Int(be32(d, p)))
                p += 4
            }
        } else {
            sizes = Array(repeating: fixed, count: count)
        }

        // stco / co64
        var chunkOffsets: [Int] = []
        if let stco = s.first(where: { $0.0 == "stco" }) {
            let n = Int(be32(d, stco.1 + 12))
            var p = stco.1 + 16
            for _ in 0..<n { chunkOffsets.append(Int(be32(d, p))); p += 4 }
        } else if let co64 = s.first(where: { $0.0 == "co64" }) {
            let n = Int(be32(d, co64.1 + 12))
            var p = co64.1 + 16
            for _ in 0..<n {
                chunkOffsets.append(Int(be64(d, p)))
                p += 8
            }
        }
        guard !chunkOffsets.isEmpty else { return false }

        // stsc
        var samplesPerChunk: [(Int, Int)] = []   // (firstChunk 1基, samplesPerChunk)
        if let stsc = s.first(where: { $0.0 == "stsc" }) {
            let n = Int(be32(d, stsc.1 + 12))
            var p = stsc.1 + 16
            for _ in 0..<n {
                let firstChunk = Int(be32(d, p))
                let spc = Int(be32(d, p + 4))
                samplesPerChunk.append((firstChunk, spc))
                p += 12
            }
        }
        if samplesPerChunk.isEmpty { samplesPerChunk = [(1, 1)] }

        // 组合出每个样本的偏移
        var result: [Mp4Sample] = []
        result.reserveCapacity(count)
        var sampleIdx = 0
        var scIdx = 0
        for (ci, chunkStart) in chunkOffsets.enumerated() {
            let chunkNo = ci + 1
            while scIdx + 1 < samplesPerChunk.count && samplesPerChunk[scIdx + 1].0 <= chunkNo {
                scIdx += 1
            }
            let spc = samplesPerChunk[scIdx].1
            var p = chunkStart
            for _ in 0..<spc {
                guard sampleIdx < count else { break }
                result.append(Mp4Sample(offset: p, size: sizes[sampleIdx]))
                p += sizes[sampleIdx]
                sampleIdx += 1
            }
        }
        guard !result.isEmpty else { return false }

        // stss：关键帧（1 基）
        if let stss = s.first(where: { $0.0 == "stss" }) {
            let n = Int(be32(d, stss.1 + 12))
            var p = stss.1 + 16
            var arr: [Int] = []
            for _ in 0..<n {
                let v = Int(be32(d, p)) - 1
                if v >= 0 { arr.append(v) }
                p += 4
            }
            if !arr.isEmpty { syncSamples = arr }
        } else {
            syncSamples = []
        }

        // 帧率：用 stts 平均
        if let stts = s.first(where: { $0.0 == "stts" }) {
            let n = Int(be32(d, stts.1 + 12))
            var p = stts.1 + 16
            var total = 0
            var deltaSum = 0
            for _ in 0..<n {
                let c = Int(be32(d, p))
                let dt = Int(be32(d, p + 4))
                total += c
                deltaSum += c * dt
                p += 8
            }
            if total > 0, deltaSum > 0 {
                let avg = Double(deltaSum) / Double(total)      // 单位 timescale
                if avg > 0, timescale > 0 {
                    let f = Double(timescale) / avg
                    if f > 1 && f < 240 { fps = Int(f.rounded()) }
                }
            }
        }

        samples = result
        return true
    }

    // MARK: hvcC / avcC → CMVideoFormatDescription

    private mutating func makeFormat(_ d: Data, _ type: String, _ from: Int, _ len: Int) {
        var sets: [Data] = []
        if type == "avcC" {
            guard len >= 7 else { return }
            let numSPS = Int(d[from + 5] & 0x1F)
            var p = from + 6
            for _ in 0..<numSPS {
                guard p + 2 <= from + len else { return }
                let n = Int(d[p]) << 8 | Int(d[p + 1])
                p += 2
                guard p + n <= from + len else { return }
                sets.append(d.subdata(in: p..<(p + n)))
                p += n
            }
            guard p < from + len else { return }
            let numPPS = Int(d[p])
            p += 1
            for _ in 0..<numPPS {
                guard p + 2 <= from + len else { return }
                let n = Int(d[p]) << 8 | Int(d[p + 1])
                p += 2
                guard p + n <= from + len else { return }
                sets.append(d.subdata(in: p..<(p + n)))
                p += n
            }
            guard sets.count >= 2 else { return }
            var keep: [UnsafeMutablePointer<UInt8>] = []
            for s in sets {
                let m = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count)
                s.copyBytes(to: m, count: s.count)
                keep.append(m)
            }
            let cptrs = keep.map { UnsafePointer<UInt8>($0) }
            var sizes = sets.map { $0.count }
            var f: CMFormatDescription?
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                                                                parameterSetCount: cptrs.count,
                                                                parameterSetPointers: cptrs,
                                                                parameterSetSizes: &sizes,
                                                                nalUnitHeaderLength: 4,
                                                                formatDescriptionOut: &f)
            keep.forEach { $0.deallocate() }
            if let f {
                format = f
                let dim = CMVideoFormatDescriptionGetDimensions(f)
                resText = "\(dim.width)x\(dim.height)"
            }
        } else {
            guard len >= 23 else { return }
            var p = from + 22
            guard p < from + len else { return }
            let numArrays = Int(d[p])
            p += 1
            var vps: Data?
            var sps: Data?
            var pps: Data?
            for _ in 0..<numArrays {
                guard p + 3 <= from + len else { break }
                let nalType = Int(d[p] & 0x3F)
                let n = Int(d[p + 1]) << 8 | Int(d[p + 2])
                p += 3
                for _ in 0..<n {
                    guard p + 2 <= from + len else { break }
                    let l = Int(d[p]) << 8 | Int(d[p + 1])
                    p += 2
                    guard p + l <= from + len else { break }
                    let nal = d.subdata(in: p..<(p + l))
                    p += l
                    switch nalType {
                    case 32: vps = nal
                    case 33: sps = nal
                    case 34: pps = nal
                    default: break
                    }
                }
            }
            guard let vps, let sps, let pps else { return }
            var keep: [UnsafeMutablePointer<UInt8>] = []
            for s in [vps, sps, pps] {
                let m = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count)
                s.copyBytes(to: m, count: s.count)
                keep.append(m)
            }
            let ptrs = keep.map { UnsafePointer<UInt8>($0) }
            var sizes = [vps.count, sps.count, pps.count]
            var f: CMFormatDescription?
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                                                                parameterSetCount: 3,
                                                                parameterSetPointers: ptrs,
                                                                parameterSetSizes: &sizes,
                                                                nalUnitHeaderLength: 4,
                                                                extensions: nil,
                                                                formatDescriptionOut: &f)
            keep.forEach { $0.deallocate() }
            if let f {
                format = f
                let dim = CMVideoFormatDescriptionGetDimensions(f)
                resText = "\(dim.width)x\(dim.height)"
            }
        }
    }
}

// MARK: - 小工具

private func be32(_ d: Data, _ off: Int) -> UInt32 {
    guard off + 4 <= d.count else { return 0 }
    let b = d[off..<(off + 4)]
    let a = Array(b)
    return UInt32(a[0]) << 24 | UInt32(a[1]) << 16 | UInt32(a[2]) << 8 | UInt32(a[3])
}

private func be64(_ d: Data, _ off: Int) -> UInt64 {
    guard off + 8 <= d.count else { return 0 }
    let hi = UInt64(be32(d, off))
    let lo = UInt64(be32(d, off + 4))
    return hi << 32 | lo
}

private func beStr(_ d: Data, _ off: Int, _ n: Int) -> String {
    guard off + n <= d.count else { return "" }
    return String(decoding: d[off..<(off + n)], as: UTF8.self)
}
