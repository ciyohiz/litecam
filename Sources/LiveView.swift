import SwiftUI
import AVFoundation
import UIKit

struct LiveView: View {
    @EnvironmentObject var device: DeviceModel
    @StateObject private var rtsp = RTSPClient()
    @StateObject private var snap = SnapshotStreamer()
    @StateObject private var tail = Mp4TailPlayer()
    @State private var mode = 0          // 0 = 连续，1 = 抓拍，2 = RTSP
    @State private var showLog = false

    private var active: Bool {
        switch mode {
        case 0: return tail.running
        case 1: return snap.running
        default: return rtsp.running
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                switch mode {
                case 0:
                    DisplayLayerView(display: tail.layer)
                case 1:
                    if let img = snap.image {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                    }
                default:
                    DisplayLayerView(display: rtsp.layer)
                }
                if !hasPicture {
                    VStack(spacing: 10) {
                        if active {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "video.slash")
                                .font(.system(size: 40))
                                .foregroundColor(.gray)
                        }
                        Text(statusText)
                            .foregroundColor(.white.opacity(0.85))
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity)

            VStack(spacing: 10) {
                Picker("", selection: $mode) {
                    Text("连续").tag(0)
                    Text("抓拍").tag(1)
                    Text("RTSP").tag(2)
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { _ in
                    snap.stop()
                    rtsp.stop()
                    tail.stop()
                    start()
                }

                HStack(spacing: 10) {
                    Text(device.host).font(.caption)
                    Spacer()
                    switch mode {
                    case 0:
                        Text(tail.status).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        Text(tail.resText).font(.caption2).foregroundColor(.secondary)
                        if tail.fps > 0 {
                            Text("\(tail.fps)fps").font(.caption2).foregroundColor(.green)
                        }
                    case 1:
                        Text(snap.status).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        if snap.fps > 0 {
                            Text(String(format: "%.1ffps", snap.fps)).font(.caption2).foregroundColor(.green)
                        }
                    default:
                        Text(rtsp.activePath).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        Text(rtsp.videoInfo).font(.caption2).foregroundColor(.secondary)
                        if rtsp.fps > 0 {
                            Text("\(rtsp.fps)fps").font(.caption2).foregroundColor(.green)
                        }
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        start()
                    } label: {
                        Label("开始", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(active)

                    Button {
                        snap.stop()
                        rtsp.stop()
                        tail.stop()
                    } label: {
                        Label("停止", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!active)
                }

                if mode == 2, let err = rtsp.errorText {
                    Text(err).font(.footnote).foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text(hintText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if mode == 0 || mode == 2 {
                    DisclosureGroup(isExpanded: $showLog) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array((mode == 0 ? tail.log : rtsp.log).suffix(12).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } label: {
                        Text(mode == 0 ? "连续日志" : "RTSP 日志").font(.footnote)
                    }
                }
            }
            .padding()
        }
        .onAppear { start() }
        .onDisappear {
            snap.stop()
            rtsp.stop()
            tail.stop()
        }
    }

    private var hintText: String {
        switch mode {
        case 0:
            return "连续模式直接解析记录仪正在写的 MP4，把最新的帧喂给解码层，画面连续不换播放器，落后 1~3 秒。"
        case 1:
            return "抓拍模式每秒向记录仪要一张实拍照片，画面不快但一定能看到当前情况。"
        default:
            return "RTSP 模式走 554 端口，本机固件目前不应答，保留做备用。"
        }
    }

    private var statusText: String {
        switch mode {
        case 0: return tail.status
        case 1: return snap.status
        default: return rtsp.status
        }
    }

    private var hasPicture: Bool {
        switch mode {
        case 0: return tail.fps > 0
        case 1: return snap.image != nil
        default: return rtsp.fps > 0
        }
    }

    private func start() {
        guard device.connected else { return }
        switch mode {
        case 0:
            device.append("连续直播 \(device.host)")
            tail.start(client: device.client(sign: false), host: device.host)
        case 1:
            snap.start(host: device.host)
        default:
            device.append("RTSP 连接 \(device.host)")
            rtsp.start(host: device.host)
        }
    }
}

/// 把 AVSampleBufferDisplayLayer 挂到 UIView 上
struct DisplayLayerView: UIViewRepresentable {
    let display: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> DisplayHost {
        let v = DisplayHost()
        v.attach(display)
        return v
    }

    func updateUIView(_ uiView: DisplayHost, context: Context) {
        uiView.attach(display)
    }
}

final class DisplayHost: UIView {
    private weak var current: AVSampleBufferDisplayLayer?

    func attach(_ l: AVSampleBufferDisplayLayer) {
        guard current !== l else { return }
        current?.removeFromSuperlayer()
        l.videoGravity = .resizeAspect
        layer.addSublayer(l)
        current = l
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        current?.frame = bounds
        CATransaction.commit()
    }
}
