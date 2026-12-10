import Foundation
import AVFoundation
import SwiftUI

/// 跟随直播：记录仪把当前录制文件按 MP4 边录边写，且 moov 在文件头、样本表随写入实时更新。
/// 做法：每轮取“正在录制”的那一条，用带随机 query 的 URL 让 AVPlayer 重新拉 moov，
/// 然后 seek 到（当前时长 - 窗口秒），播 window 秒后再来一轮。
/// 于是画面始终落在“刚刚发生”的那几秒，端到端落后约 3~6 秒。
@MainActor
final class TailPlayer: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status = "待开始"
    @Published private(set) var behind: Double = 0
    @Published private(set) var cycles = 0
    @Published private(set) var currentName = ""
    @Published private(set) var log: [String] = []

    let player = AVPlayer()
    private var task: Task<Void, Never>?
    private var host = ""
    private var window: Double = 4.0

    init() {
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = true
    }

    func start(client: DeviceClient, host: String, seconds: Double = 4.0) {
        guard !running else { return }
        self.host = host
        self.window = seconds
        running = true
        cycles = 0
        behind = 0
        log.removeAll()
        status = "启动中…"
        let c = client
        task = Task { [weak self] in
            await self?.loop(client: c)
        }
    }

    func stop() {
        running = false
        task?.cancel()
        task = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        status = "已停止"
    }

    private func note(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("[\(f.string(from: Date()))] \(s)")
        if log.count > 120 { log.removeFirst(log.count - 120) }
    }

    private func sleep(_ s: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, s) * 1_000_000_000))
    }

    private func loop(client: DeviceClient) async {
        note("跟随直播启动，窗口 \(String(format: "%.1f", window))s")
        while running && !Task.isCancelled {
            guard let file = await activeFile(client: client) else {
                status = "取不到正在录制的文件"
                await sleep(1.2)
                continue
            }
            currentName = file.name
            guard let url = file.liveURL(host: host, token: Int(Date().timeIntervalSince1970)) else {
                status = "URL 构造失败"
                await sleep(1.0)
                continue
            }

            let asset = AVURLAsset(url: url,
                                   options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 1.5
            player.replaceCurrentItem(with: item)

            guard await waitReady(item, timeout: 10) else {
                if running { status = "拉流超时，重试中" }
                await sleep(0.8)
                continue
            }

            let dur = item.duration.seconds
            guard dur.isFinite, dur > 0.6 else {
                status = "文件太短，重试中"
                await sleep(0.8)
                continue
            }

            let target = max(0, dur - window)
            behind = dur - target
            await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                              toleranceBefore: .zero,
                              toleranceAfter: CMTime(seconds: 0.8, preferredTimescale: 600))
            player.play()
            cycles += 1
            if cycles == 1 { note("首帧就绪：\(file.name)") }
            if cycles % 5 == 0 { note("第 \(cycles) 轮 · 落后 \(String(format: "%.1f", behind))s") }
            status = String(format: "跟随直播 · 落后 %.1f 秒", behind)

            await sleep(window + 0.35)
            player.pause()
        }
    }

    private func waitReady(_ item: AVPlayerItem, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && running && !Task.isCancelled {
            switch item.status {
            case .readyToPlay:
                return true
            case .failed:
                note("加载失败：\(item.error?.localizedDescription ?? "未知")")
                return false
            default:
                break
            }
            await sleep(0.1)
        }
        return false
    }

    private func activeFile(client: DeviceClient) async -> RecFile? {
        do {
            // start/end 是下标区间：end=0 只返回正在录制的那一条
            let json = try await client
                .request("getfilelist.cgi",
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
            return nil
        } catch {
            note("列表失败：\(error.localizedDescription)")
            return nil
        }
    }
}

/// 把 AVPlayerLayer 铺进 SwiftUI
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerHost {
        let v = PlayerHost()
        v.host(player)
        return v
    }

    func updateUIView(_ uiView: PlayerHost, context: Context) {
        uiView.host(player)
    }
}

final class PlayerHost: UIView {
    private var layer_: AVPlayerLayer?

    func host(_ p: AVPlayer) {
        if let l = layer_ {
            if l.player === p { return }
            l.removeFromSuperlayer()
        }
        let l = AVPlayerLayer(player: p)
        l.videoGravity = .resizeAspect
        layer.addSublayer(l)
        layer_ = l
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer_?.frame = bounds
        CATransaction.commit()
    }
}
