import Foundation
import Combine
import CallKit
import Network
import UIKit
import Darwin

enum ConnectionPhase: Equatable {
    case searching
    case connecting
    case connected
    case reconnecting
}

@MainActor
final class GatewayClient: ObservableObject {
    @Published private(set) var phase: ConnectionPhase = .searching
    @Published private(set) var endpoint: String?
    @Published private(set) var hostStatus: HostStatus?
    @Published private(set) var isOtpHotspotRestricted = false
    @Published private(set) var isOnDirectHotspot = false
    @Published private(set) var callState: CallState?
    @Published private(set) var incomingCall: IncomingCall?
    @Published private(set) var ringStatus: RingStatus?
    @Published private(set) var missedCalls: [MissedCallRecord] = []
    @Published private(set) var rxPackets = 0
    @Published private(set) var txPackets = 0
    @Published private(set) var audioStatus = "Audio idle"
    @Published private(set) var isClientMuted = false
    @Published private(set) var speakerEnabled = true

    var onSmsReceived: ((SyncedSmsItem) -> Void)?
    var onSmsListReceived: (([SyncedSmsItem]) -> Void)?
    var onOtpHotspotRestrictionChanged: ((Bool) -> Void)?
    var onHotspotConnectionChanged: ((Bool) -> Void)?
    var onCallStateChanged: ((CallState?) -> Void)?
    var onCallActionRequested: ((String) -> Void)?
    var onMissedCallsReceived: (([MissedCallRecord]) -> Void)?

    let callKitManager = CallKitManager()
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var phaseTransitionTask: Task<Void, Never>?
    private var connectedTransitionTask: Task<Void, Never>?
    private var connectionTimeoutTask: Task<Void, Never>?
    private var stableConnectionTask: Task<Void, Never>?
    private var generation = 0
    private var reconnectAttempt = 0
    private var hasReceivedSocketMessage = false
    private var targetHost: String?
    private var targetPort = 8765
    private var selectedSimSlot = 1
    private var udpAudioPort: Int?
    private var helloSocketGeneration: Int?
    private var announcedAudioPort: Int?
    private let audioBridge = UDPCallAudioBridge()
    private var callKitUUIDByCallId: [String: UUID] = [:]
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.landialer.gateway-reachability")
    private var networkAvailable = false
    private var hasObservedNetworkPath = false
    private var backgroundTaskID = UIBackgroundTaskIdentifier.invalid

