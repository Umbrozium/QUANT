import Foundation

struct QError: LocalizedError {
    let message: String
    init(_ message: String.LocalizationValue) { self.message = String(localized: message) }
    // Framework and subprocess diagnostics have already been formatted.
    init(verbatim message: String) { self.message = message }
    var errorDescription: String? { message }
}
