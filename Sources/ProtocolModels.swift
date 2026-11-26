import Foundation

struct Hello: Codable {
    var client: String = "LANDialer"
    var version: Int = 1
}

struct SimInfo: Codable, Identifiable, Hashable {
    var simSlot: Int
    var label: String
    var carrierName: String

    var id: Int { simSlot }
}

struct HostStatus: Codable {
    var activeSims: [SimInfo]
}

struct Ping: Codable {
    var timestampMs: Int64
}

struct Pong: Codable {
    var timestampMs: Int64?
}

enum CallPhase: String, Codable {
    case idle = "IDLE"
    case ringing = "RINGING"
    case dialing = "DIALING"
    case active = "ACTIVE"
    case ended = "ENDED"
}

struct CallState: Codable {
    var state: CallPhase
    var callerNumber: String?
    var callerName: String?
    var simSlot: Int?
}

struct Dial: Codable {
    var number: String
    var simSlot: Int
}

struct Answer: Codable {}

struct Reject: Codable {}

struct Hangup: Codable {}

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
