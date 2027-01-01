import SwiftUI
import AppKit

enum MacLocation: String, CaseIterable {
    case tools = "Tools", favorites = "Favorites", recent = "Recent", library = "Library", settings = "Settings"
    var title: String { QLanguage.label(rawValue) }
    var backLabel: String { String(localized: "Back to \(title)") }
    var symbol: String {
        switch self {
        case .tools: "square.grid.2x2"
        case .favorites: "star"
        case .recent: "clock.arrow.circlepath"
        case .library: "rectangle.stack"
        case .settings: "gearshape"
        }
    }
}

/// Keep the original favorite IDs key so existing favorites survive the upgrade.
struct MacFavoriteSnapshot {
    var ids: Set<String> = []
    var folders: Set<String> = []
    var locations: [String: String] = [:]
}

/// The storage boundary also lets the workspace be exercised without touching user preferences.
struct MacFavoriteStorage {
    var load: () -> MacFavoriteSnapshot
    var save: (MacFavoriteSnapshot) -> Void

    static var standard: Self {
        let defaults = UserDefaults.standard
        return Self(load: {
            MacFavoriteSnapshot(ids: Set(defaults.stringArray(forKey: "favoriteToolIDs") ?? []),
                folders: Set(defaults.stringArray(forKey: "favoriteFolders") ?? []),
                locations: defaults.dictionary(forKey: "favoriteFolderLocations") as? [String: String] ?? [:])
        }, save: { snapshot in
            defaults.set(snapshot.ids.sorted(), forKey: "favoriteToolIDs")
            defaults.set(snapshot.folders.sorted(), forKey: "favoriteFolders")
            defaults.set(snapshot.locations, forKey: "favoriteFolderLocations")
        })
    }
}

@MainActor final class MacWorkspace: ObservableObject {
    enum Route { case back, page(MacLocation), search, tool(MacTool) }
    struct Departure: Identifiable {
        let id: UUID
        let route: Route
        let work: QActiveWork
    }
    @Published var departure: Departure?
    private var activeWork: (id: UUID, kind: QActiveWork)?
    @Published var location = MacLocation.tools
    @Published var selected: MacTool? {
        didSet {
            if oldValue?.id != selected?.id {
                activeWork = nil
                if departure != nil { departure = nil }
            }
        }
    }
    @Published var firstVisible: String?
    @Published var query = "" { didSet { if query != oldValue { firstVisible = nil } } }
    @Published var filter = "all" { didSet { if filter != oldValue { firstVisible = nil } } }
    @Published var favorites: Set<String>
    @Published private(set) var favoriteFolders: Set<String>
    @Published private(set) var favoriteLocations: [String: String]
    @Published private(set) var favoriteFolder: String?
    private let favoriteStorage: MacFavoriteStorage
    @Published var recent: [String] = UserDefaults.standard.stringArray(forKey: "recentToolIDs") ?? []
    @Published var error: String?
    @Published var focusSearch = 0
    // The old color/search tour did not cover permissions. Show the new
    // setup once, including on upgrade. Reopen after a system-requested quit.
    @Published var showingGuide = !UserDefaults.standard.bool(forKey: "completedPermissionSetup")
        || GuidePermission(rawValue: UserDefaults.standard.string(forKey: "setupLastRequest") ?? "") != nil
    private var afterGuide: Route?

    init(favoriteStorage: MacFavoriteStorage = .standard) {
        self.favoriteStorage = favoriteStorage
        let snapshot = favoriteStorage.load()
        favorites = snapshot.ids
        favoriteFolders = snapshot.folders
        favoriteLocations = snapshot.locations.filter { snapshot.ids.contains($0.key) && snapshot.folders.contains($0.value) }
    }
    func leaveGuide(for destination: Route) {
        guard showingGuide else { return }
        afterGuide = destination
        showingGuide = false
    }
    // Dismiss the sheet before presenting a possible stop-work alert.
    func finishGuide() {
        UserDefaults.standard.set(true, forKey: "completedPermissionSetup")
        UserDefaults.standard.removeObject(forKey: "setupLastRequest")
        guard let route = afterGuide else { return }
        afterGuide = nil
        if case .tool(let tool) = route, tool.id == selected?.id { return }
        navigate(route)
    }

