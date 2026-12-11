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

    @Published private(set) var isAuthenticated = false
    @Published private(set) var smsItems: [SyncedSmsItem] = []
    @Published private(set) var isAppActive = true
    @Published private(set) var isOtpTabSelected = false
    @Published private(set) var isOtpHotspotRestricted = false
    @Published private(set) var isOnDirectHotspot = false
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
    private let lastHostKey = "lastDiscoveredHost"
    private let lastPortKey = "lastDiscoveredPort"
    private let simSlotKey = "selectedSimSlot"
    private let callHistoryKey = "recentCallHistory"
    private let smsHistoryKey = "syncedSmsHistory"
    private let legacyOtpHistoryKey = "otpHistory"
    private let contactStore = CNContactStore()
    private let ringtonePlayer = RingtonePlayer()
    private var ringtoneSuppressedCallId: String?
    private var locallyAnsweredCallIds: Set<String> = []
    private var dialRequestInFlight = false
    private var dialResetTask: Task<Void, Never>?
    private var hasAttemptedContactsLoad = false
    private var contactLookupEntries: [(digits: String, name: String)] = []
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
            rebuildContactLookupIndex()
        }
        gateway.selectSim(slot: selectedSimSlot)
        if let savedHistory = UserDefaults.standard.data(forKey: callHistoryKey) {
            do {
                recentCalls = try JSONDecoder().decode([RecentCallRecord].self, from: savedHistory)
            } catch {
                AppLog.error("Saved call history could not be decoded: \(error)")
            }
        }
        gateway.onSmsReceived = { [weak self] item in
            self?.receive(item, shouldNotify: true)
        }
        gateway.onSmsListReceived = { [weak self] items in
            self?.mergeSmsHistory(items)
        }
        gateway.onOtpHotspotRestrictionChanged = { [weak self] isRestricted in
            self?.isOtpHotspotRestricted = isRestricted
        }
        gateway.onHotspotConnectionChanged = { [weak self] isOnHotspot in
            self?.isOnDirectHotspot = isOnHotspot
        }
        isOtpHotspotRestricted = gateway.isOtpHotspotRestricted
        isOnDirectHotspot = gateway.isOnDirectHotspot
        gateway.onCallStateChanged = { [weak self] call in
            guard let self else { return }
            if call != nil {
                self.dialRequestInFlight = false
                self.dialResetTask?.cancel()
                self.dialResetTask = nil
            }
            self.recordCallState(call)
            let ringTarget = self.gateway.ringStatus?.ringTarget ?? self.gateway.incomingCall?.ringTarget
            let callKitOwnsIncoming = self.gateway.callKitManager.activeCallUUID != nil
            if let call,
               call.state == .ringing,
               ringTarget == "client",
               !callKitOwnsIncoming,
               self.gateway.incomingCall?.callId == call.callId {
                guard self.ringtoneSuppressedCallId != call.callId else { return }
                self.ringtoneSuppressedCallId = nil
                self.ringtonePlayer.play(self.selectedRingtone)
                return
            }
            if call == nil || call?.state == .ended || call?.state == .idle {
                self.ringtoneSuppressedCallId = nil
                self.activeCallNumber = nil
            }
            let callAudioWillRun = call?.state == .dialing || call?.state == .active
            self.ringtonePlayer.stop(deactivateSession: !callAudioWillRun)
        }
        gateway.onRingStatusChanged = { [weak self] status in
            guard let self else { return }
            let callKitOwnsIncoming = self.gateway.callKitManager.activeCallUUID != nil
            if status.ringTarget == "client" && status.state == "ringing"
                && !callKitOwnsIncoming
                && self.ringtoneSuppressedCallId != status.callId {
                self.ringtonePlayer.play(self.selectedRingtone)
            } else {
                let callAudioWillRun = self.gateway.callState?.state == .dialing
                    || self.gateway.callState?.state == .active
                self.ringtonePlayer.stop(deactivateSession: !callAudioWillRun)
            }
        }
        gateway.onRingCancelled = { [weak self] cancelled in
            guard let self else { return }
            self.ringtoneSuppressedCallId = cancelled.callId
            if cancelled.reason == "ANSWERED_LOCALLY" {
                self.locallyAnsweredCallIds.insert(cancelled.callId)
            }
            let managedByCallKit = self.gateway.callKitManager.activeCallUUID != nil
            self.ringtonePlayer.stop(deactivateSession: !managedByCallKit)
        }
        gateway.onCallActionRequested = { [weak self] callId in
            self?.ringtoneSuppressedCallId = callId
            let managedByCallKit = self?.gateway.callKitManager.activeCallUUID != nil
            self?.ringtonePlayer.stop(deactivateSession: !managedByCallKit)
        }
        gateway.onCallUserDeclined = { [weak self] callId in
            self?.locallyAnsweredCallIds.insert(callId)
        }
        gateway.onLocalNetworkChanged = { [weak self] in
            self?.discovery.restart()
        }
        gateway.onMissedCallsReceived = { [weak self] calls in
            self?.mergeMissedCalls(calls)
        }
        discovery.onHostDiscovered = { [weak self] host in
            guard let self, self.isAuthenticated else { return }
            let trimmedManual = self.manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedManual.isEmpty else { return }
            if self.gateway.phase != .connected {
                UserDefaults.standard.set(host.host, forKey: self.lastHostKey)
                UserDefaults.standard.set(String(host.port), forKey: self.lastPortKey)
                self.gateway.connect(host: host.host, port: host.port)
            }
        }
        notifications.configure()
    }

    func setAuthenticated(_ authenticated: Bool) {
        guard isAuthenticated != authenticated else { return }
        isAuthenticated = authenticated
        if authenticated {
            loadSavedSmsHistoryIfEmpty()
            discovery.start()
            connectToSavedOrManualHost()
        } else {
            dialRequestInFlight = false
            dialResetTask?.cancel()
            dialResetTask = nil
            activeCallNumber = nil
            dialedNumber = ""
            dialedSelection = NSRange(location: 0, length: 0)
            ringtoneSuppressedCallId = nil
            ringtonePlayer.stop()
            discovery.stop()
            gateway.disconnect()
            clearSmsHistory()
        }
    }

    private func loadSavedSmsHistoryIfEmpty() {
        guard smsItems.isEmpty,
              let savedSms = UserDefaults.standard.data(forKey: smsHistoryKey)
              ?? UserDefaults.standard.data(forKey: legacyOtpHistoryKey) else { return }
        do {
            smsItems = try JSONDecoder().decode([SyncedSmsItem].self, from: savedSms)
            if UserDefaults.standard.data(forKey: smsHistoryKey) == nil {
                saveSmsHistory()
                UserDefaults.standard.removeObject(forKey: legacyOtpHistoryKey)
            }
        } catch {
            AppLog.error("Saved SMS history could not be decoded: \(error)")
        }
    }

    private func connectToSavedOrManualHost() {
        let trimmedManual = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedManual.isEmpty, let port = Int(manualPort), (1...65_535).contains(port) {
            gateway.connect(host: trimmedManual, port: port)
        } else if let savedHost = UserDefaults.standard.string(forKey: lastHostKey),
                  !savedHost.isEmpty,
                  let savedPort = Int(UserDefaults.standard.string(forKey: lastPortKey) ?? "8765"),
                  (1...65_535).contains(savedPort) {
            gateway.connect(host: savedHost, port: savedPort)
        }
    }

    func connectManually() {
        guard isAuthenticated else { return }
        let trimmedHost = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.isEmpty {
            UserDefaults.standard.removeObject(forKey: hostKey)
            if let discovered = discovery.hosts.first {
                UserDefaults.standard.set(discovered.host, forKey: lastHostKey)
                UserDefaults.standard.set(String(discovered.port), forKey: lastPortKey)
                gateway.connect(host: discovered.host, port: discovered.port, force: true)
            } else {
                gateway.reconnect()
            }
            return
        }
        guard let port = Int(manualPort), (1...65_535).contains(port) else {
            AppLog.error("Invalid WebSocket port")
            return
        }
        UserDefaults.standard.set(trimmedHost, forKey: hostKey)
        UserDefaults.standard.set(manualPort, forKey: portKey)
        gateway.connect(host: trimmedHost, port: port, force: true)
    }

    func connect(to host: DiscoveredHost) {
        guard isAuthenticated else { return }
        if gateway.endpoint == host.endpoint,
           gateway.phase == .connecting || gateway.phase == .connected || gateway.phase == .reconnecting {
            return
        }
        manualHost = ""
        manualPort = String(host.port)
        UserDefaults.standard.removeObject(forKey: hostKey)
        UserDefaults.standard.set(host.host, forKey: lastHostKey)
        UserDefaults.standard.set(String(host.port), forKey: lastPortKey)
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

    func placeCall(number: String? = nil, simSlot: Int? = nil) {
        guard isAuthenticated else { return }
        let number = (number ?? dialedNumber).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !number.isEmpty else { return }
        guard gateway.phase == .connected else {
            AppLog.debug("Cannot place a call while disconnected from the gateway")
            return
        }
        if let state = gateway.callState?.state,
           state == .dialing || state == .ringing || state == .active {
            return
        }
        guard !dialRequestInFlight else { return }
        dialRequestInFlight = true
        dialResetTask?.cancel()
        dialResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.dialRequestInFlight = false
        }
        let targetSlot = (simSlot.map { (1...2).contains($0) ? $0 : selectedSimSlot }) ?? selectedSimSlot
        if targetSlot != selectedSimSlot {
            selectSimSlot(targetSlot)
        }
        activeCallNumber = number
        let subscriptionId = gateway.hostStatus?.sims.first {
            $0.slotIndex == targetSlot
        }?.subscriptionId
        gateway.dial(number: number, simSlot: targetSlot, subscriptionId: subscriptionId)
    }

    func matchedContactName(for number: String) -> String? {
        let digits = String(number.filter { $0.isASCII && $0.isNumber })
        guard digits.count >= 3 else { return nil }
        return contactLookupEntries.first { entry in
            entry.digits == digits
                || (digits.count >= 6 && entry.digits.hasSuffix(digits))
                || (entry.digits.count >= 6 && digits.hasSuffix(entry.digits))
        }?.name
    }

    func loadContactsIfNeededOnTabAppear() {
        let currentPermission = CNContactStore.authorizationStatus(for: .contacts)
        contactsPermission = currentPermission
        guard !hasAttemptedContactsLoad || !contactsStatusAllowsReading(currentPermission) || contacts.isEmpty else {
            return
        }
        requestContactsAccess()
    }

    func requestContactsAccess() {
        hasAttemptedContactsLoad = true
        contactsError = nil
        contactsPermission = CNContactStore.authorizationStatus(for: .contacts)
        if contactsPermission == .notDetermined {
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
                            AppLog.error("Contacts permission request failed: \(error)")
                        }
                    }
                }
            }
        } else if contactsPermission == .denied || contactsPermission == .restricted {
            contactsLoadGeneration += 1
            contactsFetchTask?.cancel()
            contactsFetchTask = nil
            contacts = []
            isLoadingContacts = false
            contactsError = nil
        } else if hasContactsAccess {
            loadContacts()
        } else {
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

    func setApplicationActive(_ active: Bool) {
        isAppActive = active
    }

    func setOtpTabSelected(_ selected: Bool) {
        isOtpTabSelected = selected
        if selected && gateway.phase == .connected {
            gateway.refreshRecentSms()
        }
    }

    func copy(_ item: SyncedSmsItem) {
        guard let code = item.extractedCode, !code.isEmpty else { return }
        UIPasteboard.general.string = code
        markSmsRead(item)
    }

    func markSmsRead(_ item: SyncedSmsItem) {
        guard let index = smsItems.firstIndex(where: { $0.id == item.id }) else { return }
        smsItems[index].isRead = true
        saveSmsHistory()
    }

    func clearSmsHistory() {
        smsItems = []
        UserDefaults.standard.removeObject(forKey: smsHistoryKey)
        UserDefaults.standard.removeObject(forKey: legacyOtpHistoryKey)
    }

    private func receive(_ entry: SyncedSmsItem, shouldNotify: Bool) {
        let item = normalizedSmsItem(entry)
        let isNew = upsertSmsItem(item)
        saveSmsHistory()
        if shouldNotify && isNew && (!isAppActive || !isOtpTabSelected) {
            notifications.schedule(for: item)
        }
    }

    private func mergeSmsHistory(_ entries: [SyncedSmsItem]) {
        for entry in entries {
            _ = upsertSmsItem(normalizedSmsItem(entry))
        }
        saveSmsHistory()
    }

    private func normalizedSmsItem(_ entry: SyncedSmsItem) -> SyncedSmsItem {
        var item = entry
        if item.extractedCode?.isEmpty != false {
            item.extractedCode = extractVerificationCode(from: item.body)
        }
        return item
    }

    private func extractVerificationCode(from body: String) -> String? {
        SmsOtpExtractor.extract(from: body)
    }

    @discardableResult
    private func upsertSmsItem(_ item: SyncedSmsItem) -> Bool {
        let index = smsItems.firstIndex {
            $0.id == item.id
                || ($0.sender == item.sender
                    && abs($0.timestamp.timeIntervalSince(item.timestamp)) < 2
                    && $0.body == item.body)
        }
        if let index {
            var updated = item
            updated.isRead = smsItems[index].isRead || item.isRead
            if updated.extractedCode == nil {
                updated.extractedCode = smsItems[index].extractedCode
            }
            smsItems[index] = updated
            smsItems.sort { $0.timestamp > $1.timestamp }
            return false
        }
        smsItems.append(item)
        smsItems.sort { $0.timestamp > $1.timestamp }
        if smsItems.count > 100 {
            smsItems = Array(smsItems.prefix(100))
        }
        return true
    }

    private func saveSmsHistory() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(smsItems), forKey: smsHistoryKey)
        } catch {
            AppLog.error("Unable to save SMS history: \(error)")
        }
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
            if lastCallState?.callId == state.callId,
               lastCallState?.state == .ringing,
               !locallyAnsweredCallIds.contains(state.callId),
               let index = recentCalls.firstIndex(where: { $0.callId == state.callId }) {
                recentCalls[index].missed = true
                saveCallHistory()
            }
            locallyAnsweredCallIds.remove(state.callId)
        case .idle:
            break
        }
        lastCallState = state
    }

    private func recordOutgoingCall(callId: String, number: String) {
        let sim = gateway.hostStatus?.sims.first { $0.slotIndex == selectedSimSlot }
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
            AppLog.error("Unable to save call history: \(error)")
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
                self.rebuildContactLookupIndex()
                _ = Task.detached(priority: .utility) {
                    do {
                        try persistCachedContacts(loadedContacts)
                    } catch {
                        AppLog.error("Unable to cache contacts: \(error)")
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
                AppLog.error("Unable to load contacts: \(error)")
            }
        }
    }

    private func rebuildContactLookupIndex() {
        var entries: [(digits: String, name: String)] = []
        entries.reserveCapacity(contacts.count)
        for contact in contacts {
            for phone in contact.phoneNumbers {
                let digits = String(phone.filter { $0.isASCII && $0.isNumber })
                if !digits.isEmpty {
                    entries.append((digits, contact.fullName))
                }
            }
        }
        contactLookupEntries = entries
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

        let fallbackName = [contact.givenName, contact.familyName]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let fullName = fallbackName.isEmpty ? phoneNumbers[0] : fallbackName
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
        AppLog.error("Unable to read cached contacts: \(error)")
        return []
    }
}

