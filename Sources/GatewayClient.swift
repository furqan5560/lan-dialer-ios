import Foundation
import Combine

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
    @Published private(set) var callState: CallState?

    var onOtpReceived: ((OtpReceived) -> Void)?

    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var generation = 0
    private var reconnectAttempt = 0
    private var targetHost: String?
    private var targetPort = 8765

    func connect(host: String, port: Int, reconnecting: Bool = false) {
        let cleanedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedHost.isEmpty, (1...65_535).contains(port) else {
            print("Invalid gateway endpoint: \(cleanedHost):\(port)")
            return
        }

        reconnectTask?.cancel()
        targetHost = cleanedHost
        targetPort = port
        endpoint = "\(cleanedHost):\(port)"
        phase = reconnecting ? .reconnecting : .connecting
        reconnectAttempt = 0
        openSocket()
    }

    func reconnect() {
        guard let targetHost else {
            phase = .searching
            return
        }
        connect(host: targetHost, port: targetPort)
    }

    func dial(number: String, simSlot: Int) {
        send(Dial(number: number, simSlot: simSlot), type: "dial")
    }

    func answer() { send(Answer(), type: "answer") }
    func reject() { send(Reject(), type: "reject") }
    func hangup() { send(Hangup(), type: "hangup") }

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
        receiveTask?.cancel()
        pingTask?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)

        let newSocket = URLSession.shared.webSocketTask(with: url)
        socket = newSocket
        newSocket.resume()
        phase = .connected
        send(Hello(), type: "hello")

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
            socket.send(.string(String(decoding: data, as: UTF8.self))) { error in
                if let error {
                    print("WebSocket send failed: \(error)")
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
                try handle(data)
            }
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            print("WebSocket receive failed: \(error)")
            scheduleReconnect()
        }
    }

    private func handle(_ data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            throw GatewayEncodingError.missingMessageType
        }

        let decoder = JSONDecoder()
        switch type {
        case "host_status":
            hostStatus = try decoder.decode(HostStatus.self, from: data)
        case "pong":
            _ = try decoder.decode(Pong.self, from: data)
        case "call_state":
            callState = try decoder.decode(CallState.self, from: data)
        case "otp_received":
            onOtpReceived?(try decoder.decode(OtpReceived.self, from: data))
        case "hello":
            break
        default:
            print("Ignoring unknown gateway message type: \(type)")
        }
    }

    private func keepAlive(on socket: URLSessionWebSocketTask, generation: Int) async {
        while !Task.isCancelled, generation == self.generation {
            do {
                try await Task.sleep(for: .seconds(25))
                guard generation == self.generation else { return }
                send(Ping(timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)), type: "ping")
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
                scheduleReconnect()
                return
            }
        }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil || reconnectTask?.isCancelled == true else { return }
        generation += 1
        receiveTask?.cancel()
        pingTask?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        phase = .reconnecting

        let delays: [UInt64] = [1, 2, 5]
        let delay = delays[min(reconnectAttempt, delays.count - 1)]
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
}

private enum GatewayEncodingError: Error {
    case invalidPayload
    case missingMessageType
}