    private static var defaultGlass: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "liquidGlass") != nil { return defaults.bool(forKey: "liquidGlass") }
        if #available(macOS 26, *) { return true }
        return false
    }
    @Published var glass = MacWorkspace.defaultGlass {
        didSet { UserDefaults.standard.set(glass, forKey: "liquidGlass") }
    }
    @Published var glassTint = min(1, max(0, UserDefaults.standard.double(forKey: "glassTint"))) {
        didSet { UserDefaults.standard.set(glassTint, forKey: "glassTint") }
    }
    func showsGlass(reduceTransparency: Bool) -> Bool { glass && !reduceTransparency }
    @Published var appearance = UserDefaults.standard.string(forKey: "appearance") ?? "System" {
        didSet { UserDefaults.standard.set(appearance, forKey: "appearance") }
    }
    @Published var compact = UserDefaults.standard.bool(forKey: "compactMode") {
        didSet { UserDefaults.standard.set(compact, forKey: "compactMode") }
    }
    var mini: Bool { compact && selected == nil && [.tools, .favorites, .recent].contains(location) }
    var scheme: ColorScheme? { appearance == "System" ? nil : (appearance == "Light" ? .light : .dark) }
    var visible: [MacTool] {
        guard let catalog = try? MacCatalog.bundled.get() else { return [] }
        let page: [MacTool]
        switch location {
        case .favorites:
            page = catalog.tools.filter { tool in
                favorites.contains(tool.id) && (favoriteFolder == nil || favoriteLocations[tool.id] == favoriteFolder)
            }
        case .recent: page = recent.compactMap(catalog.tool)
        default: page = catalog.tools
        }
        let filtered = filter == "all" ? page : page.filter { $0.category == filter }
        return catalog.search(query, in: filtered)
    }
    func select(_ tool: MacTool) {
        guard !showingGuide, activeWork == nil else { return }
        focusSearch = 0
        if recent.first != tool.id {
            recent = [tool.id] + recent.lazy.filter { $0 != tool.id }.prefix(23)
            UserDefaults.standard.set(recent, forKey: "recentToolIDs")
        }
        selected = tool
    }
    func clearRecent() {
        recent = []
        UserDefaults.standard.removeObject(forKey: "recentToolIDs")
    }
    func toggle(_ tool: MacTool) {
        if favorites.remove(tool.id) == nil {
            favorites.insert(tool.id)
        } else {
            favoriteLocations.removeValue(forKey: tool.id)
        }
        saveFavorites()
    }
    private func saveFavorites() {
        favoriteStorage.save(MacFavoriteSnapshot(ids: favorites, folders: favoriteFolders, locations: favoriteLocations))
    }
    func validFavoriteFolderName(_ draft: String) -> String? {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 32, name.rangeOfCharacter(from: .newlines) == nil,
              !favoriteFolders.contains(name) else { return nil }
        return name
    }
    @discardableResult func createFavoriteFolder(_ draft: String) -> Bool {
        guard let name = validFavoriteFolderName(draft) else { return false }
        favoriteFolders.insert(name)
        selectFavoriteFolder(nil)
        saveFavorites()
        return true
    }
    func selectFavoriteFolder(_ name: String?) {
        let valid = name.flatMap { favoriteFolders.contains($0) ? $0 : nil }
        if favoriteFolder != valid {
            favoriteFolder = valid
            firstVisible = nil
        }
    }
    func removeFavoriteFolder(_ name: String) {
        guard favoriteFolders.remove(name) != nil else { return }
        favoriteLocations = favoriteLocations.filter { $0.value != name }
        if favoriteFolder == name { selectFavoriteFolder(nil) }
        saveFavorites()
    }
    func moveFavorite(_ id: String, to folder: String?) {
        guard favorites.contains(id), folder.map({ favoriteFolders.contains($0) }) ?? true else { return }
        if let folder { favoriteLocations[id] = folder }
        else { favoriteLocations.removeValue(forKey: id) }
        saveFavorites()
    }
    func workChanged(_ work: QActiveWork?, for toolID: String) {
        guard selected?.id == toolID, work != activeWork?.kind else { return }
        activeWork = work.map { (UUID(), $0) }
        // A job that finishes while the prompt is open should show its results.
        if departure != nil { departure = nil }
    }

    func go(_ destination: MacLocation) { navigate(.page(destination)) }
    func back() { navigate(.back) }
    func search() { navigate(.search) }
    func openCapture(replay: Bool) {
        let id = replay ? "clipping" : "capture"
        guard selected?.id != id, let tool = try? MacCatalog.bundled.get().tool(id) else { return }
        navigate(.tool(tool))
    }

    private func navigate(_ route: Route) {
        guard !showingGuide else { return }
        if let activeWork {
            if departure == nil { departure = Departure(id: activeWork.id, route: route, work: activeWork.kind) }
            return
        }
        follow(route)
    }

    func confirm(_ request: Departure) {
        guard activeWork?.id == request.id, request.work != .trashing else { return }
        follow(request.route)
    }

    private func follow(_ route: Route) {
        switch route {
        case .back: selected = nil
        case .page(let page): show(page)
        case .tool(let tool):
            show(.tools)
            select(tool)
        case .search:
            if selected != nil || location != .tools { show(.tools) }
            focusSearch += 1
        }
    }

    private func show(_ destination: MacLocation) {
        focusSearch = 0
        firstVisible = nil
        query = ""
        filter = "all"
        selected = nil
        location = destination
    }
    func showOutput() {
        do {
            try FileManager.default.createDirectory(at: Q.outputDirectory, withIntermediateDirectories: true)
            if !NSWorkspace.shared.open(Q.outputDirectory) { error = String(localized: "Could not open the output folder.") }
        } catch { self.error = error.localizedDescription }
    }
}

