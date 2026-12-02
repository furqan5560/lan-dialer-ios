import Foundation
import Combine
import Contacts
import UIKit

enum RingtoneOption: String, CaseIterable, Identifiable, Hashable {
    case classic = "Classic"
    case bright = "Bright"
    case gentle = "Gentle"

    var id: String { rawValue }
}

@MainActor
final class AppModel: ObservableObject {
    let gateway = GatewayClient()
    let discovery = LANDiscovery()
    let notifications = NotificationRelay()

    @Published private(set) var otps: [OtpReceived] = []
    @Published private(set) var recentCalls: [RecentCallRecord] = []
    @Published var dialedNumber = ""
    @Published var dialedSelection: NSRange?
    @Published private(set) var activeCallNumber: String?
    @Published var selectedSimSlot = 1
    @Published var manualHost: String
    @Published var manualPort: String
    @Published var selectedRingtone: RingtoneOption {
        didSet {
            UserDefaults.standard.set(selectedRingtone.rawValue, forKey: "selectedRingtone")
            if let call = gateway.callState,
               call.state == .ringing,
               gateway.incomingCall?.callId == call.callId,
               ringtoneSuppressedCallId != call.callId {
                ringtonePlayer.play(selectedRingtone)
            }
        }
    }
    @Published private(set) var contacts: [CNContact] = []
    @Published private(set) var contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
    @Published private(set) var contactsError: String?

    var hasContactsAccess: Bool {
        contactsStatusAllowsReading(contactsPermission)
    }

    private let hostKey = "manualHost"
    private let portKey = "manualPort"
    private let callHistoryKey = "recentCallHistory"
    private let contactStore = CNContactStore()
    private let contactsQueue = DispatchQueue(label: "com.landialer.contacts", qos: .userInitiated)
    private let ringtonePlayer = RingtonePlayer()
    private var ringtoneSuppressedCallId: String?
    private var lastCallState: CallState?
    private var contactsLoadGeneration = 0
    private var contactsRequestInProgress = false

