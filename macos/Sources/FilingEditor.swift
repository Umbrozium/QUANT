import SwiftUI

struct QFRuleEditor: View {
    @Binding var book: QFRuleBook
    @Binding var expanded: Bool
    @State private var profileAction: ProfileAction = .add
    @State private var profileName = ""
    @State private var naming = false
    @State private var editing: Edit?
    @State private var confirmation: Confirmation?
    @State private var confirming = false

    private enum ProfileAction {
        case add, rename, duplicate
        var title: LocalizedStringKey {
            switch self {
            case .add: "Add profile"
            case .rename: "Rename profile"
            case .duplicate: "Duplicate profile"
            }
        }
    }
    private struct Edit: Identifiable {
        let rule: QFRule
        let profile: UUID
        let isNew: Bool
        var id: UUID { rule.id }
    }
    private enum Confirmation {
        case profile(UUID), defaults(UUID), rule(UUID, UUID)
        var title: LocalizedStringKey {
            switch self {
            case .profile: "Delete profile?"
            case .defaults: "Restore default rules?"
            case .rule: "Remove rule?"
            }
        }
        var action: LocalizedStringKey {
            switch self {
            case .profile: "Delete profile"
            case .defaults: "Restore defaults"
            case .rule: "Remove rule"
            }
        }
        var message: LocalizedStringKey {
            switch self {
            case .profile: "This removes the profile and all its rules."
            case .defaults: "This replaces the current profile’s rules with the defaults."
            case .rule: "This removes the rule from the current profile."
            }
        }
    }