struct MacRootView: View {
    @ObservedObject var model: MacWorkspace
    @Environment(\.colorScheme) var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection
    private var glass: Bool { model.showsGlass(reduceTransparency: reduceTransparency) }
    private var floating: Bool {
        if #available(macOS 27, *) { return false }
        return glass
    }
    private var classicTint: Color {
        scheme == .dark ? Color(red: 0.31, green: 0.88, blue: 0.66) : Color(red: 0.0, green: 0.46, blue: 0.33)
    }
    static let mark = Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("ui/mark.png")) }

    var body: some View {
        HStack(spacing: 0) {
            if !model.mini {
                sidebar
                    .frame(width: glass ? 194 : 184)
                    .background {
                        let foundation = scheme == .dark ? Color(white: 0.063) : Color(white: 0.956)
                        let shape = RoundedRectangle(cornerRadius: floating ? 20 : 0, style: .continuous)
                        shape.fill(glass ? Color(nsColor: .windowBackgroundColor).opacity(contrast == .increased ? 0.88 : 0.27) : foundation)
                            .navigationGlass(floating ? 20 : 0)
                            .ignoresSafeArea(.container, edges: floating ? [] : .vertical)
                    }
                    .padding(.leading, floating ? 8 : 0).padding(.vertical, floating ? 8 : 0)
                    .overlay(alignment: .trailing) {
                        if !floating {
                            Rectangle().fill(Color(nsColor: .separatorColor))
                                .frame(width: 0.5).ignoresSafeArea(.container, edges: .vertical)
                        }
                    }
            }
            // The traffic lights live over the sidebar. Only the compact
            // browser needs to leave room for them above its controls.
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea(.container, edges: glass && !model.mini ? .top : [])
                .background {
                    (glass ? Color(nsColor: .windowBackgroundColor).opacity(contrast == .increased ? 1 : 0.87) : MacCanvas.classic(scheme))
                        .ignoresSafeArea()
                }
        }
        .environment(\.quantGlass, glass)
        // Keep the content and the window opaque enough to read at every tint.
        .environment(\.quantGlassTint, glass && contrast != .increased && model.glassTint > 0
            ? Color(nsColor: .controlAccentColor).opacity(0.24 * model.glassTint) : nil)
        .modifier(MacWindowSurface(glass: glass))
        .frame(minWidth: model.mini ? 365 : 865, maxWidth: model.mini ? 480 : .infinity,
               minHeight: model.mini ? 390 : 575, maxHeight: .infinity)
        .alert("QUANT", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .sheet(isPresented: $model.showingGuide, onDismiss: model.finishGuide) {
            QuickGuide(model: model).environment(\.quantGlass, glass)
        }
        .tint(glass ? MacInk.accent : MacInk.plain(classicTint))
        .preferredColorScheme(model.scheme)
    }

    @ViewBuilder var detail: some View {
        if case let .failure(error) = MacCatalog.bundled {
            ContentUnavailableView("Cannot read the catalog", systemImage: "exclamationmark.triangle",
                                   description: Text(error.localizedDescription))
        } else if let tool = model.selected {
            MacToolDetail(tool: tool, favorite: model.favorites.contains(tool.id),
                          returnTo: model.location, back: model.back, toggle: { model.toggle(tool) }).id(tool.id)
                .onPreferenceChange(QActiveWorkKey.self) { model.workChanged($0, for: tool.id) }
                .alert(item: $model.departure) { request in
                    let work = request.work
                    if work == .trashing {
                        // Finder cannot cancel a move once it has started.
                        return Alert(title: Text(work.title), message: Text(work.message), dismissButton: .default(Text("OK")))
                    }
                    return Alert(title: Text(work.title), message: Text(work.message),
                                 primaryButton: .cancel(Text("Stay")),
                                 secondaryButton: .destructive(Text("Stop and Leave")) { model.confirm(request) })
                }
        } else {
            switch model.location {
            case .settings: MacPreferences(model: model)
            case .library: MacLibrary(model: model)
            default: MacBrowser(model: model)
            }
        }
    }

    private func destination(_ item: MacLocation) -> some View {
        MacSideButton(title: item.title, symbol: item.symbol, active: model.location == item,
                      selection: selection, count: item == .favorites && !model.favorites.isEmpty ? model.favorites.count : nil) {
            model.go(item)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: glass ? 3 : 5) {
            HStack(spacing: 9) {
                if let logo = Self.mark {
                    Image(nsImage: logo).renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 24, height: 24).accessibilityHidden(true)
                }
                Text("QUANT").font(.system(size: 19, weight: .heavy))
            }
            .foregroundStyle(Color.primary)
            .padding(.leading, 10).frame(height: 52).padding(.bottom, 8)
            ForEach([MacLocation.tools, .favorites, .recent, .library], id: \.self) { item in
                destination(item)
            }
            MacSideButton(title: String(localized: "Output"), symbol: "folder", active: false, selection: selection, external: true) {
                model.showOutput()
            }
            .help("Open the output folder in Finder")
            Spacer()
            destination(.settings)
            Divider().padding(.horizontal, 8).padding(.vertical, 8)
            HStack(spacing: 7) {
                Image(systemName: "apple.logo").font(.system(size: 12)).accessibilityHidden(true)
                Text(Q.release).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.9)
            }
            .foregroundStyle(MacInk.hint)
            .padding(.leading, 11).padding(.bottom, 9)
            .help("Independent macOS port of \(Q.base)")
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .animation(glass && !reduceMotion ? .snappy(duration: 0.23) : nil, value: model.location)
    }
}

