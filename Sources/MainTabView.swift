import SwiftUI

private enum MainTab: Int, CaseIterable, Identifiable {
    case dialpad
    case calls
    case contacts
    case otps
    case settings

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .dialpad: return "Dialpad"
        case .calls: return "Calls"
        case .contacts: return "Contacts"
        case .otps: return "OTPs"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .dialpad: return "circle.grid.3x3"
        case .calls: return "clock"
        case .contacts: return "person.crop.circle"
        case .otps: return "lock"
        case .settings: return "gearshape"
        }
    }
}

struct MainTabView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var gateway: GatewayClient
    @State private var selectedTab = MainTab.dialpad

    init(gateway: GatewayClient) {
        _gateway = ObservedObject(wrappedValue: gateway)
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(.systemBackground), Color.blue.opacity(0.055)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea(.container, edges: .top)

            tabContent
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            tabBar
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

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .dialpad:
            DialpadView(
                gateway: gateway,
                discovery: model.discovery,
                onOpenSettings: { selectedTab = .settings }
            )
        case .calls:
            RecentCallsView(gateway: gateway)
        case .contacts:
            ContactsView(gateway: gateway)
        case .otps:
            OtpListView(gateway: gateway)
        case .settings:
            SettingsView(
                gateway: gateway,
                discovery: model.discovery,
                notifications: model.notifications
            )
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(MainTab.allCases) { tab in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selectedTab = tab
                    }
                    model.setOtpTabSelected(tab == .otps)
                } label: {
                    VStack(spacing: 4) {
                        Capsule()
                            .fill(selectedTab == tab ? Color.accentColor : .clear)
                            .frame(width: 22, height: 3)
                        Label(tab.title, systemImage: tab.symbol)
                            .font(.system(size: 10, weight: selectedTab == tab ? .semibold : .regular))
                            .labelStyle(VerticalIconLabelStyle())
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(selectedTab == tab ? Color.accentColor : Color.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 5)
        .padding(.bottom, 2)
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(.white.opacity(0.3))
                        .frame(height: 0.5)
                }
                .ignoresSafeArea(edges: .bottom)
        }
        .onAppear {
            model.setOtpTabSelected(selectedTab == .otps)
        }
    }

    private var isCallScreenPresented: Bool {
        guard let state = gateway.callState?.state else {
            return false
        }
        return state == .dialing || state == .ringing || state == .active
    }
}

private struct VerticalIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 2) {
            configuration.icon.font(.system(size: 17, weight: .medium))
            configuration.title
        }
    }
}