private func persistCachedContacts(_ contacts: [CachedContact]) throws {
    let data = try JSONEncoder().encode(contacts)
    try data.write(to: contactsCacheURL(), options: .atomic)
}

enum SmsOtpExtractor {
    private static let candidateRegex = makeRegex(#"(?<![0-9])[0-9]{4,8}(?![0-9])"#)
    private static let splitOtpRegex = makeRegex(#"(?<![0-9-])([0-9]{3})[- ]([0-9]{3})(?![0-9-])"#)
    private static let dateRegex = makeRegex(
        #"(?<!\d)(?:\d{4}[-/.]\d{1,2}[-/.]\d{1,2}|\d{1,2}[-/.]\d{1,2}[-/.]\d{2,4})(?!\d)"#
    )
    private static let verificationRegex = makeRegex(
        #"(?i)\b(?:otp|verification|verify|code|passcode|pin|security|login|authentication|one[- ]time|2fa|mpin|tac)\b"#
    )
    private static let financialRegex = makeRegex(
        #"(?i)\b(?:amount|amt|price|balance|bal|total|cost|payment|paid|refund|fee|due|rs\.?|pkr|usd|eur|gbp|dollars?|cents?)\b|[$€£¥]"#
    )
    private static let currencyOrAmountPrefixRegex = makeRegex(
        #"(?i)(?:rs\.?|pkr|usd|eur|gbp|[$€£¥]|(?:amount|amt|balance|bal|total|fee|paid|payment)(?:\s+(?:is|of))?)\s*[:=]?\s*$"#
    )
    private static let nonOtpPrefixRegex = makeRegex(
        #"(?i)(?:#|(?:order|ord|ref|reference|txn|transaction|id|ticket|invoice|inv|acct|account|card|ending|no\.?)\s*[:#=-]?\s*)$"#
    )
    private static let dateContextRegex = makeRegex(
        #"(?i)\b(?:date|dated|year|born|dob)\b"#
    )

    private static func makeRegex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern)
    }