private struct MacSideButton: View {
    let title: String
    let symbol: String
    var active: Bool
    let selection: Namespace.ID
    var count: Int? = nil
    var external: Bool = false
    var action: () -> Void
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.controlActiveState) private var state
    private var selectedTint: Color {
        state == .inactive ? .primary : .accentColor
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: glass ? 11 : 9, style: .continuous)
        let ink = active && !glass ? Color(white: scheme == .dark ? 0.08 : 1) : Color.primary
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 19)
                    .font(.system(size: 15, weight: active ? .semibold : .regular))
                    .foregroundStyle(glass && state != .inactive && contrast != .increased ? MacInk.accent : .plain(ink))
                    .accessibilityHidden(true)
                Text(title).fontWeight(active ? .semibold : .regular).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
                if let count {
                    Text(String(count)).font(.caption.weight(.medium).monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 2).fixedSize()
                        .background(ink.opacity(0.09), in: Capsule())
                }
                if external { Image(systemName: "arrow.up.right").font(.caption).opacity(0.72) }
            }
            .font(.system(size: 14))
            .padding(.horizontal, 9).frame(height: glass ? 35 : 39).contentShape(Rectangle())
            .foregroundStyle(ink)
            .background {
                if active {
                    shape.fill(glass ? selectedTint.opacity(state == .inactive ? 0.11 : 0.18) : Color.primary.opacity(0.96))
                        .overlay {
                            if glass && (contrast == .increased || differentiate) {
                                shape.strokeBorder(Color.primary.opacity(0.65), lineWidth: 1.5)
                            }
                        }
                        .matchedGeometryEffect(id: "selection", in: selection)
                } else if hovered { shape.fill(Color.primary.opacity(0.075)) }
            }
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Use IDs so a favorites change cannot silently open a different tool at
/// the same position. Return with no explicit choice opens the first match.
struct MacSearchCursor {
    private(set) var id: String?

