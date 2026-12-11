import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var auth: AuthManager
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var discovery: LANDiscovery
    @ObservedObject var notifications: NotificationRelay

    var body: some View {
        NavigationStack {
            Form {
                Section("Account") {
                    LabeledContent("Signed in", value: auth.currentEmail ?? "Active session")
                    Button("Sign out", role: .destructive) {
                        auth.signOut()
                    }
                }

                Section("Discovered phones") {
                    if discovery.hosts.isEmpty {
                        Text("Searching for LANDialer hosts…")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(discovery.hosts) { host in
                            Button {
                                model.connect(to: host)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(host.name)
                                    Text(host.endpoint)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("Manual host") {
                    TextField("Host IP or name", text: $model.manualHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", text: $model.manualPort)
                        .keyboardType(.numberPad)
                    Button("Reconnect", action: model.connectManually)
                }

                Section("Incoming calls") {
                    Picker("Ringtone", selection: $model.selectedRingtone) {
                        ForEach(RingtoneOption.allCases) { ringtone in
                            Text(ringtone.rawValue).tag(ringtone)
                        }
                    }
                    Text("The selected tone repeats while an incoming gateway call is ringing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Notifications") {
                    LabeledContent("Permission", value: notifications.authorizationStatus)
                    Button("Request notification permission") {
                        Task { await notifications.requestPermission() }
                    }
                }

                Section("Connection") {
                    LabeledContent("Status", value: gateway.phase == .connected ? "Connected" : "Not connected")
                    if let endpoint = gateway.endpoint {
                        LabeledContent("Endpoint", value: endpoint)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Settings")
            .toolbarBackground(Color(.systemBackground), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .background {
            ZStack {
                Color(.systemBackground)
                LinearGradient(
                    colors: [Color(.systemBackground), Color.blue.opacity(0.055)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            .ignoresSafeArea(.container, edges: .top)
        }
    }
}
