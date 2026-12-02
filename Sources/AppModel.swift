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

struct CachedContact: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var fullName: String
    var phoneNumbers: [String]
    var initials: String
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
    @Published private(set) var selectedSimSlot = 1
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
    @Published private(set) var contacts: [CachedContact] = []
    @Published private(set) var isLoadingContacts = false
    @Published private(set) var contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
    @Published private(set) var contactsError: String?

    var hasContactsAccess: Bool {
        contactsStatusAllowsReading(contactsPermission)
    }

    private let hostKey = "manualHost"
    private let portKey = "manualPort"
    private let simSlotKey = "selectedSimSlot"
    private let callHistoryKey = "recentCallHistory"
    private let contactStore = CNContactStore()
    private let ringtonePlayer = RingtonePlayer()
    private var ringtoneSuppressedCallId: String?
    private var lastCallState: CallState?
    private var contactsLoadGeneration = 0
    private var contactsRequestInProgress = false
    private var contactsFetchTask: Task<[CachedContact], Error>?

    init() {
        manualHost = UserDefaults.standard.string(forKey: "manualHost") ?? ""
        manualPort = UserDefaults.standard.string(forKey: "manualPort") ?? "8765"
        let savedSimSlot = UserDefaults.standard.integer(forKey: simSlotKey)
        selectedSimSlot = (1...2).contains(savedSimSlot) ? savedSimSlot : 1
        selectedRingtone = RingtoneOption(
            rawValue: UserDefaults.standard.string(forKey: "selectedRingtone") ?? ""
        ) ?? .classic
        if contactsStatusAllowsReading(contactsPermission) {
            contacts = readCachedContacts()
        }
        gateway.selectSim(slot: selectedSimSlot)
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

    func selectSimSlot(_ slot: Int) {
        guard (1...2).contains(slot) else { return }
        selectedSimSlot = slot
        UserDefaults.standard.set(slot, forKey: simSlotKey)
        gateway.selectSim(slot: slot)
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
        gateway.dial(number: number, simSlot: selectedSimSlot, subscriptionId: subscriptionId)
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
                        self.contactsLoadGeneration += 1
                        self.contactsFetchTask?.cancel()
                        self.contactsFetchTask = nil
                        self.contacts = []
                        self.isLoadingContacts = false
                        if let error {
                            self.contactsError = error.localizedDescription
                            print("Contacts permission request failed: \(error)")
                        }
                    }
                }
            }
        case .denied, .restricted:
            contactsLoadGeneration += 1
            contactsFetchTask?.cancel()
            contactsFetchTask = nil
            contacts = []
            isLoadingContacts = false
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
            contactsFetchTask?.cancel()
            contactsFetchTask = nil
            contacts = []
            isLoadingContacts = false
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
        contactsFetchTask?.cancel()
        let fetchTask = Task.detached(priority: .userInitiated) {
            try enumerateCachedContacts()
        }
        contactsFetchTask = fetchTask
        isLoadingContacts = true
        contactsError = nil

        Task { @MainActor [weak self] in
            do {
                let loadedContacts = try await fetchTask.value
                let currentPermission = CNContactStore.authorizationStatus(for: .contacts)
                guard let self,
                      self.contactsLoadGeneration == loadGeneration else { return }
                guard contactsStatusAllowsReading(currentPermission) else {
                    self.contactsFetchTask = nil
                    self.isLoadingContacts = false
                    self.contacts = []
                    self.contactsPermission = currentPermission
                    return
                }
                self.contactsFetchTask = nil
                self.isLoadingContacts = false
                self.contacts.removeAll(keepingCapacity: true)
                for start in stride(from: 0, to: loadedContacts.count, by: 128) {
                    guard self.contactsLoadGeneration == loadGeneration else { return }
                    let end = min(start + 128, loadedContacts.count)
                    self.contacts.append(contentsOf: loadedContacts[start..<end])
                    await Task.yield()
                }
                self.contactsError = nil
                self.contactsPermission = currentPermission
                _ = Task.detached(priority: .utility) {
                    do {
                        try persistCachedContacts(loadedContacts)
                    } catch {
                        print("Unable to cache contacts: \(error)")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      self.contactsLoadGeneration == loadGeneration else { return }
                self.contactsFetchTask = nil
                self.isLoadingContacts = false
                self.contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
                if !self.hasContactsAccess {
                    self.contacts = []
                }
                self.contactsError = error.localizedDescription
                print("Unable to load contacts: \(error)")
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

private enum ContactsCacheError: LocalizedError {
    case directoryUnavailable

    var errorDescription: String? {
        "The contacts cache directory is unavailable."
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

private func enumerateCachedContacts() throws -> [CachedContact] {
    let permission = CNContactStore.authorizationStatus(for: .contacts)
    guard contactsStatusAllowsReading(permission) else {
        throw ContactsLoadError.permissionChanged
    }

    let keys: [CNKeyDescriptor] = [
        CNContactIdentifierKey as CNKeyDescriptor,
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor
    ]
    let request = CNContactFetchRequest(keysToFetch: keys)
    let store = CNContactStore()
    var contactsByID: [String: CachedContact] = [:]
    var fingerprints = Set<String>()

    try store.enumerateContacts(with: request) { contact, stop in
        if Task.isCancelled {
            stop.pointee = true
            return
        }

        var seenNumbers = Set<String>()
        let phoneNumbers = contact.phoneNumbers.compactMap { labeledValue -> String? in
            let number = labeledValue.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !number.isEmpty, seenNumbers.insert(number).inserted else { return nil }
            return number
        }
        guard !phoneNumbers.isEmpty else { return }

        let formattedName = CNContactFormatter.string(from: contact, style: .fullName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = [contact.givenName, contact.familyName]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let fullName = [formattedName, fallbackName].compactMap { $0 }.first { !$0.isEmpty }
            ?? phoneNumbers[0]
        let normalizedNumbers = phoneNumbers
            .map { number in String(number.filter { $0.isNumber }) }
            .sorted()
        let fingerprint = "\(fullName.lowercased())|\(normalizedNumbers.joined(separator: ","))"
        guard fingerprints.insert(fingerprint).inserted else { return }

        let initials = String(
            fullName.split(whereSeparator: { $0.isWhitespace })
                .prefix(2)
                .compactMap { $0.first }
        ).uppercased()
        let identifier = contact.identifier.isEmpty ? fingerprint : contact.identifier
        contactsByID[identifier] = CachedContact(
            id: identifier,
            fullName: fullName,
            phoneNumbers: phoneNumbers,
            initials: initials
        )
    }
    try Task.checkCancellation()

    return contactsByID.values.sorted {
        let order = $0.fullName.localizedStandardCompare($1.fullName)
        return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
    }
}

private func contactsCacheURL() throws -> URL {
    guard let cacheDirectory = FileManager.default.urls(
        for: .cachesDirectory,
        in: .userDomainMask
    ).first else {
        throw ContactsCacheError.directoryUnavailable
    }
    try FileManager.default.createDirectory(
        at: cacheDirectory,
        withIntermediateDirectories: true
    )
    return cacheDirectory.appendingPathComponent("landialer-contacts.json")
}

private func readCachedContacts() -> [CachedContact] {
    do {
        let data = try Data(contentsOf: contactsCacheURL())
        return try JSONDecoder().decode([CachedContact].self, from: data)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return []
    } catch {
        print("Unable to read cached contacts: \(error)")
        return []
    }
}

private func persistCachedContacts(_ contacts: [CachedContact]) throws {
    let data = try JSONEncoder().encode(contacts)
    try data.write(to: contactsCacheURL(), options: .atomic)
}