    func choice(in results: [MacTool]) -> MacTool? {
        guard let id else { return results.first }
        return results.first { $0.id == id }
    }

    func feedback(in results: [MacTool]) -> (hint: String, announcement: String?) {
        guard let tool = choice(in: results) else { return (String(localized: "No matching tools"), nil) }
        let hint = String(localized: "Return opens \(tool.title). Use ↑ and ↓ to choose another tool.")
        guard let id, let index = results.firstIndex(where: { $0.id == id }) else { return (hint, nil) }
        return (hint, String(localized: "\(tool.title), \(index + 1) of \(results.count)"))
    }

    mutating func move(_ step: Int, in results: [MacTool]) -> Bool {
        guard !results.isEmpty else { id = nil; return false }
        let current = results.firstIndex { $0.id == id } ?? (step > 0 ? -1 : results.count)
        id = results[min(results.count - 1, max(0, current + step))].id
        return true
    }
}

private struct MacBrowser: View {
    private enum Destination { case top }
    @ObservedObject var model: MacWorkspace
    @FocusState private var searching: Bool
    @State private var cursor = MacSearchCursor()
    @Environment(\.colorScheme) var scheme
    @Environment(\.quantGlass) private var glass
    private let filters = ["all", "online", "media", "images", "other"]
    private var inset: CGFloat { model.mini ? 14 : 24 }