    static func extract(from body: String) -> String? {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let candidateRegex else { return nil }
        let text = body as NSString
        let fullRange = NSRange(location: 0, length: text.length)
        let candidates = candidateRegex.matches(in: body, range: fullRange)
        let dateRanges = dateRegex?.matches(in: body, range: fullRange).map(\.range) ?? []
        let verificationMatches = verificationRegex?.matches(in: body, range: fullRange).map(\.range) ?? []
        let hasMessageVerificationContext = !verificationMatches.isEmpty
        let financialMatches = financialRegex?.matches(in: body, range: fullRange).map(\.range) ?? []
        let dateContextMatches = dateContextRegex?.matches(in: body, range: fullRange).map(\.range) ?? []

        var valid: [(code: String, hasVerification: Bool, score: Int, hasNonOtpPrefix: Bool)] = []

        for match in candidates {
            let range = match.range
            if dateRanges.contains(where: { NSIntersectionRange($0, range).length > 0 }) { continue }
            if isAdjacentToDateSeparator(range, in: text) { continue }

            let sliceStart = max(0, range.location - 24)
            let beforeSlice = text.substring(with: NSRange(location: sliceStart, length: range.location - sliceStart))
            let beforeSliceRange = NSRange(location: 0, length: (beforeSlice as NSString).length)
            if let prefixRegex = currencyOrAmountPrefixRegex,
               prefixRegex.firstMatch(in: beforeSlice, range: beforeSliceRange) != nil {
                continue
            }

            let ctxStart = max(0, range.location - 64)
            let ctxEnd = min(text.length, NSMaxRange(range) + 64)
            let ctxRange = NSRange(location: ctxStart, length: ctxEnd - ctxStart)
            let verDist = nearestDistance(in: verificationMatches, to: range, searchRange: ctxRange)
            let finDist = nearestContextDistance(in: financialMatches, to: range, searchRange: ctxRange, text: text)
            let dateDist = nearestContextDistance(in: dateContextMatches, to: range, searchRange: ctxRange, text: text)

            if let dateDist, dateDist <= 10 { continue }
            if let finDist, verDist.map({ finDist <= 10 && $0 > finDist }) ?? true { continue }

            let hasNonOtpPrefix = nonOtpPrefixRegex?.firstMatch(in: beforeSlice, range: beforeSliceRange) != nil
            let code = text.substring(with: range)
            let baseScore = verDist.map { 100 - $0 } ?? (hasMessageVerificationContext ? 20 : 0)
            let lengthBonus = (5...6).contains(code.count) ? 10 : 0
            let prefixPenalty = hasNonOtpPrefix ? 80 : 0
            valid.append((code, verDist != nil || hasMessageVerificationContext, baseScore + lengthBonus - prefixPenalty, hasNonOtpPrefix))
        }

        let contextual = valid.filter(\.hasVerification)
        if let best = contextual.max(by: { $0.score < $1.score }),
           !best.hasNonOtpPrefix || contextual.allSatisfy(\.hasNonOtpPrefix) {
            return best.code
        }
        if hasMessageVerificationContext, let splitOtpRegex {
            let splitMatches = splitOtpRegex.matches(in: body, range: fullRange)
            var bestSplit: (code: String, score: Int)?
            for match in splitMatches where match.numberOfRanges >= 3 {
                let fullMatchRange = match.range
                if dateRanges.contains(where: { NSIntersectionRange($0, fullMatchRange).length > 0 }) { continue }
                let ctxStart = max(0, fullMatchRange.location - 64)
                let ctxEnd = min(text.length, NSMaxRange(fullMatchRange) + 64)
                let ctxRange = NSRange(location: ctxStart, length: ctxEnd - ctxStart)
                if let verDist = nearestDistance(in: verificationMatches, to: fullMatchRange, searchRange: ctxRange) {
                    let score = 100 - verDist
                    let combined = text.substring(with: match.range(at: 1)) + text.substring(with: match.range(at: 2))
                    if bestSplit == nil || score > bestSplit!.score {
                        bestSplit = (combined, score)
                    }
                }
            }
            if let bestSplit { return bestSplit.code }
        }
        if !financialMatches.isEmpty { return nil }
        let singleClean = valid.filter { !$0.hasNonOtpPrefix }
        return singleClean.count == 1 && valid.count == 1 ? singleClean[0].code : nil
    }

