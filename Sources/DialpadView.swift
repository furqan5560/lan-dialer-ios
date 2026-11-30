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

                    if let call = gateway.callState, call.state != .idle, call.state != .ended {
                        CallOverlay(call: call, incomingCall: gateway.incomingCall, gateway: gateway)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: 16)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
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

private struct CallOverlay: View {
    let call: CallState
    let incomingCall: IncomingCall?
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        let details = incomingCall?.callId == call.callId ? incomingCall : nil
        VStack(spacing: 12) {
            Text(details?.displayName ?? details?.number ?? "Call")
                .font(.headline)
            if let number = details?.number, details?.displayName != nil {
                Text(number).font(.subheadline).foregroundStyle(.secondary)
            }
            Text(call.state.rawValue).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                if call.state == .ringing {
                    actionButton("Answer", color: .green) { gateway.answer(callId: call.callId) }
                    actionButton("Reject", color: .red) { gateway.reject(callId: call.callId) }
                } else {
                    actionButton("Hang up", color: .red) { gateway.hangup(callId: call.callId) }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func actionButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(color)
            .foregroundStyle(.white)
            .clipShape(Capsule())
    }
}