    init() {
        callKitManager.onAnswer = { [weak self] uuid in
            self?.answerFromCallKit(uuid: uuid)
        }
        callKitManager.onEnd = { [weak self] uuid in
            self?.endFromCallKit(uuid: uuid)
        }
        callKitManager.onMute = { [weak self] muted in
            self?.setClientMute(muted)
        }
        callKitManager.onAudioSessionActivationChanged = { [weak self] active in
            self?.audioBridge.setCallKitAudioSessionActive(active)
        }
        callKitManager.onAudioSessionManagementChanged = { [weak self] managed in
            self?.audioBridge.setCallKitAudioSessionManaged(managed)
        }
        callKitManager.onCallEnded = { [weak self] uuid in
            self?.audioBridge.setCallAudioActive(false)
            self?.callKitUUIDByCallId = self?.callKitUUIDByCallId.filter { $0.value != uuid } ?? [:]
        }
        callKitManager.onProviderReset = { [weak self] uuid in
            guard let self else { return }
            if let uuid {
                self.callKitUUIDByCallId = self.callKitUUIDByCallId.filter { $0.value != uuid }
            }
            self.clearCallState(reportCallKit: false)
        }
        callKitManager.onIncomingCallReportFailed = { [weak self] uuid in
            self?.callKitUUIDByCallId = self?.callKitUUIDByCallId.filter { $0.value != uuid } ?? [:]
        }
        audioBridge.onDiagnostics = { [weak self] rxPackets, txPackets, audioStatus in
            Task { @MainActor in
                guard let self else { return }
                self.rxPackets = rxPackets
                self.txPackets = txPackets
                self.audioStatus = audioStatus
            }
        }
        audioBridge.startListener { [weak self] port in
            Task { @MainActor in
                guard let self else { return }
                guard port > 0 else {
                    print("Ignoring invalid UDP audio port: \(port)")
                    return
                }
                self.udpAudioPort = Int(port)
                self.sendHello()
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.networkPathChanged(isAvailable: path.status == .satisfied)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    func connect(host: String, port: Int, reconnecting: Bool = false, force: Bool = false) {
        let cleanedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleanedHost.isEmpty, (1...65_535).contains(port) else {
            print("Invalid gateway endpoint: \(cleanedHost):\(port)")
            return
        }

        if !force, targetHost == cleanedHost, targetPort == port,
           (socket != nil || reconnectTask != nil),
           (phase == .connected || phase == .connecting || phase == .reconnecting) {
            return
        }
        if targetHost != cleanedHost || targetPort != port {
            clearCallState()
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        phaseTransitionTask?.cancel()
        phaseTransitionTask = nil
        connectedTransitionTask?.cancel()
        connectedTransitionTask = nil
        connectionTimeoutTask?.cancel()
        stableConnectionTask?.cancel()
        targetHost = cleanedHost
        targetPort = port
        refreshHotspotConnection()
        audioBridge.resolveRemoteHost(cleanedHost)
        endpoint = "\(cleanedHost):\(port)"
        setPhase(reconnecting ? .reconnecting : .connecting)
        reconnectAttempt = 0
        openSocket()
    }

    func reconnect() {
        guard let targetHost else {
            setPhase(.searching)
            return
        }
        connect(host: targetHost, port: targetPort, force: true)
    }

    func setAppActive(_ active: Bool) {
        if active {
            endBackgroundTask()
            verifyOrReconnect()
        } else {
            beginBackgroundTask()
        }
    }

    func selectSim(slot: Int) {
        guard (1...2).contains(slot) else {
            print("Ignoring invalid SIM slot: \(slot)")
            return
        }
        selectedSimSlot = slot
        guard socket != nil else { return }
        send(SelectSim(simSlot: slot), type: "select_sim")
    }

    func dial(number: String, simSlot: Int, subscriptionId: Int?) {
        send(Dial(number: number, simSlot: simSlot, subscriptionId: subscriptionId), type: "dial")
    }

    func answer(callId: String) {
        if let uuid = callKitUUIDByCallId[callId] {
            callKitManager.requestAnswer(for: uuid) { [weak self] in
                self?.answerOverLAN(callId: callId)
            }
            return
        }
        answerOverLAN(callId: callId)
    }

    private func answerOverLAN(callId: String) {
        onCallActionRequested?(callId)
        send(Answer(callId: callId), type: "answer")
    }

    func reject(callId: String) {
        if let uuid = callKitUUIDByCallId[callId] {
            callKitManager.requestEnd(for: uuid) { [weak self] in
                self?.rejectOverLAN(callId: callId)
            }
            return
        }
        rejectOverLAN(callId: callId)
    }

    private func rejectOverLAN(callId: String) {
        onCallActionRequested?(callId)
        send(Reject(callId: callId), type: "reject")
    }

    func hangup(callId: String) {
        if let uuid = callKitUUIDByCallId[callId] {
            callKitManager.requestEnd(for: uuid) { [weak self] in
                self?.hangupOverLAN(callId: callId)
            }
            return
        }
        hangupOverLAN(callId: callId)
    }

    private func hangupOverLAN(callId: String) {
        onCallActionRequested?(callId)
        send(Hangup(callId: callId), type: "hangup")
    }
    func setClientMute(_ muted: Bool) {
        isClientMuted = muted
        audioBridge.setMuted(muted)
        send(SetClientMute(muted: muted), type: "set_client_mute")
    }
    func setSpeakerEnabled(_ enabled: Bool) {
        speakerEnabled = enabled
        callKitManager.setSpeakerEnabled(enabled)
        audioBridge.setSpeakerEnabled(enabled)
    }
    func cancelRing(callId: String, reason: String) {
        send(CancelRing(callId: callId, reason: reason), type: "cancel_ring")
    }
    func acknowledgeMissedCalls(ids: [String]) {
        send(AckMissedCalls(ids: ids), type: "ack_missed_calls")
    }

    func refreshRecentSms() {
        send(EmptyPayload(), type: "get_recent_sms")
    }

    private func openSocket() {
        guard let targetHost else {
            scheduleReconnect()
            return
        }
        var components = URLComponents()
        components.scheme = "ws"
        components.host = targetHost
        components.port = targetPort
        guard let url = components.url else {
            scheduleReconnect()
            return
        }

        generation += 1
        let currentGeneration = generation
        hasReceivedSocketMessage = false
        receiveTask?.cancel()
        pingTask?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)

        let newSocket = URLSession.shared.webSocketTask(with: url)
        socket = newSocket
        newSocket.resume()
        reconnectTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self,
                      self.generation == currentGeneration,
                      self.phase != .connected else { return }
                self.scheduleReconnect(ifCurrentGeneration: currentGeneration)
            } catch {
                return
            }
        }
        sendHello()
        send(SelectSim(simSlot: selectedSimSlot), type: "select_sim")

        receiveTask = Task { [weak self, weak newSocket] in
            guard let self, let newSocket else { return }
            await self.receiveMessages(from: newSocket, generation: currentGeneration)
        }
        pingTask = Task { [weak self, weak newSocket] in
            guard let self, let newSocket else { return }
            await self.keepAlive(on: newSocket, generation: currentGeneration)
        }
    }

    private func send<Payload: Encodable>(_ payload: Payload, type: String) {
        guard let socket else {
            print("Cannot send gateway message '\(type)': WebSocket is not connected")
            return
        }
        do {
            let payloadData = try JSONEncoder().encode(payload)
            guard var object = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
                throw GatewayEncodingError.invalidPayload
            }
            object["type"] = type
            let data = try JSONSerialization.data(withJSONObject: object)
            let currentGeneration = generation
            socket.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
                if let error {
                    print("WebSocket send failed: \(error)")
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.scheduleReconnect(ifCurrentGeneration: currentGeneration)
                    }
                }
            }
        } catch {
            print("Unable to encode WebSocket message '\(type)': \(error)")
        }
    }

    private func receiveMessages(from socket: URLSessionWebSocketTask, generation: Int) async {
        do {
            while !Task.isCancelled, generation == self.generation {
                let message = try await socket.receive()
                let data: Data
                switch message {
                case .data(let bytes):
                    data = bytes
                case .string(let text):
                    data = Data(text.utf8)
                @unknown default:
                    continue
                }
                if !hasReceivedSocketMessage {
                    hasReceivedSocketMessage = true
                    connectionTimeoutTask?.cancel()
                    connectionTimeoutTask = nil
                    phaseTransitionTask?.cancel()
                    phaseTransitionTask = nil
                    connectedTransitionTask?.cancel()
                    connectedTransitionTask = Task { [weak self] in
                        do {
                            try await Task.sleep(for: .seconds(1))
                            guard !Task.isCancelled, let self,
                                  self.generation == generation,
                                  self.hasReceivedSocketMessage,
                                  self.socket != nil else { return }
                            self.connectedTransitionTask = nil
                            self.setPhase(.connected)
                            self.send(EmptyPayload(), type: "get_recent_sms")
                            self.stableConnectionTask?.cancel()
                            self.stableConnectionTask = Task { [weak self] in
                                do {
                                    try await Task.sleep(for: .seconds(15))
                                    guard !Task.isCancelled, let self,
                                          self.generation == generation,
                                          self.phase == .connected else { return }
                                    self.reconnectAttempt = 0
                                } catch {
                                    return
                                }
                            }
                        } catch {
                            return
                        }
                    }
                }
                handle(data)
            }
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            print("WebSocket receive failed: \(error)")
            scheduleReconnect()
        }
    }

    private func handle(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            print("Ignoring gateway message without a valid type")
            return
        }

        let decoder = JSONDecoder()
        do {
            switch type {
            case "host_status":
                hostStatus = try decoder.decode(HostStatus.self, from: data)
            case "pong":
                _ = try decoder.decode(Pong.self, from: data)
            case "incoming_call":
                let call = try decoder.decode(IncomingCall.self, from: data)
                incomingCall = call
                if let state = CallPhase(rawValue: call.state) {
                    updateCallState(CallState(callId: call.callId, state: state))
                } else {
                    reportIncomingCallIfNeeded(call)
                }
            case "ring_status":
                ringStatus = try decoder.decode(RingStatus.self, from: data)
            case "call_state":
                updateCallState(try decoder.decode(CallState.self, from: data))
            case "missed_calls_sync":
                missedCalls = try decoder.decode(MissedCallsSync.self, from: data).calls
                onMissedCallsReceived?(missedCalls)
            case "sms_received", "otp_received", "sms", "otp", "message_received":
                let item = try decodeSmsItem(from: object)
                setOtpHotspotRestricted(false)
                onSmsReceived?(item)
            case "sms_list", "otp_list":
                let items = try decodeSmsList(from: object)
                setOtpHotspotRestricted(false)
                onSmsListReceived?(items)
            case "sms_restricted":
                setOtpHotspotRestricted(object["reason"] as? String == "hotspot_required")
            case "hello":
                break
            default:
                print("Ignoring unknown gateway message type: \(type)")
            }
        } catch {
            print("Ignoring malformed gateway message '\(type)': \(error)")
        }
    }

    private func decodeSmsList(from object: [String: Any]) throws -> [SyncedSmsItem] {
        let payload = object["payload"] as? [String: Any]
        let rawEntries = object["messages"]
            ?? object["sms"]
            ?? object["items"]
            ?? object["otps"]
            ?? object["entries"]
            ?? payload?["messages"]
            ?? payload?["sms"]
            ?? payload?["items"]
            ?? payload?["otps"]
            ?? payload?["entries"]
        guard let entries = rawEntries as? [[String: Any]] else {
            throw GatewayDecodingError.invalidSmsList
        }
        return try entries.map { entry in
            let entryData = try JSONSerialization.data(withJSONObject: entry)
            return try JSONDecoder().decode(SyncedSmsItem.self, from: entryData)
        }
    }

    private func decodeSmsItem(from object: [String: Any]) throws -> SyncedSmsItem {
        let nested = (object["payload"] as? [String: Any])
            ?? (object["sms"] as? [String: Any])
            ?? (object["otp"] as? [String: Any])
            ?? (object["message"] as? [String: Any])
        let item = nested ?? object
        let itemData = try JSONSerialization.data(withJSONObject: item)
        return try JSONDecoder().decode(SyncedSmsItem.self, from: itemData)
    }

    private func sendHello() {
        guard socket != nil,
              let udpAudioPort,
              udpAudioPort > 0,
              helloSocketGeneration != generation || announcedAudioPort != udpAudioPort else {
            return
        }
        send(Hello(deviceName: UIDevice.current.name, protocolVersion: 1, udpPort: udpAudioPort), type: "hello")
        helloSocketGeneration = generation
        announcedAudioPort = udpAudioPort
    }

    private func updateCallState(_ state: CallState) {
        let previousState = callState
        callState = state
        audioBridge.setCallAudioActive(state.state == .dialing || state.state == .active)
        if state.state == .ringing,
           let incomingCall,
           incomingCall.callId == state.callId {
            reportIncomingCallIfNeeded(incomingCall)
        }
        if state.state == .ended,
           let uuid = callKitUUIDByCallId[state.callId] {
            let reason: CXCallEndedReason = previousState?.state == .ringing ? .unanswered : .remoteEnded
            callKitManager.reportCallEnded(uuid: uuid, reason: reason)
        }
        onCallStateChanged?(state)
    }

    private func reportIncomingCallIfNeeded(_ call: IncomingCall) {
        guard phase == .connected || hasReceivedSocketMessage,
              callKitUUIDByCallId[call.callId] == nil else { return }
        let uuid = UUID()
        callKitUUIDByCallId[call.callId] = uuid
        callKitManager.reportIncomingCall(
            uuid: uuid,
            handle: call.number,
            displayName: call.displayName
        )
    }

    private func answerFromCallKit(uuid: UUID) {
        guard let callId = callKitUUIDByCallId.first(where: { $0.value == uuid })?.key else { return }
        audioBridge.setCallAudioActive(true)
        answerOverLAN(callId: callId)
    }

    private func endFromCallKit(uuid: UUID) {
        guard let callId = callKitUUIDByCallId.first(where: { $0.value == uuid })?.key else { return }
        if callState?.callId == callId, callState?.state == .ringing {
            rejectOverLAN(callId: callId)
        } else {
            hangupOverLAN(callId: callId)
        }
    }

    private func clearCallState(reportCallKit: Bool = true) {
        guard callState != nil || incomingCall != nil || !callKitUUIDByCallId.isEmpty else { return }
        if reportCallKit, let uuid = callKitManager.activeCallUUID {
            callKitManager.reportCallEnded(uuid: uuid, reason: .failed)
        }
        callState = nil
        incomingCall = nil
        audioBridge.setCallAudioActive(false)
        onCallStateChanged?(nil)
    }

    private func keepAlive(on socket: URLSessionWebSocketTask, generation: Int) async {
        while !Task.isCancelled, generation == self.generation {
            do {
                try await Task.sleep(for: .seconds(25))
                guard generation == self.generation else { return }
                send(Ping(ts: Int64(Date().timeIntervalSince1970 * 1_000)), type: "ping")
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    socket.sendPing { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                }
            } catch {
                guard generation == self.generation, !Task.isCancelled else { return }
                print("WebSocket keep-alive failed: \(error)")
                scheduleReconnect(ifCurrentGeneration: generation)
                return
            }
        }
    }

    private func scheduleReconnect(ifCurrentGeneration expectedGeneration: Int? = nil) {
        guard expectedGeneration == nil || expectedGeneration == generation else { return }
        guard reconnectTask == nil || reconnectTask?.isCancelled == true else { return }
        generation += 1
        receiveTask?.cancel()
        pingTask?.cancel()
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        connectedTransitionTask?.cancel()
        connectedTransitionTask = nil
        hasReceivedSocketMessage = false
        stableConnectionTask?.cancel()
        stableConnectionTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        phaseTransitionTask?.cancel()
        let retryGeneration = generation
        phaseTransitionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self,
                      self.generation == retryGeneration,
                      self.reconnectTask != nil else { return }
                self.setPhase(.reconnecting)
            } catch {
                return
            }
        }

        let delay = min(15, 2 << min(reconnectAttempt, 3))
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.reconnectTask = nil
                self.openSocket()
            } catch {
                return
            }
        }
    }

    private func networkPathChanged(isAvailable: Bool) {
        refreshHotspotConnection()
        let becameAvailable = hasObservedNetworkPath && isAvailable && !networkAvailable
        hasObservedNetworkPath = true
        networkAvailable = isAvailable
        guard isAvailable, targetHost != nil else { return }
        if becameAvailable || (socket == nil && phase == .reconnecting) {
            reconnectImmediately()
        } else if phase == .connected {
            verifyOrReconnect()
        }
    }

    private func refreshHotspotConnection() {
        let isHotspot = isDirectHotspotLink()
        guard isHotspot != isOnDirectHotspot else { return }
        isOnDirectHotspot = isHotspot
        onHotspotConnectionChanged?(isHotspot)
    }

    private func setOtpHotspotRestricted(_ isRestricted: Bool) {
        guard isOtpHotspotRestricted != isRestricted else { return }
        isOtpHotspotRestricted = isRestricted
        onOtpHotspotRestrictionChanged?(isRestricted)
    }

    private func isDirectHotspotLink() -> Bool {
        if targetHost == "192.168.43.1" || targetHost == "192.168.137.1" {
            return true
        }

        var firstInterface: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstInterface) == 0 else {
            print("Unable to inspect network interfaces for hotspot status")
            return false
        }
        defer { freeifaddrs(firstInterface) }

        var currentInterface = firstInterface
        while let interface = currentInterface?.pointee {
            if String(cString: interface.ifa_name) == "bridge100" {
                return true
            }
            if let address = interface.ifa_addr,
               address.pointee.sa_family == sa_family_t(AF_INET) {
                let ipv4Address = unsafeBitCast(address.pointee, to: sockaddr_in.self)
                let hostAddress = UInt32(bigEndian: ipv4Address.sin_addr.s_addr)
                let firstOctet = (hostAddress >> 24) & 0xff
                let secondOctet = (hostAddress >> 16) & 0xff
                let thirdOctet = (hostAddress >> 8) & 0xff
                if (firstOctet == 172 && secondOctet == 20 && thirdOctet == 10)
                    || (firstOctet == 192 && secondOctet == 168
                        && (thirdOctet == 43 || thirdOctet == 137)) {
                    return true
                }
            }
            currentInterface = interface.ifa_next
        }
        return false
    }

    private func verifyOrReconnect() {
        guard networkAvailable, targetHost != nil else { return }
        guard let socket else {
            reconnectImmediately()
            return
        }
        guard phase == .connected else { return }
        let currentGeneration = generation
        socket.sendPing { [weak self] error in
            guard let error else { return }
            print("WebSocket verification failed: \(error)")
            Task { @MainActor [weak self] in
                self?.scheduleReconnect(ifCurrentGeneration: currentGeneration)
            }
        }
    }

    private func reconnectImmediately() {
        guard targetHost != nil else { return }
        guard socket == nil else { return }
        guard reconnectTask != nil || phase != .connecting else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        phaseTransitionTask?.cancel()
        phaseTransitionTask = nil
        connectionTimeoutTask?.cancel()
        connectedTransitionTask?.cancel()
        connectedTransitionTask = nil
        hasReceivedSocketMessage = false
        setPhase(.reconnecting)
        openSocket()
    }

    private func setPhase(_ newPhase: ConnectionPhase) {
        guard phase != newPhase else { return }
        phase = newPhase
    }

    private func beginBackgroundTask() {
        guard backgroundTaskID == .invalid, targetHost != nil else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "GatewayKeepAlive") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundTask()
            }
        }
        if backgroundTaskID == .invalid {
            print("Unable to begin a background task for the gateway connection")
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }
}

private enum GatewayEncodingError: Error {
    case invalidPayload
}

private enum GatewayDecodingError: Error {
    case invalidSmsList
}

private struct EmptyPayload: Encodable {}
