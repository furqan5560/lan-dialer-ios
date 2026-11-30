import SwiftUI

@main
struct LANDialerApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            MainTabView(gateway: model.gateway)
                .environmentObject(model)
        }
    }
}
