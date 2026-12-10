import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var device: DeviceModel
    @State private var authCode = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("设备") {
                    TextField("IP / 主机", text: $device.host)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Toggle("请求签名", isOn: $device.signEnabled)
                }

                Section {
                    SecureField("connectKey（可留空）", text: $device.connectKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("签名密钥")
                } footer: {
                    Text("留空时用固定盐值 \(DeviceClient.salt) 计算 signkey；设备给出 connectKey 后填进来更稳。")
                }

                Section("授权（部分机型）") {
                    TextField("授权码", text: $authCode)
                        .keyboardType(.numberPad)
                    Button("提交 UserconfirmByBanya") {
                        Task { await device.authorize(code: authCode) }
                    }
                }

                Section {
                    TextField("拉流路径", text: $device.streamPath)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("实时画面")
                } footer: {
                    Text("默认 /cgi-bin/liveMJPEG；若返回 404 可换 /cgi-bin/liveRTSP 等，按机型而定。")
                }

                Section("日志") {
                    ForEach(Array(device.log.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                    }
                    Button("清空") { device.log.removeAll() }
                }
            }
            .navigationTitle("设置")
        }
    }
}
