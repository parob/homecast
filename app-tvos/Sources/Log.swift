import Foundation
import os

/// The few lines of logging the code shared with the main app expects.
enum Log {
    private static let logger = Logger(subsystem: "cloud.homecast.tv", category: "apple-home")
    static func info(_ message: String, category: String = "") { logger.info("\(message, privacy: .public)") }
    static func error(_ message: String, category: String = "") { logger.error("\(message, privacy: .public)") }
}
