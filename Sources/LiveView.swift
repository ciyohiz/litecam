import SwiftUI
import AVFoundation
import UIKit

struct LiveView: View {
    @EnvironmentObject var device: DeviceModel
    @StateObject private var rtsp = RTSPClient()
    @StateObject private var snap = SnapshotStreamer()
    @State private var mode = 0          // 0 = 抓拍，1 = RTSP
    @State private var showLog = false

    private var active: Bool { mode == 0 ? snap.running : rtsp.running }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if mode == 0 {
                    if let img = snap.image {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                    }
                } else {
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
                        Text(mode == 0 ? snap.status : rtsp.status)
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
                    Text("抓拍").tag(0)
                    Text("RTSP").tag(1)
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { _ in
                    snap.stop()
                    rtsp.stop()
                    start()
                }

                HStack(spacing: 10) {
                    Text(device.host).font(.caption)
                    Spacer()
                    if mode == 0 {
                        Text(snap.status).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        if snap.fps > 0 {
                            Text(String(format: "%.1ffps", snap.fps)).font(.caption2).foregroundColor(.green)
                        }
                    } else {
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
                    } label: {
                        Label("停止", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!active)
                }

                if mode == 1, let err = rtsp.errorText {
                    Text(err).font(.footnote).foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if mode == 0 {
                    Text("抓拍模式每秒向记录仪要一张实拍照片，画面不快但一定能看到当前情况。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if mode == 1 {
                    DisclosureGroup(isExpanded: $showLog) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(rtsp.log.suffix(12).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } label: {
                        Text("RTSP 日志").font(.footnote)
                    }
                }
            }
            .padding()
        }
        .onAppear { start() }
        .onDisappear {
            snap.stop()
            rtsp.stop()
        }
    }

    private var hasPicture: Bool {
        if mode == 0 { return snap.image != nil }
        return rtsp.fps > 0
    }

    private func start() {
        guard device.connected else { return }
        if mode == 0 {
            snap.start(host: device.host)
        } else {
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
