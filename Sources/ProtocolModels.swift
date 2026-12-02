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

struct OtpReceived: Codable, Identifiable {
    var id: String
    var sender: String
    var code: String
    var body: String
    var simSlot: Int
    var timestampMs: Int64

    var receivedAt: Date {
        Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000)
    }
}

struct DiscoveredHost: Identifiable, Hashable {
    var id: String { "\(name).\(domain):\(port)" }
    var name: String
    var host: String
    var port: Int
    var domain: String

    var endpoint: String { "\(host):\(port)" }
}
