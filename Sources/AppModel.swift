import Foundation
import Combine
import UIKit

@MainActor
final class AppModel: ObservableObject {
    let gateway = GatewayClient()
    let discovery = LANDiscovery()
    let notifications = NotificationRelay()

    @Published private(set) var otps: [OtpReceived] = []
    @Published var dialedNumber = ""
    @Published private(set) var activeCallNumber: String?
    @Published var selectedSimSlot = 1
    @Published var manualHost: String
    @Published var manualPort: String

    private let hostKey = "manualHost"
    private let portKey = "manualPort"

    init() {
        manualHost = UserDefaults.standard.string(forKey: "manualHost") ?? ""
        manualPort = UserDefaults.standard.string(forKey: "manualPort") ?? "8765"
        gateway.onOtpReceived = { [weak self] otp in
            self?.receive(otp)
        }
        discovery.onHostDiscovered = { [weak self] host in
            guard let self, self.manualHost.isEmpty, self.gateway.endpoint == nil else { return }
            self.gateway.connect(host: host.host, port: host.port)
        }
        notifications.configure()
        discovery.start()

        if !manualHost.isEmpty, let port = Int(manualPort) {
            gateway.connect(host: manualHost, port: port)
        }
    }

    func connectManually() {
        guard let port = Int(manualPort), (1...65_535).contains(port) else {
            print("Invalid WebSocket port: \(manualPort)")
            return
        }
        UserDefaults.standard.set(manualHost, forKey: hostKey)
        UserDefaults.standard.set(manualPort, forKey: portKey)
        gateway.connect(host: manualHost, port: port)
    }

    func connect(to host: DiscoveredHost) {
        manualHost = host.host
        manualPort = String(host.port)
        UserDefaults.standard.set(manualHost, forKey: hostKey)
        UserDefaults.standard.set(manualPort, forKey: portKey)
        gateway.connect(host: host.host, port: host.port)
    }

    func appendDigit(_ digit: String) {
        dialedNumber.append(digit)
    }

    func deleteDigit() {
        guard !dialedNumber.isEmpty else { return }
        dialedNumber.removeLast()
    }

    func placeCall() {
        guard !dialedNumber.isEmpty else { return }
        activeCallNumber = dialedNumber
        let subscriptionId = gateway.hostStatus?.sims.first {
            $0.slotIndex == selectedSimSlot - 1
        }?.subscriptionId
        gateway.dial(number: dialedNumber, subscriptionId: subscriptionId)
    }

    func copy(_ otp: OtpReceived) {
        UIPasteboard.general.string = otp.code
    }

    private func receive(_ otp: OtpReceived) {
        otps.removeAll { $0.id == otp.id }
        otps.insert(otp, at: 0)
        otps = Array(otps.prefix(20))
        notifications.schedule(for: otp)
    }
}
