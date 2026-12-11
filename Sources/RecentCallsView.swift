import SwiftUI

struct RecentCallsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        NavigationStack {
            Group {
                if model.recentCalls.isEmpty {
                    EmptyStateView(
                        title: "No recent calls",
                        systemImage: "clock",
                        detail: "Calls made through or reported by the connected gateway will appear here."
                    )
                } else {
                    List(model.recentCalls) { call in
                        HStack(spacing: 12) {
                            Image(systemName: call.missed ? "phone.arrow.down.left" : "phone.fill")
                                .foregroundStyle(call.missed ? .orange : .green)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                            VStack(alignment: .leading, spacing: 4) {
                                Text(call.displayName ?? (call.number.isEmpty ? "Unknown caller" : call.number))
                                    .font(.headline)
                                if call.displayName != nil && !call.number.isEmpty {
                                    Text(call.number)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                Text([
                                    call.missed ? "Missed" : nil,
                                    call.simLabel,
                                    Date(timeIntervalSince1970: TimeInterval(call.timestampMs) / 1_000)
                                        .formatted(date: .abbreviated, time: .shortened)
                                ].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button {
                                model.placeCall(number: call.number, simSlot: call.simSlot)
                            } label: {
                                Image(systemName: "phone.fill")
                                    .frame(width: 42, height: 42)
                                    .foregroundStyle(.green)
                            }
                            .buttonStyle(GlassButtonStyle(cornerRadius: 21))
                            .disabled(gateway.phase != .connected || call.number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityLabel("Call \(call.number)")
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("Recent Calls")
            .scrollContentBackground(.hidden)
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