    init() {
        manualHost = UserDefaults.standard.string(forKey: "manualHost") ?? ""
        manualPort = UserDefaults.standard.string(forKey: "manualPort") ?? "8765"
        selectedRingtone = RingtoneOption(
            rawValue: UserDefaults.standard.string(forKey: "selectedRingtone") ?? ""
        ) ?? .classic
        if let savedHistory = UserDefaults.standard.data(forKey: callHistoryKey) {
            do {
                recentCalls = try JSONDecoder().decode([RecentCallRecord].self, from: savedHistory)
            } catch {
                print("Saved call history could not be decoded: \(error)")
            }
        }
        gateway.onOtpReceived = { [weak self] otp in
            self?.receive(otp)
        }
        gateway.onCallStateChanged = { [weak self] call in
            guard let self else { return }
            self.recordCallState(call)
            if let call,
               call.state == .ringing,
               self.gateway.incomingCall?.callId == call.callId {
                guard self.ringtoneSuppressedCallId != call.callId else { return }
                self.ringtoneSuppressedCallId = nil
                self.ringtonePlayer.play(self.selectedRingtone)
                return
            }
            if call == nil || call?.state == .ended {
                self.ringtoneSuppressedCallId = nil
                self.activeCallNumber = nil
            }
            let callAudioWillRun = call?.state == .dialing || call?.state == .active
            self.ringtonePlayer.stop(deactivateSession: !callAudioWillRun)
        }
        gateway.onCallActionRequested = { [weak self] callId in
            self?.ringtoneSuppressedCallId = callId
            let managedByCallKit = self?.gateway.callKitManager.activeCallUUID != nil
            self?.ringtonePlayer.stop(deactivateSession: !managedByCallKit)
        }
        gateway.onMissedCallsReceived = { [weak self] calls in
            self?.mergeMissedCalls(calls)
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
        gateway.connect(host: manualHost, port: port, force: true)
    }

    func connect(to host: DiscoveredHost) {
        manualHost = host.host
        manualPort = String(host.port)
        UserDefaults.standard.set(manualHost, forKey: hostKey)
        UserDefaults.standard.set(manualPort, forKey: portKey)
        gateway.connect(host: host.host, port: host.port, force: true)
    }

    func appendDigit(_ digit: String) {
        dialedNumber.append(digit)
        dialedSelection = NSRange(location: (dialedNumber as NSString).length, length: 0)
    }

    func deleteDigit() {
        guard !dialedNumber.isEmpty else { return }
        if let selection = dialedSelection,
           selection.length > 0,
           NSMaxRange(selection) <= (dialedNumber as NSString).length {
            dialedNumber = (dialedNumber as NSString).replacingCharacters(in: selection, with: "")
            dialedSelection = NSRange(location: selection.location, length: 0)
        } else {
            dialedNumber.removeLast()
            dialedSelection = NSRange(location: (dialedNumber as NSString).length, length: 0)
        }
    }

    func clearNumber() {
        dialedNumber = ""
        dialedSelection = NSRange(location: 0, length: 0)
    }

    func placeCall(number: String? = nil) {
        let number = number ?? dialedNumber
        guard !number.isEmpty else { return }
        guard gateway.phase == .connected else {
            print("Cannot place a call while disconnected from the gateway")
            return
        }
        activeCallNumber = number
        let subscriptionId = gateway.hostStatus?.sims.first {
            $0.slotIndex == selectedSimSlot - 1
        }?.subscriptionId
        gateway.dial(number: number, subscriptionId: subscriptionId)
    }

    func requestContactsAccess() {
        contactsError = nil
        contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
        if hasContactsAccess {
            loadContacts()
            return
        }
        switch contactsPermission {
        case .notDetermined:
            guard !contactsRequestInProgress else { return }
            contactsRequestInProgress = true
            contactStore.requestAccess(for: .contacts) { [weak self] granted, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.contactsRequestInProgress = false
                    self.contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
                    if granted, self.hasContactsAccess {
                        self.loadContacts()
                    } else {
                        self.contacts = []
                        if let error {
                            self.contactsError = error.localizedDescription
                            print("Contacts permission request failed: \(error)")
                        }
                    }
                }
            }
        case .denied, .restricted:
            contactsLoadGeneration += 1
            contacts = []
            contactsError = nil
        @unknown default:
            contactsError = "Contacts permission status is unavailable."
        }
    }

