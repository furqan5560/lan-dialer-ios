import Foundation

struct Hello: Codable {
    var deviceName: String
    var protocolVersion: Int
    var udpPort: Int?

    private enum CodingKeys: String, CodingKey {
        case deviceName, protocolVersion, udpPort
    }

    init(deviceName: String, protocolVersion: Int, udpPort: Int? = nil) {
        self.deviceName = deviceName
        self.protocolVersion = protocolVersion
        self.udpPort = udpPort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceName = (try? container.decode(String.self, forKey: .deviceName)) ?? "LANDialer Host"
        protocolVersion = (try? container.decode(Int.self, forKey: .protocolVersion)) ?? 1
        udpPort = try? container.decodeIfPresent(Int.self, forKey: .udpPort)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deviceName, forKey: .deviceName)
        try container.encode(protocolVersion, forKey: .protocolVersion)
        if let udpPort {
            try container.encode(udpPort, forKey: .udpPort)
        } else {
            try container.encodeNil(forKey: .udpPort)
        }
    }
}

struct SimInfo: Codable, Identifiable, Hashable {
    var subscriptionId: Int
    var slotIndex: Int
    var displayName: String
    var carrierName: String
    var isDefaultVoice: Bool

    var id: Int { slotIndex }

    private enum CodingKeys: String, CodingKey {
        case subscriptionId, slotIndex, displayName, carrierName, isDefaultVoice
    }

    init(
        subscriptionId: Int,
        slotIndex: Int,
        displayName: String,
        carrierName: String,
        isDefaultVoice: Bool
    ) {
        self.subscriptionId = subscriptionId
        self.slotIndex = slotIndex
        self.displayName = displayName
        self.carrierName = carrierName
        self.isDefaultVoice = isDefaultVoice
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        subscriptionId = try container.decode(Int.self, forKey: .subscriptionId)
        slotIndex = try container.decode(Int.self, forKey: .slotIndex)
        displayName = (try? container.decode(String.self, forKey: .displayName)) ?? "SIM \(slotIndex)"
        carrierName = (try? container.decode(String.self, forKey: .carrierName)) ?? ""
        isDefaultVoice = (try? container.decode(Bool.self, forKey: .isDefaultVoice)) ?? false
    }
}

struct HostStatus: Codable {
    var batteryPct: Int
    var isCharging: Bool
    var signalLevel: Int
    var operatorName: String
    var sims: [SimInfo]

    private enum CodingKeys: String, CodingKey {
        case batteryPct, isCharging, signalLevel, operatorName, sims
    }

    init(
        batteryPct: Int,
        isCharging: Bool,
        signalLevel: Int,
        operatorName: String,
        sims: [SimInfo]
    ) {
        self.batteryPct = batteryPct
        self.isCharging = isCharging
        self.signalLevel = signalLevel
        self.operatorName = operatorName
        self.sims = sims
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        batteryPct = (try? container.decode(Int.self, forKey: .batteryPct)) ?? 0
        isCharging = (try? container.decode(Bool.self, forKey: .isCharging)) ?? false
        signalLevel = (try? container.decode(Int.self, forKey: .signalLevel)) ?? 0
        operatorName = (try? container.decode(String.self, forKey: .operatorName)) ?? ""
        sims = (try? container.decode([SimInfo].self, forKey: .sims)) ?? []
    }
}

struct Ping: Codable {
    var ts: Int64

    private enum CodingKeys: String, CodingKey {
        case ts
    }

    init(ts: Int64) {
        self.ts = ts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ts = (try? container.decode(Int64.self, forKey: .ts)) ?? 0
    }
}

struct Pong: Codable {
    var ts: Int64

    private enum CodingKeys: String, CodingKey {
        case ts
    }

    init(ts: Int64) {
        self.ts = ts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ts = (try? container.decode(Int64.self, forKey: .ts)) ?? 0
    }
}

enum CallPhase: String, Codable {
    case idle = "IDLE"
    case ringing = "RINGING"
    case dialing = "DIALING"
    case active = "ACTIVE"
    case ended = "ENDED"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self).uppercased()
        self = CallPhase(rawValue: raw) ?? .idle
    }
}

