import Foundation

/// Only pass app-owned display strings here. User content, engine identifiers,
/// file paths and saved settings are always kept verbatim.
enum QLanguage {
    static func catalog(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: "Catalog")
    }

    /// For fixed, runtime-selected labels such as the raw values of a menu.
    /// Use String(localized:) for literals and any interpolated text.
    static func label(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }
}