    func refreshContactsPermission() {
        let currentPermission = CNContactStore.authorizationStatus(for: .contacts)
        if currentPermission == contactsPermission {
            if hasContactsAccess, contactsStatusIsLimited(currentPermission) {
                loadContacts()
            }
            return
        }
        contactsPermission = currentPermission
        if hasContactsAccess {
            loadContacts()
        } else {
            contactsLoadGeneration += 1
            contacts = []
            contactsError = nil
        }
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

    private func recordCallState(_ state: CallState?) {
        guard let state else {
            lastCallState = nil
            return
        }

        switch state.state {
        case .ringing:
            if let incoming = gateway.incomingCall, incoming.callId == state.callId {
                upsertRecentCall(
                    callId: incoming.callId,
                    number: incoming.number,
                    displayName: incoming.displayName,
                    timestampMs: nil,
                    missed: false,
                    simSlot: incoming.simSlot,
                    simLabel: incoming.simLabel
                )
            }
        case .active:
            if let incoming = gateway.incomingCall, incoming.callId == state.callId {
                upsertRecentCall(
                    callId: incoming.callId,
                    number: incoming.number,
                    displayName: incoming.displayName,
                    timestampMs: nil,
                    missed: false,
                    simSlot: incoming.simSlot,
                    simLabel: incoming.simLabel
                )
            } else if let number = activeCallNumber {
                recordOutgoingCall(callId: state.callId, number: number)
            }
        case .dialing:
            if let number = activeCallNumber {
                recordOutgoingCall(callId: state.callId, number: number)
            }
        case .ended:
            if lastCallState?.callId == state.callId, lastCallState?.state == .ringing,
               let index = recentCalls.firstIndex(where: { $0.callId == state.callId }) {
                recentCalls[index].missed = true
                saveCallHistory()
            }
        case .idle:
            break
        }
        lastCallState = state
    }

    private func recordOutgoingCall(callId: String, number: String) {
        let sim = gateway.hostStatus?.sims.first { $0.slotIndex == selectedSimSlot - 1 }
        upsertRecentCall(
            callId: callId,
            number: number,
            displayName: nil,
            timestampMs: nil,
            missed: false,
            simSlot: selectedSimSlot,
            simLabel: sim?.displayName.isEmpty == false ? sim?.displayName : sim?.carrierName
        )
    }

    private func mergeMissedCalls(_ calls: [MissedCallRecord]) {
        guard !calls.isEmpty else { return }
        for call in calls {
            upsertRecentCall(
                callId: call.id,
                number: call.number,
                displayName: call.displayName,
                timestampMs: call.timestampMs,
                missed: true,
                simSlot: call.simSlot,
                simLabel: call.simLabel,
                persist: false
            )
        }
        saveCallHistory()
    }

    private func upsertRecentCall(
        callId: String,
        number: String,
        displayName: String?,
        timestampMs: Int64?,
        missed: Bool,
        simSlot: Int?,
        simLabel: String?,
        persist: Bool = true
    ) {
        let existing = recentCalls.first { $0.callId == callId }
        let record = RecentCallRecord(
            callId: callId,
            number: number,
            displayName: displayName ?? existing?.displayName,
            timestampMs: timestampMs ?? existing?.timestampMs ?? Int64(Date().timeIntervalSince1970 * 1_000),
            missed: missed || existing?.missed == true,
            simSlot: simSlot ?? existing?.simSlot,
            simLabel: simLabel ?? existing?.simLabel
        )
        recentCalls = ([record] + recentCalls.filter { $0.callId != callId })
            .sorted { $0.timestampMs > $1.timestampMs }
            .prefix(100)
            .map { $0 }
        if persist {
            saveCallHistory()
        }
    }

    private func saveCallHistory() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(recentCalls), forKey: callHistoryKey)
        } catch {
            print("Unable to save call history: \(error)")
        }
    }

    private func loadContacts() {
        guard hasContactsAccess else { return }
        contactsLoadGeneration += 1
        let loadGeneration = contactsLoadGeneration
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        let store = contactStore
        contactsQueue.async { [weak self] in
            do {
                let permission = CNContactStore.authorizationStatus(for: .contacts)
                guard contactsStatusAllowsReading(permission) else {
                    throw ContactsLoadError.permissionChanged
                }
                var loadedContacts: [CNContact] = []
                try store.enumerateContacts(with: request) { contact, _ in
                    if !contact.phoneNumbers.isEmpty {
                        loadedContacts.append(contact)
                    }
                }
                loadedContacts.sort {
                    let left = CNContactFormatter.string(from: $0, style: .fullName) ?? $0.givenName
                    let right = CNContactFormatter.string(from: $1, style: .fullName) ?? $1.givenName
                    return left.localizedStandardCompare(right) == .orderedAscending
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.contactsLoadGeneration == loadGeneration,
                          self.hasContactsAccess else { return }
                    self.contacts = loadedContacts
                    self.contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
                    self.contactsError = nil
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.contactsLoadGeneration == loadGeneration else { return }
                    self.contacts = []
                    self.contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
                    self.contactsError = error.localizedDescription
                    print("Unable to load contacts: \(error)")
                }
            }
        }
    }
}

private enum ContactsLoadError: LocalizedError {
    case permissionChanged

    var errorDescription: String? {
        "Contacts permission changed while loading. Reopen the Contacts tab to try again."
    }
}

private func contactsStatusAllowsReading(_ status: CNAuthorizationStatus) -> Bool {
    if status == .authorized {
        return true
    }
    if #available(iOS 18.0, *), status == .limited {
        return true
    }
    return false
}

private func contactsStatusIsLimited(_ status: CNAuthorizationStatus) -> Bool {
    if #available(iOS 18.0, *), status == .limited {
        return true
    }
    return false
}
