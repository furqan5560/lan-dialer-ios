import SwiftUI
import UIKit

private struct DialpadKey: Identifiable {
    let digit: String
    let letters: String

    var id: String { digit }
}

struct DialpadView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var discovery: LANDiscovery
    let onOpenSettings: () -> Void

    @State private var suppressNextZeroTap = false
    @State private var suppressNextDeleteTap = false

    private let rows: [[DialpadKey]] = [
        [
            DialpadKey(digit: "1", letters: ""),
            DialpadKey(digit: "2", letters: "ABC"),
            DialpadKey(digit: "3", letters: "DEF")
        ],
        [
            DialpadKey(digit: "4", letters: "GHI"),
            DialpadKey(digit: "5", letters: "JKL"),
            DialpadKey(digit: "6", letters: "MNO")
        ],
        [
            DialpadKey(digit: "7", letters: "PQRS"),
            DialpadKey(digit: "8", letters: "TUV"),
            DialpadKey(digit: "9", letters: "WXYZ")
        ],
        [
            DialpadKey(digit: "*", letters: ""),
            DialpadKey(digit: "0", letters: "+"),
            DialpadKey(digit: "#", letters: "")
        ]
    ]

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let width = geometry.size.width
            let compact = height < 660
            let headerHeight: CGFloat = compact ? 58 : 70
            let displayHeight: CGFloat = compact ? 54 : 76
            let verticalChrome: CGFloat = headerHeight + displayHeight + (compact ? 28 : 44)
            let maxKeyByHeight = (height - verticalChrome - 68) / 5.0
            let maxKeyByWidth = (width - 56 - 2 * 20) / 3.0
            let minKeySize: CGFloat = height < 500 ? 40 : 52
            let keySize = max(minKeySize, min(82, min(maxKeyByHeight, maxKeyByWidth)))
            let columnSpacing = max(14, min(28, keySize * 0.28))
            let rowSpacing = max(8, min(18, keySize * 0.20))

            if height < 500 {
                ScrollView(showsIndicators: false) {
                    dialpadColumn(
                        compact: true,
                        keySize: keySize,
                        columnSpacing: columnSpacing,
                        rowSpacing: rowSpacing
                    )
                    .frame(minHeight: height)
                }
                .background(Color(.systemBackground).ignoresSafeArea())
            } else {
                dialpadColumn(
                    compact: compact,
                    keySize: keySize,
                    columnSpacing: columnSpacing,
                    rowSpacing: rowSpacing
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground).ignoresSafeArea())
            }
        }
    }

    private func dialpadColumn(
        compact: Bool,
        keySize: CGFloat,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat
    ) -> some View {
        VStack(spacing: 0) {
            topStatusStrip(compact: compact)
                .padding(.top, compact ? 4 : 8)

            Spacer(minLength: compact ? 4 : 12)

            numberDisplay(compact: compact)
                .padding(.horizontal, 24)
                .padding(.bottom, compact ? 10 : 18)

            VStack(spacing: rowSpacing) {
                ForEach(rows.indices, id: \.self) { rowIndex in
                    HStack(spacing: columnSpacing) {
                        ForEach(rows[rowIndex]) { key in
                            keypadButton(key, keySize: keySize)
                        }
                    }
                }

                callActionRow(keySize: keySize, columnSpacing: columnSpacing)
                    .padding(.top, compact ? 2 : 6)
            }

            Spacer(minLength: compact ? 8 : 18)
        }
    }

    private func topStatusStrip(compact: Bool) -> some View {
        VStack(spacing: compact ? 6 : 8) {
            HStack(spacing: 8) {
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
                    HStack(spacing: 6) {
                        Circle()
                            .fill(connectionStatusColor)
                            .frame(width: 7, height: 7)
                        Text(connectionStatusLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let endpoint = gateway.endpoint {
                            Text("· \(endpoint)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(.secondarySystemFill), in: Capsule())
                }
                .accessibilityLabel("Gateway connection")

                Spacer(minLength: 8)

                simMenuPill
            }
            .padding(.horizontal, 18)
        }
    }

    private var connectionStatusLabel: String {
        switch gateway.phase {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .reconnecting: return "Reconnecting…"
        case .searching: return "Searching"
        }
    }

    private var connectionStatusColor: Color {
        switch gateway.phase {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .searching: return .secondary
        }
    }

    private var simMenuPill: some View {
        let sims = gateway.hostStatus?.sims ?? []
        let slots = sims.isEmpty ? [1, 2] : sims.map(\.slotIndex)
        let activeSim = sims.first { $0.slotIndex == model.selectedSimSlot }
        return Menu {
            ForEach(slots, id: \.self) { slot in
                let sim = sims.first { $0.slotIndex == slot }
                Button {
                    model.selectSimSlot(slot)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Label(
                        simLabel(slot: slot, sim: sim),
                        systemImage: model.selectedSimSlot == slot ? "checkmark" : "simcard"
                    )
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(shortSimBadge(slot: model.selectedSimSlot, sim: activeSim))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemFill), in: Capsule())
        }
        .accessibilityLabel("Select SIM slot")
    }

    private func shortSimBadge(slot: Int, sim: SimInfo?) -> String {
        let carrier = sim?.carrierName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let carrier, !carrier.isEmpty {
            return "SIM \(slot) · \(carrier)"
        }
        let displayName = sim?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let displayName, !displayName.isEmpty, displayName != "SIM \(slot)" {
            return "SIM \(slot) · \(displayName)"
        }
        return "SIM \(slot)"
    }

    private func simLabel(slot: Int, sim: SimInfo?) -> String {
        let carrier = sim?.carrierName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let carrier, !carrier.isEmpty {
            return "SIM \(slot) · \(carrier)"
        }
        let displayName = sim?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let displayName, !displayName.isEmpty, displayName != "SIM \(slot)" {
            return "SIM \(slot) · \(displayName)"
        }
        return "SIM \(slot)"
    }

    private func numberDisplay(compact: Bool) -> some View {
        VStack(spacing: 4) {
            DialedNumberField(
                text: $model.dialedNumber,
                selection: $model.dialedSelection,
                fontSize: compact ? 30 : 36
            )
            .frame(height: compact ? 38 : 48)
            .accessibilityLabel("Phone number")

            Text(matchedContactName ?? (gateway.phase == .connected ? " " : "Gateway offline · tap status to connect"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var matchedContactName: String? {
        model.matchedContactName(for: model.dialedNumber)
    }

    private func keypadButton(_ key: DialpadKey, keySize: CGFloat) -> some View {
        let button = Button {
            if key.digit == "0" && suppressNextZeroTap {
                suppressNextZeroTap = false
                return
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.appendDigit(key.digit)
        } label: {
            VStack(spacing: 1) {
                if key.digit == "*" || key.digit == "#" {
                    Text(key.digit)
                        .font(.system(size: keySize * 0.42, weight: .regular))
                        .foregroundStyle(.primary)
                        .offset(y: key.digit == "*" ? keySize * 0.04 : 0)
                } else {
                    Text(key.digit)
                        .font(.system(size: keySize * 0.43, weight: .regular))
                        .foregroundStyle(.primary)
                    Text(key.letters.isEmpty ? " " : key.letters)
                        .font(.system(
                            size: key.digit == "0" ? keySize * 0.19 : keySize * 0.135,
                            weight: key.digit == "0" ? .medium : .semibold
                        ))
                        .tracking(key.digit == "0" ? 0 : 1.5)
                        .foregroundStyle(.primary)
                        .opacity(key.letters.isEmpty ? 0 : 1)
                }
            }
            .frame(width: keySize, height: keySize)
            .contentShape(Circle())
        }
        .buttonStyle(NativeDialpadCircleStyle())
        .accessibilityLabel(key.letters.isEmpty ? key.digit : "\(key.digit), \(key.letters)")

        return Group {
            if key.digit == "0" {
                button.simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45)
                        .onEnded { _ in
                            suppressNextZeroTap = true
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            model.appendDigit("+")
                        }
                )
            } else {
                button
            }
        }
    }

    private func callActionRow(keySize: CGFloat, columnSpacing: CGFloat) -> some View {
        let isConnected = gateway.phase == .connected
        let canRecallLast = isConnected && model.dialedNumber.isEmpty && !model.recentCalls.isEmpty

        return HStack(spacing: columnSpacing) {
            Color.clear
                .frame(width: keySize, height: keySize)
                .accessibilityHidden(true)

            Button {
                if !isConnected {
                    onOpenSettings()
                } else if model.dialedNumber.isEmpty {
                    if let last = model.recentCalls.first?.number, !last.isEmpty {
                        model.dialedNumber = last
                        model.dialedSelection = NSRange(location: (last as NSString).length, length: 0)
                    }
                } else {
                    model.placeCall()
                }
            } label: {
                Image(systemName: "phone.fill")
                    .font(.system(size: keySize * 0.37, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: keySize, height: keySize)
                    .background(
                        Circle().fill(isConnected ? Color.green : Color.green.opacity(0.45))
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(CallCircleButtonStyle())
            .disabled(isConnected && model.dialedNumber.isEmpty && !canRecallLast)
            .opacity(isConnected && model.dialedNumber.isEmpty && !canRecallLast ? 0.55 : 1)
            .accessibilityLabel(isConnected ? "Call" : "Connect to gateway")
            .accessibilityHint(
                isConnected
                    ? "Places a call using SIM \(model.selectedSimSlot)"
                    : "Opens Settings to connect to a gateway"
            )

            Group {
                if model.dialedNumber.isEmpty {
                    Color.clear
                        .frame(width: keySize, height: keySize)
                        .accessibilityHidden(true)
                } else {
                    Button {
                        if suppressNextDeleteTap {
                            suppressNextDeleteTap = false
                            return
                        }
                        model.deleteDigit()
                    } label: {
                        Image(systemName: "delete.left.fill")
                            .font(.system(size: keySize * 0.30, weight: .regular))
                            .foregroundStyle(.secondary)
                            .frame(width: keySize, height: keySize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.55)
                            .onEnded { _ in
                                suppressNextDeleteTap = true
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                model.clearNumber()
                            }
                    )
                    .accessibilityLabel("Delete")
                    .accessibilityHint("Deletes last digit; hold to clear number")
                }
            }
        }
    }
}

private struct NativeDialpadCircleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle().fill(
                    configuration.isPressed
                        ? Color(.tertiarySystemFill)
                        : Color(.secondarySystemFill)
                )
            )
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct CallCircleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? -0.08 : 0)
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct DialedNumberField: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange?
    var fontSize: CGFloat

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
        field.font = .systemFont(ofSize: fontSize, weight: .regular)
        field.textColor = .label
        field.textAlignment = .center
        field.adjustsFontSizeToFitWidth = true
        field.minimumFontSize = 18
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.returnKeyType = .done
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.font?.pointSize != fontSize {
            field.font = .systemFont(ofSize: fontSize, weight: .regular)
        }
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
            if let simLabel = incoming?.simLabel, !simLabel.isEmpty {
                Text(simLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color(.secondarySystemFill), in: Capsule())
            }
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
