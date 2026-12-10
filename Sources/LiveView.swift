import SwiftUI
import AVFoundation
import UIKit

struct LiveView: View {
    @EnvironmentObject var device: DeviceModel
    @StateObject private var rtsp = RTSPClient()
    @State private var showLog = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                DisplayLayerView(display: rtsp.layer)
                if rtsp.status != "播放中 \(rtsp.activePath)" {
                    VStack(spacing: 10) {
                        if rtsp.running {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "video.slash")
                                .font(.system(size: 40))
                                .foregroundColor(.gray)
                        }
                        Text(rtsp.status)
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
                HStack(spacing: 10) {
                    Text(rtsp.activePath).font(.caption).lineLimit(1)
                    Spacer()
                    Text(rtsp.videoInfo).font(.caption2).foregroundColor(.secondary)
                    if rtsp.fps > 0 {
                        Text("\(rtsp.fps)fps").font(.caption2).foregroundColor(.green)
                    }
                }

                if let err = rtsp.errorText {
                    Text(err).font(.footnote).foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 12) {
                    Button {
                        device.append("RTSP 连接 \(device.host)")
                        rtsp.start(host: device.host)
                    } label: {
                        Label("开始", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(rtsp.running)

                    Button {
                        rtsp.stop()
                    } label: {
                        Label("停止", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!rtsp.running)
                }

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
            .padding()
        }
        .navigationTitle("实时画面")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !rtsp.running, device.connected {
                rtsp.start(host: device.host)
            }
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
