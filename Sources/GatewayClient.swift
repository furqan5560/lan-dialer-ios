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
    var onRingStatusChanged: ((RingStatus) -> Void)?
    var onRingCancelled: ((CancelRing) -> Void)?
    var onCallActionRequested: ((String) -> Void)?
    var onCallUserDeclined: ((String) -> Void)?
    var onLocalNetworkChanged: (() -> Void)?
    var onMissedCallsReceived: (([MissedCallRecord]) -> Void)?

    let callKitManager = CallKitManager()
    private lazy var sessionDelegate = WebSocketSessionDelegate(
        onOpen: { [weak self] task in
            Task { @MainActor [weak self] in
                self?.handleSocketDidOpen(task)
            }
        },
        onClose: { [weak self] task, _ in
            Task { @MainActor [weak self] in
                self?.handleSocketTerminated(task)
            }
        },
        onComplete: { [weak self] task, error in
            Task { @MainActor [weak self] in
                if let error {
                    AppLog.error("WebSocket completed with error: \(error)")
                }
                self?.handleSocketTerminated(task)
            }
        }
    )
    private lazy var urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 60
        return URLSession(configuration: configuration, delegate: sessionDelegate, delegateQueue: nil)
    }()
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var phaseTransitionTask: Task<Void, Never>?
    private var connectionTimeoutTask: Task<Void, Never>?
    private var stableConnectionTask: Task<Void, Never>?
    private var pathDebounceTask: Task<Void, Never>?
    private var pingVerificationTask: Task<Void, Never>?
    private var generation = 0
    private var reconnectAttempt = 0
    private var hasOpenedSocket = false
    private var hasReceivedSocketMessage = false
    private var lastInboundAt = Date()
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
    private var lastLocalInterfaceSignature: [String] = []
    private var lastLocalIPv4Signature: String = ""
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
                    AppLog.error("Ignoring invalid UDP audio port: \(port)")
                    return
                }
                self.udpAudioPort = Int(port)
                if self.hasOpenedSocket {
                    self.sendHello()
                }
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let localSignature = path.availableInterfaces
                .filter { $0.type == .wifi || $0.type == .wiredEthernet || $0.type == .other }
                .map(\.name)
                .sorted()
            Task { @MainActor in
                self?.scheduleNetworkPathEvaluation(isAvailable: available, localSignature: localSignature)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    func connect(host: String, port: Int, reconnecting: Bool = false, force: Bool = false) {
        let cleanedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleanedHost.isEmpty, (1...65_535).contains(port) else {
            AppLog.error("Invalid gateway endpoint configuration")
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
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        stableConnectionTask?.cancel()
        stableConnectionTask = nil
        targetHost = cleanedHost
        targetPort = port
        refreshHotspotConnection()
        audioBridge.resolveRemoteHost(cleanedHost)
        endpoint = "\(cleanedHost):\(port)"
        setPhase(reconnecting ? .reconnecting : .connecting)
        reconnectAttempt = 0
        openSocket()
    }

    func disconnect() {
        pingVerificationTask?.cancel()
        pingVerificationTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        phaseTransitionTask?.cancel()
        phaseTransitionTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        stableConnectionTask?.cancel()
        stableConnectionTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        generation += 1
        let activeSocket = socket
        socket = nil
        activeSocket?.cancel(with: .goingAway, reason: nil)
        hasOpenedSocket = false
        hasReceivedSocketMessage = false
        helloSocketGeneration = nil
        announcedAudioPort = nil
        targetHost = nil
        endpoint = nil
        hostStatus = nil
        isOtpHotspotRestricted = false
        reconnectAttempt = 0
        clearCallState()
        endBackgroundTask()
        setPhase(.searching)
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
            AppLog.error("Ignoring invalid SIM slot: \(slot)")
            return
        }
        selectedSimSlot = slot
        guard socket != nil, hasOpenedSocket else { return }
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
        onCallUserDeclined?(callId)
        guard socket != nil, hasOpenedSocket else {
            clearCallState()
            return
        }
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
        guard socket != nil, hasOpenedSocket else {
            clearCallState()
            return
        }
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
        guard !ids.isEmpty else { return }
        send(AckMissedCalls(ids: ids), type: "ack_missed_calls")
    }

    func refreshRecentSms() {
        guard socket != nil, hasOpenedSocket else { return }
        send(EmptyPayload(), type: "get_recent_sms")
    }

    private func openSocket() {
        guard let targetHost else {
            scheduleReconnect()
            return
        }
        let resolvedUrl: URL?
        if targetHost.contains(":") {
            let bare = targetHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let encoded = bare.contains("%25") ? bare : bare.replacingOccurrences(of: "%", with: "%25")
            resolvedUrl = URL(string: "ws://[\(encoded)]:\(targetPort)")
        } else {
            var components = URLComponents()
            components.scheme = "ws"
            components.host = targetHost
            components.port = targetPort
            resolvedUrl = components.url
        }
        guard let url = resolvedUrl else {
            scheduleReconnect()
            return
        }

        generation += 1
        let currentGeneration = generation
        hasOpenedSocket = false
        hasReceivedSocketMessage = false
        helloSocketGeneration = nil
        announcedAudioPort = nil
        lastInboundAt = Date()
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        stableConnectionTask?.cancel()
        stableConnectionTask = nil
        let previousSocket = socket
        socket = nil
        previousSocket?.cancel(with: .goingAway, reason: nil)

        let newSocket = urlSession.webSocketTask(with: url)
        socket = newSocket
        reconnectTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self,
                      self.generation == currentGeneration,
                      !self.hasOpenedSocket else { return }
                self.scheduleReconnect(ifCurrentGeneration: currentGeneration)
            } catch {
                return
            }
        }
        newSocket.resume()

        receiveTask = Task { [weak self, weak newSocket] in
            guard let self, let newSocket else { return }
            await self.receiveMessages(from: newSocket, generation: currentGeneration)
        }
    }

    private func handleSocketDidOpen(_ task: URLSessionWebSocketTask) {
        guard task === socket else { return }
        promoteSocketConnected(generation: generation)
    }

    private func handleSocketTerminated(_ task: URLSessionWebSocketTask) {
        guard task === socket else { return }
        scheduleReconnect(ifCurrentGeneration: generation)
    }

    private func promoteSocketConnected(generation expectedGeneration: Int) {
        guard expectedGeneration == self.generation, socket != nil, !hasOpenedSocket else { return }
        hasOpenedSocket = true
        lastInboundAt = Date()
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        phaseTransitionTask?.cancel()
        phaseTransitionTask = nil
        setPhase(.connected)

        sendHello()
        send(SelectSim(simSlot: selectedSimSlot), type: "select_sim")
        send(EmptyPayload(), type: "get_recent_sms")

        if let currentSocket = socket {
            pingTask?.cancel()
            pingTask = Task { [weak self, weak currentSocket] in
                guard let self, let currentSocket else { return }
                await self.keepAlive(on: currentSocket, generation: expectedGeneration)
            }
        }

        stableConnectionTask?.cancel()
        stableConnectionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self,
                      self.generation == expectedGeneration,
                      self.phase == .connected else { return }
                self.reconnectAttempt = 0
            } catch {
                return
            }
        }
    }

    private func send<Payload: Encodable>(_ payload: Payload, type: String) {
        guard let socket, hasOpenedSocket else {
            AppLog.debug("Cannot send gateway message '\(type)': WebSocket is not connected")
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
                    AppLog.error("WebSocket send failed: \(error)")
                    Task { @MainActor [weak self] in
                        self?.scheduleReconnect(ifCurrentGeneration: currentGeneration)
                    }
                }
            }
        } catch {
            AppLog.error("Unable to encode WebSocket message '\(type)': \(error)")
        }
    }

    private func receiveMessages(from socket: URLSessionWebSocketTask, generation: Int) async {
        do {
            while !Task.isCancelled, generation == self.generation {
                let message = try await socket.receive()
                guard generation == self.generation else { return }
                lastInboundAt = Date()
                let data: Data
                switch message {
                case .data(let bytes):
                    data = bytes
                case .string(let text):
                    data = Data(text.utf8)
                @unknown default:
                    continue
                }
                if !hasOpenedSocket {
                    promoteSocketConnected(generation: generation)
                }
                hasReceivedSocketMessage = true
                handle(data)
            }
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            AppLog.error("WebSocket receive failed: \(error)")
            scheduleReconnect(ifCurrentGeneration: generation)
        }
    }

    private func handle(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            AppLog.debug("Ignoring gateway message without a valid type")
            return
        }

        let decoder = JSONDecoder()
        do {
            switch type {
            case "hello":
                let hello = try decoder.decode(Hello.self, from: data)
                if let udpPort = hello.udpPort, (1...65_535).contains(udpPort), let targetHost {
                    audioBridge.configurePeer(host: targetHost, port: udpPort)
                }
            case "ping":
                let ping = try decoder.decode(Ping.self, from: data)
                send(Pong(ts: ping.ts), type: "pong")
            case "pong":
                _ = try decoder.decode(Pong.self, from: data)
            case "host_status":
                hostStatus = try decoder.decode(HostStatus.self, from: data)
            case "incoming_call":
                let call = try decoder.decode(IncomingCall.self, from: data)
                incomingCall = call
                if let state = CallPhase(rawValue: call.state.uppercased()) {
                    updateCallState(CallState(callId: call.callId, state: state))
                } else {
                    reportIncomingCallIfNeeded(call)
                }
            case "ring_status":
                let status = try decoder.decode(RingStatus.self, from: data)
                ringStatus = status
                onRingStatusChanged?(status)
            case "cancel_ring":
                let cancelled = try decoder.decode(CancelRing.self, from: data)
                onRingCancelled?(cancelled)
                if let uuid = callKitUUIDByCallId[cancelled.callId], callState?.state != .active {
                    let reason: CXCallEndedReason = cancelled.reason == "ANSWERED_LOCALLY"
                        ? .answeredElsewhere
                        : .unanswered
                    callKitManager.reportCallEnded(uuid: uuid, reason: reason)
                }
                if incomingCall?.callId == cancelled.callId {
                    incomingCall = nil
                }
                if callState?.callId == cancelled.callId && callState?.state == .ringing {
                    callState = nil
                    audioBridge.setCallAudioActive(false)
                    onCallStateChanged?(nil)
                }
            case "call_state":
                updateCallState(try decoder.decode(CallState.self, from: data))
            case "missed_calls_sync":
                let sync = try decoder.decode(MissedCallsSync.self, from: data)
                missedCalls = sync.calls
                onMissedCallsReceived?(missedCalls)
                if !sync.calls.isEmpty {
                    acknowledgeMissedCalls(ids: Array(Set(sync.calls.map(\.id))))
                }
            case "sms_received", "otp_received", "sms", "otp", "message_received":
                let item = try decodeSmsItem(from: object)
                setOtpHotspotRestricted(false)
                onSmsReceived?(item)
            case "sms_list", "otp_list":
                let items = try decodeSmsList(from: object)
                setOtpHotspotRestricted(false)
                onSmsListReceived?(items)
            case "sms_restricted":
                let reason = object["reason"] as? String
                setOtpHotspotRestricted(reason == nil || reason == "hotspot_required")
            default:
                AppLog.debug("Ignoring unknown gateway message type: \(type)")
            }
        } catch {
            AppLog.error("Ignoring malformed gateway message '\(type)': \(error)")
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
              hasOpenedSocket,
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
        if state.state == .ended || state.state == .idle {
            if let uuid = callKitUUIDByCallId[state.callId] {
                let reason: CXCallEndedReason = previousState?.state == .ringing ? .unanswered : .remoteEnded
                callKitManager.reportCallEnded(uuid: uuid, reason: reason)
            }
            if incomingCall?.callId == state.callId {
                incomingCall = nil
            }
        }
        onCallStateChanged?(state)
    }

    private func reportIncomingCallIfNeeded(_ call: IncomingCall) {
        guard phase == .connected || hasOpenedSocket || hasReceivedSocketMessage else { return }
        if let existingUUID = callKitUUIDByCallId[call.callId] {
            callKitManager.updateIncomingCall(
                uuid: existingUUID,
                handle: call.number,
                displayName: call.displayName
            )
            return
        }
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
        ringStatus = nil
        audioBridge.setCallAudioActive(false)
        onCallStateChanged?(nil)
    }

    private func keepAlive(on socket: URLSessionWebSocketTask, generation: Int) async {
        while !Task.isCancelled, generation == self.generation, self.socket === socket {
            do {
                try await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, generation == self.generation, self.socket === socket else { return }
                if Date().timeIntervalSince(lastInboundAt) > 45 {
                    AppLog.debug("WebSocket keep-alive timed out waiting for host frame")
                    scheduleReconnect(ifCurrentGeneration: generation)
                    return
                }
                send(Ping(ts: Int64(Date().timeIntervalSince1970 * 1_000)), type: "ping")
                socket.sendPing { [weak self] error in
                    guard let error else { return }
                    AppLog.error("WebSocket ping failed: \(error)")
                    Task { @MainActor [weak self] in
                        self?.scheduleReconnect(ifCurrentGeneration: generation)
                    }
                }
            } catch {
                return
            }
        }
    }

    private func scheduleReconnect(ifCurrentGeneration expectedGeneration: Int? = nil) {
        guard expectedGeneration == nil || expectedGeneration == generation else { return }
        guard reconnectTask == nil || reconnectTask?.isCancelled == true else { return }
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        stableConnectionTask?.cancel()
        stableConnectionTask = nil
        hasOpenedSocket = false
        hasReceivedSocketMessage = false
        let currentSocket = socket
        socket = nil
        currentSocket?.cancel(with: .goingAway, reason: nil)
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

        let backoffDelays = [2, 4, 8, 15]
        let delaySeconds = backoffDelays[min(reconnectAttempt, backoffDelays.count - 1)]
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
                guard !Task.isCancelled, let self else { return }
                self.reconnectTask = nil
                self.openSocket()
            } catch {
                return
            }
        }
    }

    private func scheduleNetworkPathEvaluation(isAvailable: Bool, localSignature: [String]) {
        pathDebounceTask?.cancel()
        pathDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            let ipv4Signature = Self.currentLocalIPv4Signature()
            self.networkPathChanged(
                isAvailable: isAvailable,
                localSignature: localSignature,
                ipv4Signature: ipv4Signature
            )
        }
    }

    private func networkPathChanged(isAvailable: Bool, localSignature: [String], ipv4Signature: String) {
        refreshHotspotConnection()
        let becameAvailable = hasObservedNetworkPath && isAvailable && !networkAvailable
        let localInterfacesChanged = hasObservedNetworkPath
            && (localSignature != lastLocalInterfaceSignature || ipv4Signature != lastLocalIPv4Signature)
        hasObservedNetworkPath = true
        networkAvailable = isAvailable
        lastLocalInterfaceSignature = localSignature
        lastLocalIPv4Signature = ipv4Signature
        if becameAvailable || localInterfacesChanged {
            onLocalNetworkChanged?()
        }
        guard isAvailable, targetHost != nil else { return }
        if becameAvailable || (socket == nil && phase == .reconnecting) {
            reconnectImmediately()
        } else if localInterfacesChanged {
            if hasOpenedSocket && phase == .connected {
                verifyOrReconnect()
            } else {
                reconnectImmediately()
            }
        }
    }

    private func refreshHotspotConnection() {
        let isHotspot = isDirectHotspotLink()
        guard isHotspot != isOnDirectHotspot else { return }
        isOnDirectHotspot = isHotspot
        onHotspotConnectionChanged?(isHotspot)
        if isHotspot && phase == .connected {
            refreshRecentSms()
        }
    }

    private func setOtpHotspotRestricted(_ isRestricted: Bool) {
        guard isOtpHotspotRestricted != isRestricted else { return }
        isOtpHotspotRestricted = isRestricted
        onOtpHotspotRestrictionChanged?(isRestricted)
    }

    private func isDirectHotspotLink() -> Bool {
        if let targetHost {
            if Self.isHotspotHostAddress(targetHost) {
                return true
            }
        }

        var firstInterface: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstInterface) == 0 else {
            AppLog.error("Unable to inspect network interfaces for hotspot status")
            return false
        }
        defer { freeifaddrs(firstInterface) }

        var currentInterface = firstInterface
        while let interface = currentInterface?.pointee {
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0
            guard isUp else {
                currentInterface = interface.ifa_next
                continue
            }
            let name = String(cString: interface.ifa_name)
            if name == "bridge100"
                || name.hasPrefix("ap")
                || name.hasPrefix("swlan")
                || name.hasPrefix("softap")
                || name.hasPrefix("rndis") {
                return true
            }
            if let address = interface.ifa_addr,
               address.pointee.sa_family == sa_family_t(AF_INET) {
                let ipv4Address = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let hostAddress = UInt32(bigEndian: ipv4Address.sin_addr.s_addr)
                if Self.isHotspotIPv4(hostAddress) {
                    return true
                }
            }
            currentInterface = interface.ifa_next
        }
        return false
    }

    private static func isHotspotHostAddress(_ host: String) -> Bool {
        var addr = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &addr) == 1 }) else { return false }
        return isHotspotIPv4(UInt32(bigEndian: addr.s_addr))
    }

    private static func isHotspotIPv4(_ hostAddress: UInt32) -> Bool {
        let firstOctet = (hostAddress >> 24) & 0xff
        let secondOctet = (hostAddress >> 16) & 0xff
        let thirdOctet = (hostAddress >> 8) & 0xff
        let fourthOctet = hostAddress & 0xff
        if firstOctet == 172 && secondOctet == 20 && thirdOctet == 10 && fourthOctet <= 15 {
            return true
        }
        return firstOctet == 192 && secondOctet == 168 && (thirdOctet == 43 || thirdOctet == 137)
    }

    private static func currentLocalIPv4Signature() -> String {
        var firstInterface: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstInterface) == 0 else { return "" }
        defer { freeifaddrs(firstInterface) }

        var entries: [String] = []
        var current = firstInterface
        while let iface = current?.pointee {
            let name = String(cString: iface.ifa_name)
            if !name.hasPrefix("lo") && !name.hasPrefix("pdp_ip"),
               let addr = iface.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                var ipv4 = unsafeBitCast(addr.pointee, to: sockaddr_in.self)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &ipv4.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    entries.append("\(name)=\(String(cString: buf))")
                }
            }
            current = iface.ifa_next
        }
        return entries.sorted().joined(separator: ";")
    }

    private func verifyOrReconnect() {
        guard networkAvailable, targetHost != nil else { return }
        guard let socket, hasOpenedSocket else {
            reconnectImmediately()
            return
        }
        guard phase == .connected else { return }
        let currentGeneration = generation
        pingVerificationTask?.cancel()
        pingVerificationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3.5))
                guard !Task.isCancelled, let self,
                      self.generation == currentGeneration,
                      self.socket === socket else { return }
                AppLog.debug("WebSocket verification ping timed out after 3.5s")
                self.scheduleReconnect(ifCurrentGeneration: currentGeneration)
            } catch {
                return
            }
        }
        socket.sendPing { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration else { return }
                self.pingVerificationTask?.cancel()
                self.pingVerificationTask = nil
                if let error {
                    AppLog.error("WebSocket verification failed: \(error)")
                    self.scheduleReconnect(ifCurrentGeneration: currentGeneration)
                }
            }
        }
    }

    private func reconnectImmediately() {
        guard targetHost != nil else { return }
        if socket != nil && hasOpenedSocket && phase == .connected {
            return
        }
        pingVerificationTask?.cancel()
        pingVerificationTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        phaseTransitionTask?.cancel()
        phaseTransitionTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        stableConnectionTask?.cancel()
        stableConnectionTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        let staleSocket = socket
        socket = nil
        staleSocket?.cancel(with: .goingAway, reason: nil)
        hasOpenedSocket = false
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
            AppLog.error("Unable to begin a background task for the gateway connection")
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }
}

private final class WebSocketSessionDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    let onOpen: (URLSessionWebSocketTask) -> Void
    let onClose: (URLSessionWebSocketTask, URLSessionWebSocketTask.CloseCode) -> Void
    let onComplete: (URLSessionWebSocketTask, Error?) -> Void

    init(
        onOpen: @escaping (URLSessionWebSocketTask) -> Void,
        onClose: @escaping (URLSessionWebSocketTask, URLSessionWebSocketTask.CloseCode) -> Void,
        onComplete: @escaping (URLSessionWebSocketTask, Error?) -> Void
    ) {
        self.onOpen = onOpen
        self.onClose = onClose
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol negotiatedProtocol: String?
    ) {
        onOpen(webSocketTask)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        onClose(webSocketTask, closeCode)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let webSocketTask = task as? URLSessionWebSocketTask else { return }
        onComplete(webSocketTask, error)
    }
}

private enum GatewayEncodingError: Error {
    case invalidPayload
}

private enum GatewayDecodingError: Error {
    case invalidSmsList
}

private struct EmptyPayload: Encodable {}
