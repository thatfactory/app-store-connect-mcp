import AppLogger
import Foundation

/// A fixed vocabulary prevents leaking request arguments, account data or URLs.
enum Diagnostics: String, CaseIterable {
    case cancelled, completed, failed, inFlight, reconciled, running, stopped, uncertain
    var message: String { "🏪 operation | outcome=" + rawValue }
    var failure: Bool { self == .failed || self == .uncertain }
    /// Emit one outcome to the system log without touching protocol streams.
    func record() {
        AppLogger(subsystem: "com.thatfactory.app-store-connect-mcp", category: "operation").log(
            level: failure ? .error : .info, message)
    }
}
