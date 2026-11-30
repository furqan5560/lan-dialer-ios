import SwiftUI

struct MainTabView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var gateway: GatewayClient
    @State private var selectedTab = 0

    init(gateway: GatewayClient) {
        _gateway = ObservedObject(wrappedValue: gateway)
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            DialpadView(
                gateway: gateway,
                discovery: model.discovery,
                onOpenSettings: { selectedTab = 4 }
            )
            .tabItem {
                Label("Dialpad", systemImage: "circle.grid.3x3")
            }
            .tag(0)

            RecentCallsView(gateway: gateway)
                .tabItem {
                    Label("Calls", systemImage: "clock")
                }
                .tag(1)

            ContactsView(gateway: gateway)
                .tabItem {
                    Label("Contacts", systemImage: "person.crop.circle")
                }
                .tag(2)

            OtpListView()
                .tabItem {
                    Label("OTPs", systemImage: "lock")
                }
                .tag(3)

            SettingsView(
                gateway: gateway,
                discovery: model.discovery,
                notifications: model.notifications
            )
            .tabItem {
                Label("Settings", systemImage: "gearshape")
            }
            .tag(4)
        }
        .tint(.blue)
        .fullScreenCover(isPresented: Binding(
            get: { isCallScreenPresented },
            set: { _ in }
        )) {
            if let call = gateway.callState {
                CallScreen(
                    call: call,
                    incomingCall: gateway.incomingCall,
                    outgoingNumber: model.activeCallNumber,
                    gateway: gateway
                )
            }
        }
    }

    private var isCallScreenPresented: Bool {
        guard gateway.phase == .connected,
              let state = gateway.callState?.state else {
            return false
        }
        return state == .dialing || state == .ringing || state == .active
    }
}
