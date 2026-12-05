import SwiftUI
import UIKit

struct DialpadView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var discovery: LANDiscovery
    let onOpenSettings: () -> Void

    private let rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["*", "0", "#"]]

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.height < 620
            let veryCompact = geometry.size.height < 400
            let spacing: CGFloat = veryCompact ? 3 : compact ? 6 : 10
            let rowSpacing: CGFloat = veryCompact ? 2 : compact ? 5 : 8
            let verticalPadding: CGFloat = veryCompact ? 4 : 16
            let fixedContentHeight: CGFloat = (veryCompact ? 40 : 42)
                + 38
                + (veryCompact ? 34 : 48)
                + (compact ? 40 : 50)
                + spacing * 4
                + rowSpacing * 3
                + verticalPadding
            let availableKeypadHeight = geometry.size.height - fixedContentHeight
            let keyHeight = min(64, max(44, availableKeypadHeight / 5.6))

            VStack(spacing: spacing) {
                connectionBar(compact: veryCompact)
                simSelector()
                numberEntry(compact: veryCompact)
                keypad(buttonHeight: keyHeight, rowSpacing: rowSpacing, compact: compact)
                actionRow(compact: compact)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, veryCompact ? 3 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                LinearGradient(
                    colors: [Color(.systemBackground), Color.blue.opacity(0.055)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea(.container, edges: .top)
            }
        }
    }

    private func connectionBar(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Text("LANDialer")
                .font(compact ? .headline.weight(.bold) : .title3.weight(.bold))
            Spacer(minLength: 4)
            Menu {
                if discovery.hosts.isEmpty {
                    Text("No gateways found")
                } else {
                    ForEach(discovery.hosts) { host in
                        Button {
                            model.connect(to: host)
                        } label: {
                            Label("\(host.name) · \(host.endpoint)", systemImage: "wifi")
                        }
                    }
                }
                Button {
                    model.connectManually()
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                }
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(gateway.phase == .connected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(gateway.phase == .connected ? "Connected" : "Offline")
                            .font(.caption.weight(.semibold))
                        if let endpoint = gateway.endpoint {
                            Text(endpoint)
                                .font(.caption2)
                                .lineLimit(1)
                        }
                    }
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(GlassButtonStyle(cornerRadius: 24))
            .accessibilityLabel("Gateway connection")

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(.headline)
                    .frame(width: compact ? 36 : 42, height: compact ? 36 : 42)
                    .foregroundStyle(.primary)
            }
            .buttonStyle(GlassButtonStyle(cornerRadius: 22))
            .accessibilityLabel("Settings")
        }
    }

    private func simSelector() -> some View {
        let sims = gateway.hostStatus?.sims ?? []
        return HStack(spacing: 8) {
            ForEach(1...2, id: \.self) { slot in
                let sim = sims.first { $0.slotIndex == slot - 1 }
                Button {
                    model.selectSimSlot(slot)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Text(simLabel(slot: slot, sim: sim))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .foregroundStyle(.primary)
                }
                .buttonStyle(GlassButtonStyle(
                    tint: model.selectedSimSlot == slot ? .blue : .primary,
                    cornerRadius: 12
                ))
            }
        }
    }

    private func simLabel(slot: Int, sim: SimInfo?) -> String {
        let carrier = sim?.carrierName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let carrier, !carrier.isEmpty {
            return "SIM \(slot) · \(carrier)"
        }
        let displayName = sim?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let displayName, !displayName.isEmpty {
            return displayName
        }
        return "SIM \(slot)"
    }

    private func numberEntry(compact: Bool) -> some View {
        DialedNumberField(text: $model.dialedNumber, selection: $model.dialedSelection)
            .frame(height: compact ? 34 : 48)
            .accessibilityLabel("Phone number")
    }

    private func keypad(buttonHeight: CGFloat, rowSpacing: CGFloat, compact: Bool) -> some View {
        VStack(spacing: rowSpacing) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(spacing: compact ? 8 : 12) {
                    ForEach(rows[rowIndex], id: \.self) { digit in
                        Button {
                            model.appendDigit(digit)
                        } label: {
                            Text(digit)
                                .font(.system(
                                    size: min(compact ? 22 : 26, max(16, buttonHeight * 0.68)),
                                    weight: .medium,
                                    design: .rounded
                                ))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .frame(height: buttonHeight)
                        }
                        .buttonStyle(GlassButtonStyle(cornerRadius: 32))
                        .accessibilityLabel(digit)
                    }
                }
            }
        }
    }

    private func actionRow(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Button(action: model.deleteDigit) {
                Image(systemName: "delete.left")
                    .font(compact ? .body : .title3)
                    .frame(width: compact ? 46 : 54, height: compact ? 40 : 50)
                    .foregroundStyle(.primary)
            }
            .buttonStyle(GlassButtonStyle(cornerRadius: 15))
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.6)
                    .onEnded { _ in
                        model.clearNumber()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
            )
            .accessibilityLabel("Delete last digit; hold to clear number")

            Button {
                if gateway.phase == .connected {
                    model.placeCall()
                } else {
                    onOpenSettings()
                }
            } label: {
                Label(
                    gateway.phase == .connected ? "Call" : "Connect to gateway",
                    systemImage: gateway.phase == .connected ? "phone.fill" : "wifi"
                )
                .font(compact ? .subheadline.weight(.semibold) : .headline)
                .foregroundStyle(gateway.phase == .connected ? Color.green : Color.blue)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(height: compact ? 40 : 50)
            }
            .buttonStyle(GlassButtonStyle(
                tint: gateway.phase == .connected ? .green : .blue,
                cornerRadius: 25
            ))
            .disabled(gateway.phase == .connected && model.dialedNumber.isEmpty)
            .opacity(gateway.phase == .connected && model.dialedNumber.isEmpty ? 0.48 : 1)
            .accessibilityHint(
                gateway.phase == .connected
                    ? "Places a call using the selected SIM"
                    : "Opens Settings to connect to a gateway"
            )
        }
    }
}

