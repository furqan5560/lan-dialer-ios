import SwiftUI

@main
struct LANDialerApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MainTabView(gateway: model.gateway)
                .environmentObject(model)
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        model.refreshContactsPermission()
                    }
                    model.setApplicationActive(phase == .active)
                    model.gateway.setAppActive(phase == .active)
                }
        }
    }
}
