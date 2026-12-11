import SwiftUI
import UIKit

struct OtpListView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var gateway: GatewayClient
    @State private var expandedIDs: Set<String> = []
    @State private var copiedID: String?
    @State private var showingClearConfirmation = false

    init(gateway: GatewayClient) {
        _gateway = ObservedObject(wrappedValue: gateway)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    privacyStatusCard
                    if model.smsItems.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "message")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("No messages yet").font(.headline)
                            Text("Recent SMS messages from your phone will appear here.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 60)
                    } else {
                        ForEach(model.smsItems) { item in
                            smsCard(item)
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            .refreshable {
                gateway.refreshRecentSms()
            }
            .navigationTitle("OTPs")
            .background(Color(.systemBackground))
            .toolbarBackground(Color(.systemBackground), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                if !model.smsItems.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Clear", role: .destructive) {
                            showingClearConfirmation = true
                        }
                    }
                }
            }
            .confirmationDialog(
                "Clear recent SMS history?",
                isPresented: $showingClearConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear History", role: .destructive) {
                    model.clearSmsHistory()
                }
            }
        }
    }

    @ViewBuilder
    private var privacyStatusCard: some View {
        if model.isOtpHotspotRestricted && gateway.phase == .connected {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 8) {
                    Text("OTP Sync Locked (Wi-Fi)")
                        .font(.headline)
                    Text("Connect via Mobile Hotspot to view live codes. Calls remain active.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        gateway.refreshRecentSms()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.orange.opacity(0.35), lineWidth: 0.8)
            }
        } else if model.isOnDirectHotspot {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "personalhotspot")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Mobile Hotspot Link Detected")
                        .font(.headline)
                    Text("Refresh to sync recent messages over this direct hotspot connection.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        gateway.refreshRecentSms()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.green.opacity(0.3), lineWidth: 0.8)
            }
        }
    }

    private func smsCard(_ item: SyncedSmsItem) -> some View {
        let isExpanded = expandedIDs.contains(item.id)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.sender)
                        .font(.headline)
                        .lineLimit(1)
                    Text(item.timestamp, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if !item.isRead {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 8, height: 8)
                        .accessibilityLabel("Unread")
                }
            }

            if let code = item.extractedCode {
                HStack(alignment: .center, spacing: 12) {
                    Text(code)
                        .font(.system(size: 30, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .accessibilityLabel("Verification code \(code)")

                    Spacer(minLength: 0)

                    Button {
                        model.copy(item)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        copiedID = item.id
                        Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            if copiedID == item.id {
                                copiedID = nil
                            }
                        }
                    } label: {
                        Label(copiedID == item.id ? "Copied" : "Copy", systemImage: copiedID == item.id ? "checkmark" : "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 10)
                            .background(Color.accentColor, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copiedID == item.id ? "Code copied" : "Copy verification code")
                }
            }

            if !item.body.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.body)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(isExpanded ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                    if item.body.count > 120 || item.body.split(separator: "\n", omittingEmptySubsequences: false).count > 3 {
                        Button(isExpanded ? "Show less" : "Show full message") {
                            if isExpanded {
                                expandedIDs.remove(item.id)
                            } else {
                                expandedIDs.insert(item.id)
                                model.markSmsRead(item)
                            }
                        }
                        .font(.caption.weight(.medium))
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.white.opacity(0.35), lineWidth: 0.8)
        }
    }
}
