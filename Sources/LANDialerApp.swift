import SwiftUI

@main
struct LANDialerApp: App {
    @StateObject private var auth = AuthManager()
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AuthGateView(auth: auth) {
                MainTabView(gateway: model.gateway)
                    .environmentObject(model)
                    .environmentObject(auth)
            }
            .task {
                model.setAuthenticated(auth.isSignedIn)
            }
            .onChange(of: auth.isSignedIn) { signedIn in
                model.setAuthenticated(signedIn)
            }
            .onChange(of: scenePhase) { phase in
                model.setApplicationActive(phase == .active)
                guard auth.isSignedIn else { return }
                if phase == .active {
                    model.refreshContactsPermission()
                }
                model.gateway.setAppActive(phase == .active)
            }
        }
    }
}
