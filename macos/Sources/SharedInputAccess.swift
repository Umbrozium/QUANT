// The legacy C header exposes this option name as a mutable CFStringRef.
// Read the framework constant only. QUANT never assigns to it.
@preconcurrency import var ApplicationServices.kAXTrustedCheckOptionPrompt
import AppKit

/// AX permission for a specific app does not imply permission to post
/// system-wide events. Only an explicit user action can request either.
enum QInputAccess: Equatable {
    case pointer
    case buttons(bundleID: String?)

    var granted: Bool { check(prompt: false) }

    @discardableResult
    func request() -> Bool { check(prompt: true) }

    /// Keep the user guidance and the actual AX request on the same
    /// capability check, including builds made with an older SDK.
    var applicationTarget: String? {
        #if QUANT_AX_TARGETS
        if #available(macOS 27.3, *), case let .buttons(id?) = self, !id.isEmpty { return id }
        #endif
        return nil
    }

    private func check(prompt: Bool) -> Bool {
        switch self {
        case .pointer:
            return prompt ? CGRequestPostEventAccess() : CGPreflightPostEventAccess()
        case .buttons:
            var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt]
            // The target key only exists in the macOS 27.3 SDK and later.
            #if QUANT_AX_TARGETS
            if #available(macOS 27.3, *), let bundleID = applicationTarget {
                options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = bundleID
            }
            #endif
            return AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
    }
}

/// Informational only. The only approval gate for CGEvent.post is the
/// event-posting preflight, even if Accessibility reports broad access.
enum QPointerHint: Equatable {
    case unavailable, someApps, trusted

    init(anyAX: Bool, allAX: Bool?) {
        if allAX == true { self = .trusted }
        else if !anyAX { self = .unavailable }
        else if allAX == false { self = .someApps }
        else { self = .trusted }
    }

    static func diagnose() -> Self {
        let any = AXIsProcessTrusted()
        #if QUANT_AX_TARGETS
        if #available(macOS 27.3, *) {
            let options: [String: Any] = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false,
                kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications
            ]
            return .init(anyAX: any, allAX: AXIsProcessTrustedWithOptions(options as CFDictionary))
        }
        #endif
        return .init(anyAX: any, allAX: nil)
    }

    var explanation: String {
        switch self {
        case .unavailable:
            String(localized: "macOS reports no input access for this copy of QUANT. A previous build can have the same name.")
        case .someApps:
            String(localized: "macOS reports app-specific access. Sending clicks and key presses across apps requires system-wide permission.")
        case .trusted:
            String(localized: "macOS reports Accessibility access but still blocks input. Quit and reopen this copy of QUANT, then check again.")
        }
    }
}