private struct DialedNumberField: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.textDidChange(_:)), for: .editingChanged)
        field.keyboardType = .phonePad
        field.inputView = UIView(frame: .zero)
        field.textContentType = .telephoneNumber
        field.font = .systemFont(ofSize: 28, weight: .light)
        field.textColor = .label
        field.textAlignment = .center
        field.adjustsFontSizeToFitWidth = true
        field.minimumFontSize = 17
        field.placeholder = "Enter number"
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.returnKeyType = .done
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text {
            field.text = text
        }
        guard let selection,
              selection.location <= (text as NSString).length,
              NSMaxRange(selection) <= (text as NSString).length,
              let start = field.position(from: field.beginningOfDocument, offset: selection.location),
              let end = field.position(from: start, offset: selection.length) else {
            return
        }
        field.selectedTextRange = field.textRange(from: start, to: end)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: DialedNumberField

        init(_ parent: DialedNumberField) {
            self.parent = parent
        }

        @objc func textDidChange(_ field: UITextField) {
            parent.text = field.text ?? ""
        }

        func textFieldDidChangeSelection(_ field: UITextField) {
            guard let selected = field.selectedTextRange else { return }
            let location = field.offset(from: field.beginningOfDocument, to: selected.start)
            let length = field.offset(from: selected.start, to: selected.end)
            parent.selection = NSRange(location: location, length: length)
        }
    }
}

struct CallScreen: View {
    let call: CallState
    let incomingCall: IncomingCall?
    let outgoingNumber: String?
    @ObservedObject var gateway: GatewayClient
    @State private var activeSince = Date()

    var body: some View {
        let incoming = incomingCall?.callId == call.callId ? incomingCall : nil
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: call.state == .ringing ? "phone.arrow.down.left" : "phone.fill")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.blue)
                .frame(width: 92, height: 92)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.45)))
            Text(call.state == .ringing ? "Incoming call" : call.state == .dialing ? "Calling" : "Call")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(incoming?.displayName ?? incoming?.number ?? outgoingNumber ?? "Unknown caller")
                .font(.largeTitle.weight(.medium))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            if let number = incoming?.number, incoming?.displayName != nil {
                Text(number)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(spacing: 12) {
                    Text(call.state == .active ? duration(at: context.date) : call.state.rawValue)
                        .font(.title3.monospacedDigit().weight(.medium))
                    HStack(spacing: 18) {
                        Label("RX \(gateway.rxPackets)", systemImage: "waveform")
                        Label("TX \(gateway.txPackets)", systemImage: "mic")
                    }
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    Text(gateway.audioStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }

            Spacer()
            if call.state == .ringing {
                HStack(spacing: 14) {
                    callAction("Decline", icon: "phone.down.fill", color: .red) {
                        gateway.reject(callId: call.callId)
                    }
                    callAction("Answer", icon: "phone.fill", color: .green) {
                        gateway.answer(callId: call.callId)
                    }
                }
            } else {
                HStack(spacing: 14) {
                    callAction(
                        gateway.isClientMuted ? "Unmute" : "Mute",
                        icon: gateway.isClientMuted ? "mic.slash.fill" : "mic.fill",
                        color: gateway.isClientMuted ? .orange : .primary
                    ) {
                        gateway.setClientMute(!gateway.isClientMuted)
                    }
                    callAction(
                        gateway.speakerEnabled ? "Speaker" : "Earpiece",
                        icon: gateway.speakerEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                        color: gateway.speakerEnabled ? .blue : .primary
                    ) {
                        gateway.setSpeakerEnabled(!gateway.speakerEnabled)
                    }
                }
                callAction("End call", icon: "phone.down.fill", color: .red) {
                    gateway.hangup(callId: call.callId)
                }
            }
            Spacer(minLength: 10)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(
                colors: [Color(.systemBackground), Color.blue.opacity(0.08)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .onChange(of: call.state) { state in
            if state == .active {
                activeSince = Date()
            }
        }
    }

    private func duration(at date: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(activeSince)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func callAction(
        _ title: String,
        icon: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(color)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
        }
        .buttonStyle(GlassButtonStyle(tint: color, cornerRadius: 27))
    }
}