    private var jumpMenu: some View {
        Menu {
            ForEach(MacLocation.allCases, id: \.self) { item in
                Button { model.go(item) } label: { Label(item.title, systemImage: item.symbol) }
            }
            Divider()
            Button { model.showOutput() } label: { Label("Open output folder", systemImage: "folder") }
            if model.location == .recent && !model.recent.isEmpty {
                Button("Clear recent tools") { model.clearRecent() }
            }
        } label: {
            HStack(spacing: 5) {
                Text(model.location.title).font(.system(size: 16, weight: .bold))
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(String(localized: "Navigate from \(model.location.title)"))
    }

    var body: some View {
        let visible = model.visible
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header(visible)
                categories
                if model.location == .favorites {
                    MacFavoriteFolderControls(model: model)
                }
            }
            .padding(.bottom, model.mini ? 6 : 9)
            .padding(.horizontal, inset)
            .background { MacBarBackground() }

            if visible.isEmpty {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVGrid(columns: model.compact ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 288, maximum: 520), spacing: glass ? 12 : 10)],
                                  spacing: model.compact ? 2 : glass ? 12 : 9) {
                            ForEach(visible) { tool in
                                MacToolCard(tool: tool, compact: model.compact, highlighted: cursor.id == tool.id,
                                            favorite: model.favorites.contains(tool.id),
                                            model: model,
                                            open: { model.select(tool) }, toggle: { model.toggle(tool) })
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal, inset).padding(.top, model.mini ? 4 : 9).padding(.bottom, 16)
                        .id(Destination.top)
                    }
                    .scrollPosition(id: $model.firstVisible, anchor: .top)
                    // Keep cards alive across keystrokes. Return to the top
                    // of the padded grid so the first row retains its inset.
                    .id([model.filter, model.location.rawValue, model.favoriteFolder ?? ""])
                    .onChange(of: model.query) { _, _ in
                        reader.scrollTo(Destination.top, anchor: .top)
                    }
                    .onChange(of: cursor.id) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: model.query) { cursor = MacSearchCursor() }
        .onChange(of: model.filter) { cursor = MacSearchCursor() }
        .onChange(of: model.location) { cursor = MacSearchCursor() }
        .onChange(of: model.favoriteFolder) { cursor = MacSearchCursor() }
        .onChange(of: searching) { if !searching { cursor = MacSearchCursor() } }
        .task(id: model.focusSearch) {
            let request = model.focusSearch
            guard request > 0 else { return }
            // From Settings, Library or a tool, the field is still joining
            // the responder chain during onAppear. Wait for the view update.
            await Task.yield()
            guard !Task.isCancelled, model.focusSearch == request else { return }
            searching = true
        }
    }

    private func header(_ visible: [MacTool]) -> some View {
        let count = visible.count
        return HStack(spacing: model.mini ? 7 : 10) {
            if model.mini { jumpMenu }
            else { Text(model.location.title).font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader) }
            Text(String(count))
                .font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(MacInk.hint)
                .monospacedDigit().fixedSize()
                .padding(.horizontal, model.mini ? 0 : 7).padding(.vertical, 3)
                .background(Color.primary.opacity(model.mini ? 0 : 0.065), in: Capsule())
                .accessibilityLabel(count == 1 ? String(localized: "1 tool") : String(localized: "\(count) tools"))
            Spacer(minLength: 0)
            if !model.mini && model.location == .recent && !model.recent.isEmpty {
                Button("Clear") { model.clearRecent() }.buttonStyle(.plain)
                    .help("Clear recent tools")
            }
            MacSearchField(prompt: model.mini ? "Search" : "Search tools", query: $model.query,
                           focus: $searching, shortcut: !model.mini,
                           feedback: cursor.feedback(in: visible),
                           navigate: { cursor.move($0, in: model.visible) }) {
                if let match = cursor.choice(in: model.visible) { model.select(match) }
            }
            .help("Use ↑ and ↓ to choose a tool, then press Return.")
            .frame(width: model.mini ? 137 : 222)
            Button { model.compact.toggle() } label: {
                Image(systemName: model.compact ? "square.grid.2x2" : "list.bullet")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(MacBarButtonStyle()).help(model.compact ? String(localized: "Grid view") : String(localized: "Compact list"))
            .accessibilityLabel(model.compact ? String(localized: "Grid view") : String(localized: "Compact list"))
        }
        .frame(height: model.mini ? 52 : 64)
    }

    @ViewBuilder private var categories: some View {
        if glass {
            Picker("Category", selection: $model.filter) {
                ForEach(filters, id: \.self) { category in
                    Text(QLanguage.label(category.capitalized)).tag(category)
                }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(model.mini ? .regular : .large)
            .accessibilityLabel("Category")
        } else {
            HStack(spacing: 2) {
                ForEach(filters, id: \.self) { category in
                    let selected = model.filter == category
                    Button { model.filter = category } label: {
                        Text(QLanguage.label(category.capitalized))
                            .font(.system(size: model.mini ? 12 : 13.5, weight: .semibold))
                            .foregroundStyle(selected ? Color(white: scheme == .dark ? 0.08 : 1) : Color.primary.opacity(0.72))
                            .frame(maxWidth: .infinity).frame(height: 31)
                            .background(selected ? Color.primary.opacity(0.98) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4).background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
        }
    }
    private var empty: some View {
        let blank = model.query.isEmpty && model.filter == "all"
        return ContentUnavailableView {
            if blank && model.location == .favorites && model.favoriteFolder != nil {
                Label("This folder is empty", systemImage: "folder")
            } else if blank && model.location == .favorites {
                Label("No favorites yet", systemImage: "star")
            } else if blank && model.location == .recent {
                Label("No recent tools", systemImage: "clock")
            } else { Label("No matching tools", systemImage: "magnifyingglass") }
        } description: {
            if blank && model.location == .favorites && model.favoriteFolder != nil {
                Text("Right-click a favorite to move it to this folder.")
            }
            else if blank && model.location == .favorites { Text("Select the star on any tool to keep it here.") }
            else if blank && model.location == .recent { Text("Tools appear here as you use them.") }
            else { Text("Try a different name or category.") }
        } actions: {
            Button("Show all tools") { model.go(.tools) }
        }
    }
}

private struct MacFavoriteFolderControls: View {
    @ObservedObject var model: MacWorkspace
    @State private var creating = false
    @State private var removing = false
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                Button { model.selectFavoriteFolder(nil) } label: {
                    Label("All favorites", systemImage: model.favoriteFolder == nil ? "checkmark" : "folder")
                }
                ForEach(model.favoriteFolders.sorted(), id: \.self) { name in
                    Button { model.selectFavoriteFolder(name) } label: {
                        Label(name, systemImage: model.favoriteFolder == name ? "checkmark" : "folder")
                    }
                }
            } label: {
                Label {
                    Text(model.favoriteFolder ?? String(localized: "All favorites")).lineLimit(1)
                } icon: { Image(systemName: "folder") }
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: model.mini ? 150 : 260, alignment: .leading)
            Spacer(minLength: 0)
            Button {
                draft = ""
                creating = true
            } label: { Label("New folder", systemImage: "plus") }
            if model.favoriteFolder != nil {
                Button { removing = true } label: { Image(systemName: "trash") }
                    .help("Remove folder").accessibilityLabel("Remove folder")
            }
        }
        .controlSize(.small)
        .padding(.top, 6)
        .alert("New folder", isPresented: $creating) {
            TextField("Folder name", text: $draft)
            Button("Create") { model.createFavoriteFolder(draft) }
                .disabled(model.validFavoriteFolderName(draft) == nil)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Folder names can contain up to 32 characters and must be unique.")
        }
        .confirmationDialog("Remove folder?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove folder", role: .destructive) {
                if let folder = model.favoriteFolder { model.removeFavoriteFolder(folder) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Tools stay in favorites.")
        }
    }
}

private struct MacFavoriteFolderMenu: View {
    @ObservedObject var model: MacWorkspace
    let toolID: String

    var body: some View {
        Menu("Favorites folder") {
            Button { model.moveFavorite(toolID, to: nil) } label: {
                Label("No folder", systemImage: model.favoriteLocations[toolID] == nil ? "checkmark" : "folder")
            }
            ForEach(model.favoriteFolders.sorted(), id: \.self) { name in
                Button { model.moveFavorite(toolID, to: name) } label: {
                    Label(name, systemImage: model.favoriteLocations[toolID] == name ? "checkmark" : "folder")
                }
            }
        }
    }
}

struct MacToolIcon: View {
    let tool: MacTool
    var size: CGFloat = 36
    @Environment(\.colorScheme) var scheme
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tint = scheme == .dark ? tool.tint : tool.tint.mix(with: .black, by: contrast == .increased ? 0.55 : 0.37)
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Group {
            if let icon = ToolArtwork.icon(tool.id) {
                Image(nsImage: icon).renderingMode(.template).resizable().scaledToFit()
            } else { Image(systemName: "square.grid.2x2").resizable().scaledToFit() }
        }
        .foregroundStyle(tint).frame(width: size * 0.56, height: size * 0.56)
        .frame(width: size, height: size).background(tint.opacity(glass ? 0.145 : 0.13), in: shape)
        .accessibilityHidden(true)
    }
}