    var body: some View {
        DisclosureGroup("Sorting rules · \(book.name)", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Profile", selection: $book.selection) {
                        ForEach(book.profiles) { Text(verbatim: $0.name).tag($0.id) }
                    }.pickerStyle(.menu)
                    Menu("Profile actions") {
                        Button("Add profile…") { nameProfile(.add) }
                        Button("Rename profile…") { nameProfile(.rename) }
                        Button("Duplicate profile…") { nameProfile(.duplicate) }
                        Divider()
                        Button("Delete profile…", role: .destructive) { ask(.profile(book.selection)) }
                            .disabled(book.profiles.count <= 1)
                    }.fixedSize()
                }
                Text("Rules run from top to bottom. The first match wins.")
                    .font(.callout).foregroundStyle(MacInk.hint)
                if book.rules.isEmpty {
                    Text("No rules in this profile.").foregroundStyle(MacInk.hint)
                }
                ForEach(Array(book.rules.enumerated()), id: \.element.id) { index, rule in
                    ruleRow(rule, index: index)
                    Divider()
                }
                HStack {
                    Button("Add rule…", systemImage: "plus") {
                        editing = Edit(rule: QFRule(folder: "", extensions: ""), profile: book.selection, isNew: true)
                    }
                    Spacer(minLength: 4)
                    Button("Restore defaults…") { ask(.defaults(book.selection)) }
                }
            }.padding(.top, 8)
        }
        .alert(profileAction.title, isPresented: $naming) {
            TextField("Profile name", text: $profileName)
            Button("Save") { saveProfile() }
                .disabled(!book.canName(trimmedName, renaming: profileAction == .rename))
            Button("Cancel", role: .cancel) {}
        } message: { Text("Use a unique, nonempty name.") }
        .sheet(item: $editing) { edit in
            RuleSheet(rule: edit.rule, isNew: edit.isNew) { value in
                guard book.selection == edit.profile else { return }
                if edit.isNew { book.rules.append(value) }
                else if let i = book.rules.firstIndex(where: { $0.id == value.id }) { book.rules[i] = value }
            }
        }
        .alert(confirmation?.title ?? "Confirm", isPresented: $confirming, presenting: confirmation) { item in
            Button(item.action, role: .destructive) { apply(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in Text(item.message) }
    }

    private func ruleRow(_ rule: QFRule, index: Int) -> some View {
        let number = index + 1
        let enabled = Binding<Bool>(get: { rule.enabled }, set: { value in
            if let i = book.rules.firstIndex(where: { $0.id == rule.id }), !value || Self.valid(rule) {
                book.rules[i].enabled = value
            }
        })
        return HStack(alignment: .top, spacing: 9) {
            Toggle("Enable rule \(number)", isOn: enabled).toggleStyle(.checkbox).labelsHidden()
                .accessibilityLabel("Enable rule \(number)")
                .disabled(!rule.enabled && !Self.valid(rule))
            VStack(alignment: .leading, spacing: 3) {
                if rule.ignore { Text("Skip matching files").font(.headline) }
                else if rule.folder.isEmpty { Text("Untitled rule").font(.headline) }
                else { Text(verbatim: rule.folder).font(.headline) }
                Text(verbatim: Self.summary(rule)).font(.caption).foregroundStyle(MacInk.hint)
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                Button { move(rule.id, by: -1) } label: { Image(systemName: "arrow.up") }
                    .disabled(index == 0).help("Move up").accessibilityLabel("Move rule \(number) up")
                Button { move(rule.id, by: 1) } label: { Image(systemName: "arrow.down") }
                    .disabled(index == book.rules.count - 1).help("Move down").accessibilityLabel("Move rule \(number) down")
                Menu {
                    Button("Edit rule…", systemImage: "pencil") {
                        editing = Edit(rule: rule, profile: book.selection, isNew: false)
                    }
                    Button("Remove rule…", systemImage: "trash", role: .destructive) {
                        ask(.rule(book.selection, rule.id))
                    }
                } label: {
                    Label("Actions for rule \(number)", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Actions for rule \(number)").help("Edit or remove rule")
            }.buttonStyle(.borderless)
        }
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let i = book.rules.firstIndex(where: { $0.id == id }), book.rules.indices.contains(i + offset) else { return }
        var rules = book.rules
        rules.swapAt(i, i + offset)
        book.rules = rules
    }
    private func ask(_ item: Confirmation) { confirmation = item; confirming = true }
    private func apply(_ item: Confirmation) {
        switch item {
        case .profile(let id): if book.selection == id, book.profiles.count > 1 { book.removeCurrent() }
        case .defaults(let id): if book.selection == id { book.rules = QFRule.defaults }
        case .rule(let profile, let id): if book.selection == profile { book.rules.removeAll { $0.id == id } }
        }
    }
    private static func valid(_ rule: QFRule) -> Bool {
        (try? QFRule.Matcher(rule)) != nil
    }
    private static func summary(_ rule: QFRule) -> String {
        var parts = [String]()
        if !rule.extensions.isEmpty { parts.append(String(localized: "Extensions · \(rule.extensions)")) }
        if !rule.contains.isEmpty { parts.append(String(localized: "Name contains · \(rule.contains)")) }
        if !rule.exclude.isEmpty { parts.append(String(localized: "Exclude · \(rule.exclude)")) }
        if rule.minimumMB > 0 { parts.append(String(localized: "At least \(rule.minimumMB) MiB")) }
        if rule.days > 0 { parts.append(String(localized: "Modified at least \(rule.days) days ago")) }
        if !rule.ignore {
            switch rule.group {
            case .none: break
            case .year: parts.append(String(localized: "Group by year"))
            case .month: parts.append(String(localized: "Group by month"))
            case .type: parts.append(String(localized: "Group by file type"))
            }
        }
        return parts.isEmpty ? String(localized: "No conditions") : parts.joined(separator: " · ")
    }

    private var trimmedName: String { profileName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func nameProfile(_ action: ProfileAction) {
        profileAction = action
        profileName = action == .rename ? book.name : action == .duplicate ? String(localized: "Copy of \(book.name)") : ""
        naming = true
    }
    private func saveProfile() {
        guard book.canName(trimmedName, renaming: profileAction == .rename) else { return }
        if profileAction == .rename { book.name = trimmedName }
        else { book.add(trimmedName, copying: profileAction == .duplicate) }
    }

    private struct RuleSheet: View {
        @Environment(\.dismiss) private var dismiss
        @State private var draft: QFRule
        @State private var advanced = false
        let isNew: Bool
        @State private var size: String
        @State private var days: String
        let save: (QFRule) -> Void

        init(rule: QFRule, isNew: Bool = false, save: @escaping (QFRule) -> Void) {
            _draft = State(initialValue: rule)
            self.isNew = isNew
            _size = State(initialValue: String(rule.minimumMB))
            _days = State(initialValue: String(rule.days))
            self.save = save
        }

        private var value: QFRule {
            var rule = draft
            rule.minimumMB = Int(size) ?? -1
            rule.days = Int(days) ?? -1
            return rule
        }

        private var problem: String? {
            do {
                _ = try QFRule.Matcher(value)
                return nil
            } catch { return error.localizedDescription }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Group {
                        if isNew { Text("New rule") } else { Text("Edit rule") }
                    }.font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Toggle("Enable this rule", isOn: $draft.enabled)
                }
                Picker("Rule settings", selection: $advanced) {
                    Text("Files and destination").tag(false)
                    Text("Conditions and grouping").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                Form {
                    if advanced {
                        TextField("Exclude names containing", text: $draft.exclude)
                        Text("Separate names with commas.").foregroundStyle(MacInk.hint)
                        TextField("Minimum size (MiB)", text: $size)
                        TextField("Minimum age in days", text: $days)
                        Text("Age counts full days since the last change. Use 0 for no limit.")
                            .foregroundStyle(MacInk.hint)
                        if !draft.ignore {
                            Picker("Group destination by", selection: $draft.group) {
                                Text("No grouping").tag(QFRule.Group.none)
                                Text("Year").tag(QFRule.Group.year)
                                Text("Month").tag(QFRule.Group.month)
                                Text("File type").tag(QFRule.Group.type)
                            }
                        }
                    } else {
                        Toggle("Skip matching files", isOn: $draft.ignore)
                        if draft.ignore {
                            Text("Matching files stay where they are. Later rules will not run for them.")
                                .foregroundStyle(MacInk.hint)
                        } else {
                            TextField("Destination subfolder", text: $draft.folder)
                            Text("For example, enter Work/Invoices to create two levels.").foregroundStyle(MacInk.hint)
                        }
                        Section("Match files") {
                            TextField("Extensions", text: $draft.extensions)
                            TextField("Name contains", text: $draft.contains)
                            Text("Try pdf jpg or * for all files. Separate names with commas.")
                                .foregroundStyle(MacInk.hint)
                        }
                    }
                }.formStyle(.grouped).textFieldStyle(.roundedBorder)
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(MacInk.hint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Save") { save(value); dismiss() }.keyboardShortcut(.defaultAction)
                        .disabled(problem != nil)
                }
            }.padding(18).frame(width: 500, height: 530)
        }
    }
}