    private static func nearestDistance(
        in matches: [NSRange],
        to target: NSRange,
        searchRange: NSRange
    ) -> Int? {
        matches
            .filter { NSIntersectionRange($0, searchRange).length > 0 }
            .map { distanceBetween($0, target) }
            .min()
    }

    private static func nearestContextDistance(
        in matches: [NSRange],
        to target: NSRange,
        searchRange: NSRange,
        text: NSString
    ) -> Int? {
        matches
            .filter { NSIntersectionRange($0, searchRange).length > 0 && !hasClauseOrDigitGap(text: text, first: $0, second: target) }
            .map { distanceBetween($0, target) }
            .min()
    }

    private static func distanceBetween(_ range: NSRange, _ target: NSRange) -> Int {
        if NSMaxRange(range) < target.location {
            return target.location - NSMaxRange(range)
        }
        if NSMaxRange(target) < range.location {
            return range.location - NSMaxRange(target)
        }
        return 0
    }

    private static func hasClauseOrDigitGap(text: NSString, first: NSRange, second: NSRange) -> Bool {
        let gapStart: Int
        let gapEnd: Int
        if NSMaxRange(first) < second.location {
            gapStart = NSMaxRange(first)
            gapEnd = second.location
        } else if NSMaxRange(second) < first.location {
            gapStart = NSMaxRange(second)
            gapEnd = first.location
        } else {
            return false
        }
        guard gapStart < gapEnd else { return false }
        for idx in gapStart..<gapEnd {
            let ch = text.character(at: idx)
            if (48...57).contains(ch)
                || ch == 46 /* . */
                || ch == 33 /* ! */
                || ch == 63 /* ? */
                || ch == 59 /* ; */
                || ch == 10 /* \n */ {
                return true
            }
        }
        return false
    }

    private static func isAdjacentToDateSeparator(_ range: NSRange, in text: NSString) -> Bool {
        let separators: Set<unichar> = [45 /* - */, 47 /* / */, 46 /* . */]
        if range.location > 1,
           separators.contains(text.character(at: range.location - 1)),
           (48...57).contains(text.character(at: range.location - 2)) {
            return true
        }
        let end = NSMaxRange(range)
        if end + 1 < text.length,
           separators.contains(text.character(at: end)),
           (48...57).contains(text.character(at: end + 1)) {
            return true
        }
        return false
    }
}