struct MacFavoriteButton: View {
    let tool: MacTool
    let active: Bool
    var toggle: () -> Void
    var inBar = false
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let gold = scheme == .dark ? Color.yellow : Color(red: 0.72, green: 0.43, blue: 0.015)
        let size: CGFloat = inBar ? 34 : 32
        let title = active ? String(localized: "Remove \(tool.title) from Favorites")
                           : String(localized: "Add \(tool.title) to Favorites")
        Button(action: toggle) {
            Image(systemName: active ? "star.fill" : "star")
                .font(.system(size: inBar ? 15 : 14, weight: .medium))
                .foregroundStyle(active ? gold : Color.primary.opacity(hovered || inBar || contrast == .increased ? 1 : 0.52))
                .symbolEffect(.bounce, options: .nonRepeating, value: active && !reduceMotion)
                .frame(width: size, height: size).contentShape(Rectangle())
                .background(Color.primary.opacity(hovered ? 0.075 : 0), in: Circle())
        }
        .buttonStyle(.plain)
        .help(inBar ? title + " (⌘D)" : title).accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .onHover { hovered = $0 }
    }
}

private struct MacToolCard: View {
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tool: MacTool
    let compact: Bool
    let highlighted: Bool
    let favorite: Bool
    @ObservedObject var model: MacWorkspace
    var open: () -> Void
    var toggle: () -> Void
    @State private var hovered = false