struct CallState: Codable {
    var callId: String
    var state: CallPhase

    private enum CodingKeys: String, CodingKey {
        case callId, state
    }

    init(callId: String, state: CallPhase) {
        self.callId = callId
        self.state = state
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        callId = try container.decode(String.self, forKey: .callId)
        state = (try? container.decode(CallPhase.self, forKey: .state)) ?? .idle
    }
}

struct IncomingCall: Codable {
    var callId: String
    var number: String
    var displayName: String?
    var simSlot: Int?
    var simLabel: String?
    var ringTarget: String
    var state: String

    private enum CodingKeys: String, CodingKey {
        case callId, number, displayName, simSlot, simLabel, ringTarget, state
    }

    init(
        callId: String,
        number: String,
        displayName: String? = nil,
        simSlot: Int? = nil,
        simLabel: String? = nil,
        ringTarget: String = "host",
        state: String = "ringing"
    ) {
        self.callId = callId
        self.number = number
        self.displayName = displayName
        self.simSlot = simSlot
        self.simLabel = simLabel
        self.ringTarget = ringTarget
        self.state = state
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        callId = try container.decode(String.self, forKey: .callId)
        number = (try? container.decode(String.self, forKey: .number)) ?? ""
        displayName = try? container.decodeIfPresent(String.self, forKey: .displayName)
        simSlot = try? container.decodeIfPresent(Int.self, forKey: .simSlot)
        simLabel = try? container.decodeIfPresent(String.self, forKey: .simLabel)
        ringTarget = (try? container.decode(String.self, forKey: .ringTarget)) ?? "host"
        state = (try? container.decode(String.self, forKey: .state)) ?? "ringing"
    }
}

struct RingStatus: Codable {
    var callId: String
    var ringTarget: String
    var state: String

    private enum CodingKeys: String, CodingKey {
        case callId, ringTarget, state
    }

    init(callId: String, ringTarget: String, state: String) {
        self.callId = callId
        self.ringTarget = ringTarget
        self.state = state
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        callId = try container.decode(String.self, forKey: .callId)
        ringTarget = (try? container.decode(String.self, forKey: .ringTarget)) ?? "host"
        state = (try? container.decode(String.self, forKey: .state)) ?? "ringing"
    }
}

struct MissedCallRecord: Codable, Identifiable {
    var id: String
    var number: String
    var displayName: String?
    var timestampMs: Int64
    var simSlot: Int?
    var simLabel: String?

    private enum CodingKeys: String, CodingKey {
        case id, number, displayName, timestampMs, simSlot, simLabel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(String.self, forKey: .id)) ?? UUID().uuidString
        number = (try? container.decode(String.self, forKey: .number)) ?? ""
        displayName = try? container.decodeIfPresent(String.self, forKey: .displayName)
        timestampMs = (try? container.decode(Int64.self, forKey: .timestampMs))
            ?? Int64(Date().timeIntervalSince1970 * 1_000)
        simSlot = try? container.decodeIfPresent(Int.self, forKey: .simSlot)
        simLabel = try? container.decodeIfPresent(String.self, forKey: .simLabel)
    }
}

struct RecentCallRecord: Codable, Identifiable {
    var callId: String
    var number: String
    var displayName: String?
    var timestampMs: Int64
    var missed: Bool
    var simSlot: Int?
    var simLabel: String?

    var id: String { callId }
}

struct MissedCallsSync: Codable {
    var calls: [MissedCallRecord]

    private enum CodingKeys: String, CodingKey {
        case calls
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        calls = (try? container.decode([MissedCallRecord].self, forKey: .calls)) ?? []
    }
}

struct AckMissedCalls: Codable {
    var ids: [String]
}

struct Dial: Codable {
    var number: String
    var simSlot: Int
    var subscriptionId: Int?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(number, forKey: .number)
        try container.encode(simSlot, forKey: .simSlot)
        if let subscriptionId {
            try container.encode(subscriptionId, forKey: .subscriptionId)
        } else {
            try container.encodeNil(forKey: .subscriptionId)
        }
    }
}

