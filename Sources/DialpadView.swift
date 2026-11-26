import SwiftUI

struct DialpadView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                ConnectionPill(gateway: gateway)

                simSelector
                numberEntry
                keypad
                callButton

                if let call = gateway.callState, call.state != .idle, call.state != .ended {
                    CallOverlay(call: call, gateway: gateway)
                }
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("LANDialer")
        }
    }

    private var simSelector: some View {
        let sims = gateway.hostStatus?.activeSims ?? []
        return HStack(spacing: 10) {
            if sims.isEmpty {
                ForEach(1...2, id: \.self) { slot in
                    simChip(slot: slot, title: "SIM \(slot)", enabled: false)
                }
            } else {
                ForEach(sims) { sim in
                    simChip(
                        slot: sim.simSlot,
                        title: sim.label.isEmpty ? "SIM \(sim.simSlot)" : sim.label,
                        enabled: true
                    )
                }
            }
        }
    }

    private func simChip(slot: Int, title: String, enabled: Bool) -> some View {
        Button {
            model.selectedSimSlot = slot
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                if let sim = gateway.hostStatus?.activeSims.first(where: { $0.simSlot == slot }),
                   !sim.carrierName.isEmpty {
                    Text(sim.carrierName).font(.caption2)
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
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        VStack(spacing: 12) {
            Text(call.callerName ?? call.callerNumber ?? "Call")
                .font(.headline)
            if let number = call.callerNumber, call.callerName != nil {
                Text(number).font(.subheadline).foregroundStyle(.secondary)
            }
            Text(call.state.rawValue).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                if call.state == .ringing {
                    actionButton("Answer", color: .green, action: gateway.answer)
                    actionButton("Reject", color: .red, action: gateway.reject)
                } else {
                    actionButton("Hang up", color: .red, action: gateway.hangup)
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
