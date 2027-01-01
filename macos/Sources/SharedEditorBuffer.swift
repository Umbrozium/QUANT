import Foundation

// Convert AppKit’s UTF-16-backed strings once per edit. Reusing the UTF-8
// buffer keeps SwiftUI binding comparisons cheap for long lists.
struct QEditorBuffer: Equatable {
    // NSPasteboard.string(forType:) consumes a leading UTF-8 byte order mark.
    // The explicit Paste buttons must preserve every byte of valid text.
    static func clipboardText(from data: Data?) throws -> String {
        guard let data, !data.isEmpty else { throw QError("The clipboard does not contain text.") }
        guard let text = String(validating: data, as: UTF8.self) else {
            throw QError("The clipboard text is not valid UTF-8.")
        }
        return text
    }

    // Swift string equality treats composed and decomposed accents as equal. Compare
    // the actual bytes, skipping a scan when SwiftUI reuses the same UTF-8 buffer.
    static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        var left = lhs, right = rhs
        return left.withUTF8 { a in
            right.withUTF8 { b in
                a.count == b.count && (a.baseAddress == b.baseAddress || a.elementsEqual(b))
            }
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        sameBytes(lhs.text, rhs.text)
    }

    private var storage = ""

    // Let editors bind directly to the value without skipping the UTF-8 check.
    var text: String {
        get { storage }
        set { _ = replace(with: newValue) }
    }

    mutating func replace(with value: String) -> Bool {
        var next = value
        next.makeContiguousUTF8()
        guard !Self.sameBytes(storage, next) else { return false }
        storage = next
        return true
    }
}