struct SelectSim: Codable {
    var simSlot: Int
}

struct Answer: Codable {
    var callId: String
}

struct Reject: Codable {
    var callId: String
}

struct Hangup: Codable {
    var callId: String
}

struct SetClientMute: Codable {
    var muted: Bool
}

struct CancelRing: Codable {
    var callId: String
    var reason: String

    private enum CodingKeys: String, CodingKey {
        case callId, reason
    }

    init(callId: String, reason: String) {
        self.callId = callId
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        callId = try container.decode(String.self, forKey: .callId)
        reason = (try? container.decode(String.self, forKey: .reason)) ?? "CANCELLED"
    }
}

struct SyncedSmsItem: Codable, Identifiable, Equatable {
    var id: String
    var sender: String
    var body: String
    var timestamp: Date
    var extractedCode: String?
    var isRead: Bool
    var simSlot: Int?

    private enum CodingKeys: String, CodingKey {
        case id, sender, from, address, body, message, text
        case timestamp, timestampMs, receivedAt, createdAt, date
        case extractedCode, code, isOtp, isRead, simSlot
    }

    init(
        id: String,
        sender: String,
        body: String,
        timestamp: Date,
        extractedCode: String? = nil,
        isRead: Bool = false,
        simSlot: Int? = nil
    ) {
        self.id = id
        self.sender = sender
        self.body = body
        self.timestamp = timestamp
        self.extractedCode = extractedCode
        self.isRead = isRead
        self.simSlot = simSlot
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sender = (try? container.decode(String.self, forKey: .sender))
            ?? (try? container.decode(String.self, forKey: .from))
            ?? (try? container.decode(String.self, forKey: .address))
            ?? "Unknown sender"
        body = (try? container.decode(String.self, forKey: .body))
            ?? (try? container.decode(String.self, forKey: .message))
            ?? (try? container.decode(String.self, forKey: .text))
            ?? ""
        if let extractedCode = try? container.decode(String.self, forKey: .extractedCode) {
            self.extractedCode = extractedCode
        } else {
            extractedCode = try? container.decode(String.self, forKey: .code)
        }
        isRead = (try? container.decode(Bool.self, forKey: .isRead)) ?? false
        simSlot = try? container.decode(Int.self, forKey: .simSlot)

        if let timestampMs = try? container.decode(Int64.self, forKey: .timestampMs) {
            timestamp = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000)
        } else if let rawTimestamp = (try? container.decode(Double.self, forKey: .timestamp))
                    ?? (try? container.decode(Double.self, forKey: .receivedAt))
                    ?? (try? container.decode(Double.self, forKey: .createdAt))
                    ?? (try? container.decode(Double.self, forKey: .date)) {
            let seconds = rawTimestamp > 10_000_000_000 ? rawTimestamp / 1_000 : rawTimestamp
            timestamp = Date(timeIntervalSince1970: seconds)
        } else if let timestampString = (try? container.decode(String.self, forKey: .timestamp))
                    ?? (try? container.decode(String.self, forKey: .receivedAt))
                    ?? (try? container.decode(String.self, forKey: .createdAt))
                    ?? (try? container.decode(String.self, forKey: .date)),
                  let parsedDate = ISO8601DateFormatter().date(from: timestampString) {
            timestamp = parsedDate
        } else {
            timestamp = Date()
        }

        id = (try? container.decode(String.self, forKey: .id)) ?? UUID().uuidString
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(sender, forKey: .sender)
        try container.encode(body, forKey: .body)
        try container.encode(Int64(timestamp.timeIntervalSince1970 * 1_000), forKey: .timestampMs)
        try container.encodeIfPresent(extractedCode, forKey: .extractedCode)
        try container.encode(isRead, forKey: .isRead)
        try container.encodeIfPresent(simSlot, forKey: .simSlot)
    }
}

typealias OtpRecord = SyncedSmsItem

struct DiscoveredHost: Identifiable, Hashable {
    var id: String { "\(name).\(domain):\(port)" }
    var name: String
    var host: String
    var port: Int
    var domain: String

    var endpoint: String { "\(host):\(port)" }
}
