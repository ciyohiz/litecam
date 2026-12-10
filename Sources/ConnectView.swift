import SwiftUI

struct ConnectView: View {
    @EnvironmentObject var device: DeviceModel
    @State private var showDiagnostics = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Circle()
                            .fill(device.connected ? Color.green : Color.orange)
                            .frame(width: 10, height: 10)
                        Text(device.status)
                            .font(.subheadline)
                    }
                    LabeledContent("地址", value: device.host)
                    LabeledContent("型号", value: device.deviceModelText)
                    LabeledContent("固件", value: device.firmwareText)
                    LabeledContent("存储卡", value: device.sdState)
                } header: {
                    Text("状态")
                }

                Section {
                    Button {
                        Task { await device.probe() }
                    } label: {
                        Label("自动搜索记录仪", systemImage: "dot.radiowaves.left.and.right")
                    }
                    Button {
                        Task { await device.connect() }
                    } label: {
                        Label("连接当前地址", systemImage: "link")
                    }
                    Button {
                        showDiagnostics = true
                    } label: {
                        Label("诊断接口", systemImage: "stethoscope")
                    }
                } footer: {
                    Text("先连上记录仪的 Wi-Fi（70mai_xxx），再点自动搜索。看不画面或列表为空时，跑一次诊断把结果发出来。")
                }

                Section("最近日志") {
                    if device.log.isEmpty {
                        Text("暂无").foregroundColor(.secondary)
                    } else {
                        ForEach(Array(device.log.suffix(6).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("连接记录仪")
            .sheet(isPresented: $showDiagnostics) {
                DiagnosticsView().environmentObject(device)
            }
        }
    }
}
