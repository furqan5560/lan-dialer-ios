import SwiftUI

struct OtpListView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                if model.otps.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "lock")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No verification codes").font(.headline)
                        Text("Codes received from your phone will appear here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(model.otps) { otp in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(otp.sender).font(.headline)
                                Text(otp.code)
                                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                                HStack {
                                    Text("SIM \(otp.simSlot)")
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.blue.opacity(0.12))
                                        .clipShape(Capsule())
                                    Text(otp.receivedAt, style: .date) + Text(" ") + Text(otp.receivedAt, style: .time)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button {
                                model.copy(otp)
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                                    .labelStyle(.iconOnly)
                            }
                            .accessibilityLabel("Copy verification code")
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("Verification Codes")
        }
    }
}