    private var surface: Color {
        if highlighted { return Color.accentColor.opacity(0.13) }
        if !glass { return Color.primary.opacity(hovered ? 0.077 : (compact ? 0.013 : 0.034)) }
        if compact { return Color.primary.opacity(hovered ? 0.07 : 0) }
        if scheme == .dark { return .white.opacity(hovered ? 0.115 : 0.065) }
        return .white.opacity(hovered ? 1 : 0.82)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 10 : glass ? 16 : 12, style: .continuous)
        HStack(spacing: 1) {
            Button(action: open) {
                HStack(spacing: compact ? 10 : 12) {
                    MacToolIcon(tool: tool, size: compact ? 28 : glass ? 38 : 36)
                    if compact {
                        Text(tool.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).layoutPriority(1)
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tool.title).font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.9)
                            Text(tool.sub).font(.system(size: 12.5)).foregroundStyle(MacInk.hint).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, compact ? 8 : 13).frame(height: compact ? 43 : glass ? 73 : 67)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(tool.title + " · " + tool.sub)
            .accessibilityLabel(tool.title)
            .accessibilityHint(tool.sub)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
            MacFavoriteButton(tool: tool, active: favorite, toggle: toggle).padding(.trailing, 7)
        }
        .background(surface, in: shape)
        .overlay {
            if highlighted {
                shape.strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                    .allowsHitTesting(false)
            } else if contrast == .increased || !compact {
                shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : hovered ? 0.21 : glass ? 0.06 : 0.115))
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .contextMenu {
            Button(String(localized: "Open \(tool.title)"), action: open)
            Button(favorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"), action: toggle)
            if favorite && !model.favoriteFolders.isEmpty {
                MacFavoriteFolderMenu(model: model, toolID: tool.id)
            }
        }
    }
}
