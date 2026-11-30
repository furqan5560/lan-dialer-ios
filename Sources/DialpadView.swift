import SwiftUI

struct DialpadView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Text("LANDialer")
                        .font(.title2.weight(.bold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ConnectionPill(gateway: gateway)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    simSelector
                    numberEntry
                    keypad
                    callButton
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: 16)
            }
            .fullScreenCover(isPresented: Binding(
                get: { isCallScreenPresented },
                set: { _ in }
            )) {
                if let call = gateway.callState {
                    InCallScreen(
                        call: call,
                        incomingCall: gateway.incomingCall,
                        outgoingNumber: model.activeCallNumber,
                        gateway: gateway
                    )
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var isCallScreenPresented: Bool {
        guard let state = gateway.callState?.state else { return false }
        return state == .dialing || state == .ringing || state == .active
    }

    private var simSelector: some View {
        let sims = gateway.hostStatus?.sims ?? []
        return HStack(spacing: 10) {
            ForEach(1...2, id: \.self) { slot in
                let sim = sims.first { $0.slotIndex == slot - 1 }
                simChip(
                    slot: slot,
                    title: sim.flatMap { $0.displayName.isEmpty ? nil : $0.displayName } ?? "SIM \(slot)",
                    carrierName: sim?.carrierName,
                    enabled: sim != nil
                )
            }
        }
    }

    private func simChip(slot: Int, title: String, carrierName: String?, enabled: Bool) -> some View {
        Button {
            model.selectedSimSlot = slot
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                if let carrierName, !carrierName.isEmpty {
                    Text(carrierName).font(.caption2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(model.selectedSimSlot == slot ? Color.blue.opacity(0.16) : Color.gray.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var numberEntry: some View {
        HStack {
            Text(model.dialedNumber.isEmpty ? "Enter number" : model.dialedNumber)
                .font(.system(size: 28, weight: .light, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Spacer()
            Button(action: model.deleteDigit) {
                Image(systemName: "delete.left")
            }
            .accessibilityLabel("Delete last digit")
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
    }

    private var keypad: some View {
        let rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["*", "0", "#"]]
        return VStack(spacing: 10) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(spacing: 18) {
                    ForEach(rows[rowIndex], id: \.self) { digit in
                        Button {
                            model.appendDigit(digit)
                        } label: {
                            Text(digit)
                                .font(.system(size: 27, weight: .regular, design: .rounded))
                                .frame(width: 72, height: 56)
                                .background(Color.gray.opacity(0.1))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var callButton: some View {
        Button(action: model.placeCall) {
            Label("Call", systemImage: "phone.fill")
                .font(.headline)
                .frame(width: 190, height: 50)
                .background(Color.green)
                .foregroundStyle(.white)
                .clipShape(Capsule())
        }
        .disabled(model.dialedNumber.isEmpty)
    }
}

private struct ConnectionPill: View {
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(gateway.phase == .connected ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.caption.weight(.semibold))
            if let endpoint = gateway.endpoint {
                Text("· \(endpoint)").font(.caption)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.gray.opacity(0.1))
        .clipShape(Capsule())
    }

    private var statusText: String {
        switch gateway.phase {
        case .connected: "Connected"
        case .reconnecting: "Reconnecting"
        case .searching, .connecting: "Searching"
        }
    }
}

private struct InCallScreen: View {
    let call: CallState
    let incomingCall: IncomingCall?
    let outgoingNumber: String?
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        let details = incomingCall?.callId == call.callId ? incomingCall : nil
        VStack(spacing: 24) {
            Spacer()
            Text(call.state.rawValue)
                .font(.title2.weight(.semibold))
            Text(details?.displayName ?? details?.number ?? outgoingNumber ?? (call.state == .ringing ? "Incoming call" : "Call"))
                .font(.largeTitle.weight(.medium))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            if let number = details?.number, details?.displayName != nil {
                Text(number).font(.title3).foregroundStyle(.secondary)
            }

            Text("RX: \(gateway.rxPackets) · TX: \(gateway.txPackets) · \(gateway.audioStatus)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity)

            Spacer()
            if call.state == .ringing {
                HStack(spacing: 18) {
                    actionButton("Answer", systemImage: "phone.fill", color: .green) {
                        gateway.answer(callId: call.callId)
                    }
                    actionButton("Reject", systemImage: "phone.down.fill", color: .red) {
                        gateway.reject(callId: call.callId)
                    }
                }
            } else {
                HStack(spacing: 16) {
                    actionButton(
                        gateway.isClientMuted ? "Unmute" : "Mute",
                        systemImage: gateway.isClientMuted ? "mic.slash.fill" : "mic.fill",
                        color: gateway.isClientMuted ? .orange : .gray
                    ) {
                        gateway.setClientMute(!gateway.isClientMuted)
                    }
                    actionButton(
                        gateway.speakerEnabled ? "Speaker" : "Earpiece",
                        systemImage: gateway.speakerEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                        color: gateway.speakerEnabled ? .blue : .gray
                    ) {
                        gateway.setSpeakerEnabled(!gateway.speakerEnabled)
                    }
                }
                actionButton("Hang Up", systemImage: "phone.down.fill", color: .red) {
                    gateway.hangup(callId: call.callId)
                }
            }
            Spacer(minLength: 12)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    private func actionButton(
        _ title: String,
        systemImage: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(color)
                .foregroundStyle(.white)
                .clipShape(Capsule())
        }
    }
}
