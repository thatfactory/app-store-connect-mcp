import Foundation

/// Only explicitly sanitized failures may cross the protocol boundary.
struct ServerError: Error {
    let code: String
    let message: String
    let disposition: String
    var details: Payload
    init(_ code: String, _ message: String, _ disposition: String = "notStarted", details: Payload = [:]) {
        self.code = code
        self.message = message
        self.disposition = disposition
        self.details = details
    }
    var payload: Payload {
        details.adding([
            "code": Payload(code), "message": Payload(message), "executionDisposition": Payload(disposition),
        ])
    }
    /// Suppress OS errors and private provider diagnostics.
    static func safe(_ error: any Error) -> Self {
        if let safe = error as? Self { return safe }
        if error is CancellationError { return Self("cancelled", "Request cancelled.") }
        return Self("internalError", "Operation failed; no sensitive details were recorded.")
    }
}
