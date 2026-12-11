import Foundation
import os

enum AppLog {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.landialer.ios",
        category: "LANDialer"
    )

    static func debug(_ message: @autoclosure () -> String) {
        #if DEBUG
        let text = message()
        logger.debug("\(text, privacy: .private)")
        #endif
    }

    static func error(_ message: @autoclosure () -> String) {
        #if DEBUG
        let text = message()
        logger.error("\(text, privacy: .private)")
        #endif
    }
}
