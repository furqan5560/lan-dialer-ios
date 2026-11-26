import SwiftUI

struct MainTabView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        TabView {
            DialpadView(gateway: model.gateway)
                .tabItem {
                    Label("Dialpad", systemImage: "phone")
                }
            OtpListView()
                .tabItem {
                    Label("OTPs", systemImage: "lock")
                }
            SettingsView(
                gateway: model.gateway,
                discovery: model.discovery,
                notifications: model.notifications
            )
                .tabItem {
                    Label("Settings", systemImage: "gear")
                }
        }
        .tint(.blue)
    }
}
