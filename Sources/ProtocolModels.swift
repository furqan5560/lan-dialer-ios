import Foundation

struct Hello: Codable {
    var deviceName: String
    var protocolVersion: Int
    var udpPort: Int?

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
}

struct HostStatus: Codable {
    var batteryPct: Int
    var isCharging: Bool
    var signalLevel: Int
    var operatorName: String
    var sims: [SimInfo]
}

struct Ping: Codable {
    var ts: Int64
}

struct Pong: Codable {
    var ts: Int64
}

enum CallPhase: String, Codable {
    case idle = "IDLE"
    case ringing = "RINGING"
    case dialing = "DIALING"
    case active = "ACTIVE"
    case ended = "ENDED"
}

struct CallState: Codable {
    var callId: String
    var state: CallPhase
}

struct IncomingCall: Codable {
    var callId: String
    var number: String
    var displayName: String?
    var simSlot: Int?
    var simLabel: String?
    var ringTarget: String
    var state: String
}

struct RingStatus: Codable {
    var callId: String
    var ringTarget: String
    var state: String
}

struct MissedCallRecord: Codable, Identifiable {
    var id: String
    var number: String
    var displayName: String?
    var timestampMs: Int64
    var simSlot: Int?
    var simLabel: String?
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
        case id, sender, body, timestamp, timestampMs, extractedCode, code, isOtp, isRead, simSlot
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
        sender = try container.decodeIfPresent(String.self, forKey: .sender) ?? "Unknown sender"
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
        if let extractedCode = try container.decodeIfPresent(String.self, forKey: .extractedCode) {
            self.extractedCode = extractedCode
        } else {
            extractedCode = try container.decodeIfPresent(String.self, forKey: .code)
        }
        isRead = try container.decodeIfPresent(Bool.self, forKey: .isRead) ?? false
        simSlot = try container.decodeIfPresent(Int.self, forKey: .simSlot)

        if let timestampMs = try container.decodeIfPresent(Int64.self, forKey: .timestampMs) {
            timestamp = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000)
        } else if let rawTimestamp = try? container.decode(Double.self, forKey: .timestamp) {
            let seconds = rawTimestamp > 10_000_000_000 ? rawTimestamp / 1_000 : rawTimestamp
            timestamp = Date(timeIntervalSince1970: seconds)
        } else if let timestampString = try? container.decode(String.self, forKey: .timestamp),
                  let parsedDate = ISO8601DateFormatter().date(from: timestampString) {
            timestamp = parsedDate
        } else {
            timestamp = Date()
        }

        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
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
