import SwiftUI

@main
struct LiteCamApp: App {
    @StateObject private var device = DeviceModel()

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(device)
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            ConnectView()
                .tabItem { Label("连接", systemImage: "wifi") }
            LiveView()
                .tabItem { Label("实时", systemImage: "video.fill") }
            GalleryView()
                .tabItem { Label("录像", systemImage: "film.fill") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
    }
}
