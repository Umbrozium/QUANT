import SwiftUI
import AppKit
import Accessibility

/// One palette for small labels and native controls on both window surfaces.
/// Keep the system accent's hue. The light tint on a dark window also lets
/// AppKit use black text for the filled action.
enum MacInk: ShapeStyle {
    case hint, accent, warning, problem, success, plain(Color)

    func resolve(in environment: EnvironmentValues) -> Color {
        let color: Color
        switch self {
        case .hint: return .primary.opacity(environment.colorSchemeContrast == .increased ? 0.88 : 0.74)
        case .plain(let value): return value
        case .accent: color = Color(nsColor: .controlAccentColor)
        case .warning: color = .orange
        case .problem: color = .red
        case .success: color = .green
        }
        let dark = environment.colorScheme == .dark
        let stronger = environment.colorSchemeContrast == .increased
        let target: Float = dark ? (stronger ? 0.69 : 0.56) : (stronger ? 0.065 : 0.11)
        var c = color.resolve(in: environment)
        let luminance = 0.2126 * c.linearRed + 0.7152 * c.linearGreen + 0.0722 * c.linearBlue
        if dark ? luminance >= target : luminance <= target { return Color(c) }
        // Mix in linear sRGB so the label remains legible for other accent colors.
        let bound: Float = dark ? 1 : 0
        let mix = (target - luminance) / (bound - luminance)
        c.linearRed += mix * (bound - c.linearRed)
        c.linearGreen += mix * (bound - c.linearGreen)
        c.linearBlue += mix * (bound - c.linearBlue)
        return Color(c)
    }
}

private struct MacGlassKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    @Entry var quantGlassTint: Color? = nil
    var quantGlass: Bool {
        get { self[MacGlassKey.self] }
        set { self[MacGlassKey.self] = newValue }
    }
}

/// Keep content identity stable across theme changes. A panel may own a
/// running operation and a field may be the window's first responder.
private struct NavigationSurface: ViewModifier {
    @Environment(\.quantGlass) private var enabled
    @Environment(\.quantGlassTint) private var tint
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let radius: CGFloat
    let interactive: Bool

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let responds = interactive && isEnabled && !reduceMotion
            content.glassEffect(enabled ? .regular.tint(tint).interactive(responds) : .identity, in: shape)
        } else {
            content.background { if enabled { frosted(shape) } }
        }
        #else
        content.background { if enabled { frosted(shape) } }
        #endif
    }

    private func frosted(_ shape: RoundedRectangle) -> some View {
        shape.fill(.regularMaterial).overlay { if let tint { shape.fill(tint) } }
    }
}

extension View {
    func navigationGlass(_ radius: CGFloat, interactive: Bool = false) -> some View {
        modifier(NavigationSurface(radius: radius, interactive: interactive))
    }
}

/// Keep headers outside the scroll view. A safe-area inset still allows
/// rows to scroll behind the hidden title bar, above the visible controls.
struct MacBarBackground: View {
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // The window supplies the material. Only the controls carry glass.
        (glass ? Color.clear : MacCanvas.classic(scheme))
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .overlay(alignment: .bottom) {
                if glass {
                    Rectangle().fill(.primary.opacity(contrast == .increased ? 0.38 : 0.08)).frame(height: 0.5)
                } else { Divider() }
            }
    }
}

enum MacCanvas {
    static func classic(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.046, green: 0.046, blue: 0.056) : Color(white: 0.99)
    }
}

/// Native window material samples the desktop. Tint the reading area with a
/// semantic system colour, leaving the sidebar and controls on a separate layer.
struct MacWindowSurface: ViewModifier {
    let glass: Bool
    func body(content: Content) -> some View {
        content
            .containerBackground(glass ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(Color(nsColor: .windowBackgroundColor)), for: .window)
            .toolbarBackgroundVisibility(glass ? .hidden : .automatic, for: .windowToolbar)
    }
}

struct MacBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary)
            .background {
                Capsule().fill(.primary.opacity(configuration.isPressed ? 0.18 : hovered ? 0.10 : glass ? 0.045 : 0))
                    .navigationGlass(18, interactive: true)
            }
            .overlay { Capsule().strokeBorder(.primary.opacity(contrast == .increased ? 0.5 : 0)).allowsHitTesting(false) }
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = $0 }
    }
}

struct MacSearchField: View {
    let prompt: String
    @Binding var query: String
    var focus: FocusState<Bool>.Binding? = nil
    var shortcut = false
    var feedback: (hint: String, announcement: String?)? = nil
    var navigate: ((Int) -> Bool)? = nil
    var submit: () -> Void = {}
    @FocusState private var localFocus: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let field = focus ?? $localFocus
        let shape = RoundedRectangle(cornerRadius: glass ? 18 : 9, style: .continuous)
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.body.weight(.medium)).accessibilityHidden(true)
            TextField(QLanguage.label(prompt), text: $query).textFieldStyle(.plain)
                .focused(field).onSubmit(submit)
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { key in
                    guard let navigate, key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
                          (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                    else { return .ignored }
                    return navigate(key.key == .downArrow ? 1 : -1) ? .handled : .ignored
                }
                .onExitCommand { query = ""; field.wrappedValue = false }
                .accessibilityLabel(QLanguage.label(prompt))
                .accessibilityHint(Text(verbatim: feedback?.hint ?? ""))
                .onChange(of: feedback?.announcement) { _, message in
                    if voiceOver, field.wrappedValue, let message {
                        AccessibilityNotification.Announcement(message).post()
                    }
                }
            if query.isEmpty {
                if shortcut && !field.wrappedValue {
                    Text("⌘K").font(.caption.weight(.medium)).foregroundStyle(MacInk.hint)
                        .accessibilityHidden(true)
                }
            } else {
                Button {
                    query = ""
                    field.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 17, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(MacInk.hint)
                .accessibilityLabel("Clear search").help("Clear search")
            }
        }
        .padding(.horizontal, 11).frame(height: glass ? 34 : 32)
        .contentShape(shape)
        .background {
            shape.fill(.primary.opacity(0.045)).navigationGlass(17)
                .onTapGesture { field.wrappedValue = true }
        }
        .overlay {
            shape.strokeBorder(field.wrappedValue ? Color(nsColor: .keyboardFocusIndicatorColor) :
                .primary.opacity(contrast == .increased ? 0.55 : glass ? 0.08 : 0.13),
                lineWidth: field.wrappedValue ? 2 : 1).allowsHitTesting(false)
        }
    }
}

struct MacPageBar<Actions: View>: View {
    let title: String
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        HStack(spacing: 10) {
            Text(QLanguage.label(title)).font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            HStack(spacing: 8) { actions() }
        }
        .padding(.horizontal, 22).frame(height: 64)
        .background { MacBarBackground() }
    }
}
