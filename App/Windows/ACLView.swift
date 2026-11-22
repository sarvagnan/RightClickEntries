import RightClickEntriesCore
import Observation
import SwiftUI

@MainActor @Observable
final class ACLModel {
    let url: URL
    let isFolder: Bool
    var entries: [ACLEntry] = [] {
        didSet { registerUndo(from: oldValue) }
    }
    private(set) var original: [ACLEntry] = []
    /// The users and groups to choose from, loaded after the window opens: reading the
    /// directory takes long enough to delay the window.
    private(set) var principals: [ACLPrincipal] = []
    private(set) var error: String?
    var selection: ACLEntry.ID?
    var accessUser: ACLPrincipal?
    private(set) var access: [ACL.Access] = []

    init(url: URL) {
        self.url = url
        isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? url.hasDirectoryPath
        needsAdmin = (try? FileAttributes.read(url))?.isOwnedByCurrentUser == false
        accessUser = ACL.user(named: NSUserName())
        reload()
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { ACL.principals() }.value
            self?.principals = loaded
        }
    }

    /// True while Apply is running (and asking for an administrator).
    var applying = false
    /// Why the last Apply failed, shown in the window until the next try.
    var failure: String?
    /// The item isn't the person's own, so Apply asks for an administrator.
    let needsAdmin: Bool

    var hasChanges: Bool { entries.map(comparable) != original.map(comparable) }

    /// Entries compared without their random ids.
    private func comparable(_ entry: ACLEntry) -> String {
        "\(entry.allow)|\(entry.principal.uuid)|\(entry.permissions.map(\.rawValue).sorted())|\(entry.inheritance.map(\.rawValue).sorted())|\(entry.inherited)"
    }

    func reload() {
        restoring = true
        defer { restoring = false }
        do {
            entries = try ACL.read(url)
            original = entries
            error = nil
        } catch {
            self.error = "Couldn’t read its access control list: \(error). Check that \(url.lastPathComponent) still exists and that you can read it, then choose Access Control again."
        }
        computeAccess()
    }

    /// Edit ▸ Undo for changes to the entries before Apply.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var restoring = false

    func registerUndo(from old: [ACLEntry]) {
        guard !restoring, let undoManager, old.map(comparable) != entries.map(comparable) else { return }
        undoManager.registerUndo(withTarget: UndoBox.shared) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let current = self.entries
                self.entries = old
                self.registerUndo(from: current)
            }
        }
        undoManager.setActionName("Change Entries")
    }

    func add() {
        guard let me = ACL.user(named: NSUserName()) else { return }
        let entry = ACLEntry(allow: true, principal: me, permissions: ACLPermission.readOnly)
        entries.append(entry)
        selection = entry.id
    }

    /// Removes the entry with `id` (the selected one by default); a right-clicked entry other
    /// than the selected one goes without changing the selection.
    func remove(_ id: ACLEntry.ID? = nil) {
        let target = id ?? selection
        entries.removeAll { $0.id == target }
        if selection == target { selection = nil }
    }

    func removeSelected() { remove() }

    func canMove(_ id: ACLEntry.ID? = nil, by offset: Int) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == (id ?? selection) }) else { return false }
        return entries.indices.contains(index + offset)
    }

    func move(_ id: ACLEntry.ID? = nil, by offset: Int) {
        guard canMove(id, by: offset), let index = entries.firstIndex(where: { $0.id == (id ?? selection) }) else { return }
        entries.swapAt(index, index + offset)
    }

    var selectedEntry: ACLEntry? { entries.first { $0.id == selection } }

    /// The users for Who Can Do What, with the one shown even before the list has loaded,
    /// so its picker never shows blank.
    var users: [ACLPrincipal] {
        let listed = principals.filter { !$0.isGroup }
        guard let accessUser, !listed.contains(accessUser) else { return listed }
        return [accessUser] + listed
    }

    /// Changes the selected entry (the Access menu's routes to the entry editor).
    func editSelected(_ change: (inout ACLEntry) -> Void) {
        guard let index = entries.firstIndex(where: { $0.id == selection }) else { return }
        change(&entries[index])
    }

    /// Gives the selected entry one of the permission presets.
    func setSelectedPermissions(_ permissions: Set<ACLPermission>, of id: ACLEntry.ID? = nil) {
        guard let index = entries.firstIndex(where: { $0.id == (id ?? selection) }) else { return }
        entries[index].permissions = permissions
    }

    func computeAccess() {
        guard let user = accessUser else { access = []; return }
        access = (try? ACL.effectiveAccess(for: user, on: url)) ?? []
    }
}

struct ACLView: View {
    @State var model: ACLModel
    let onApply: (ACLModel) -> Void
    @State private var showingAccess = false
    @Environment(\.undoManager) private var undoManager

    /// Apply asks for an administrator when the item isn't the person's own; the title says so.
    private var applyTitle: String { model.needsAdmin ? "Apply as Administrator…" : "Apply" }

    var body: some View {
        VStack(spacing: 0) {
            // In the window rather than the toolbar: there macOS draws the selected segment
            // grey, with white text below 4.5:1 in Dark, whatever tint it's given. A segmented
            // picker rather than a TabView, which would take over the window title.
            Picker("View", selection: $showingAccess) {
                Text("Entries").tag(false)
                Text("Who Can Do What").tag(true)
            }
            .pickerStyle(.segmented).tint(.accentFill)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            Divider()
            Group {
                // While Apply runs, the entries can't change under it.
                if showingAccess { accessTab } else { entriesTab.disabled(model.applying) }
            }
            .frame(maxHeight: .infinity)
            WindowFooter(command: .accessControl) {
                if let failure = model.failure {
                    FailureNote(failure)
                } else if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.dangerText)
                } else {
                    Text("Earlier entries win. Apply asks for an administrator if the item isn’t yours.")
                }
            } buttons: {
                // Apply is in the toolbar: this window stays open after applying, so its bottom
                // edge may be off-screen. The footer only explains.
                EmptyView()
            }
        }
        .frame(minWidth: 720, minHeight: 520)
        .onAppear { model.undoManager = undoManager }
        .windowMenu("Access", [
            .button("Add Entry", key: "n", modifiers: [.command, .shift], enabled: !model.applying) { model.add() },
            .button("Remove Entry", enabled: model.selection != nil && !model.applying) { model.removeSelected() },
            .button("Move Entry Up", key: .upArrow, modifiers: [.command, .option], enabled: model.canMove(by: -1) && !model.applying) { model.move(by: -1) },
            .button("Move Entry Down", key: .downArrow, modifiers: [.command, .option], enabled: model.canMove(by: 1) && !model.applying) { model.move(by: 1) },
            .menu("Permissions Preset", enabled: model.selection != nil && !model.applying, [
                .button("Read Only") { model.setSelectedPermissions(ACLPermission.readOnly) },
                .button("Read & Write") { model.setSelectedPermissions(ACLPermission.readWrite) },
                .button("All") { model.setSelectedPermissions(Set(ACLPermission.allCases)) },
                .button("None") { model.setSelectedPermissions([]) },
            ]),
            // The entry editor's controls, for the selected entry.
            .toggle("Allow", isOn: model.selectedEntry?.allow == true, enabled: model.selection != nil && !model.applying) {
                model.editSelected { $0.allow = true }
            },
            .toggle("Deny", isOn: model.selectedEntry?.allow == false, enabled: model.selection != nil && !model.applying) {
                model.editSelected { $0.allow = false }
            },
            // The entry editor's User or group picker.
            .menu("User or Group", enabled: model.selection != nil && !model.applying, model.principals.map { principal in
                WindowMenu.Item(id: "principal-\(principal.id)", title: principal.displayName,
                                checked: model.selectedEntry?.principal == principal,
                                action: { model.editSelected { $0.principal = principal } })
            }),
            .menu("Entry Permissions", enabled: model.selection != nil && !model.applying, ACLPermission.allCases.map { permission in
                .toggle(permission.title(forFolder: model.isFolder), isOn: model.selectedEntry?.permissions.contains(permission) == true) {
                    model.editSelected { entry in
                        if entry.permissions.contains(permission) { entry.permissions.remove(permission) } else { entry.permissions.insert(permission) }
                    }
                }
            }),
            .menu("Applies To", enabled: model.isFolder && model.selection != nil && !model.applying, ACLInheritance.allCases.map { flag in
                .toggle(flag.title, isOn: model.selectedEntry?.inheritance.contains(flag) == true) {
                    model.editSelected { entry in
                        if entry.inheritance.contains(flag) { entry.inheritance.remove(flag) } else { entry.inheritance.insert(flag) }
                    }
                }
            }),
            .divider("view"),
            .toggle("Entries", isOn: !showingAccess) { showingAccess = false },
            .toggle("Who Can Do What", isOn: showingAccess) { showingAccess = true },
            // Who Can Do What's User picker.
            .menu("Show Access For", model.users.map { user in
                WindowMenu.Item(id: "access-\(user.id)", title: user.name, checked: model.accessUser == user,
                                action: { showingAccess = true; model.accessUser = user; model.computeAccess() })
            }),
            .divider("apply"),
            .button(applyTitle, key: .return, enabled: model.hasChanges && !model.applying) { onApply(model) },
        ])
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(applyTitle) { onApply(model) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(!model.hasChanges || model.applying)
                    .help("Save the entries to the item")
                    .accessibilityIdentifier("acl-apply")
            }
        }
    }

    private var entriesTab: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                // Above the list, not at the window's bottom edge, which may be off-screen.
                HStack {
                    Button { model.add() } label: { Image(systemName: "plus") }.help("Add an entry").accessibilityLabel("Add entry")
                    Button { model.removeSelected() } label: { Image(systemName: "minus") }
                        .disabled(model.selection == nil).help("Remove this entry").accessibilityLabel("Remove entry")
                    Spacer()
                    Button { model.move(by: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(!model.canMove(by: -1)).help("Move this entry up; earlier entries win").accessibilityLabel("Move up")
                    Button { model.move(by: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(!model.canMove(by: 1)).help("Move this entry down").accessibilityLabel("Move down")
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
                List(selection: $model.selection) {
                    ForEach(model.entries) { entry in
                        HStack(spacing: 8) {
                            // The word carries the meaning; the symbol’s colour only repeats it, so
                            // it reads on a selected row too.
                            Label {
                                Text(entry.allow ? "Allow" : "Deny").font(.caption.weight(.semibold))
                            } icon: {
                                Image(systemName: entry.allow ? "checkmark.circle.fill" : "minus.circle.fill")
                                    .rowStatusColor(entry.allow ? Color.successText : Color.dangerText)
                            }
                            .frame(width: 64, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.principal.displayName)
                                Text(entry.inherited ? "Inherited" : summary(entry))
                                    .font(.callout).rowSecondaryText().lineLimit(1)
                            }
                        }
                        .opacity(entry.inherited ? 0.6 : 1)
                        .padding(.vertical, 2)
                        .tag(entry.id)
                        .contextMenu {
                            // On the right-clicked entry, leaving the selection where it was.
                            Button("Move Entry Up") { model.move(entry.id, by: -1) }
                                .disabled(model.entries.first?.id == entry.id || model.applying)
                            Button("Move Entry Down") { model.move(entry.id, by: 1) }
                                .disabled(model.entries.last?.id == entry.id || model.applying)
                            Menu("Permissions Preset") {
                                Button("Read Only") { model.setSelectedPermissions(ACLPermission.readOnly, of: entry.id) }
                                Button("Read & Write") { model.setSelectedPermissions(ACLPermission.readWrite, of: entry.id) }
                                Button("All") { model.setSelectedPermissions(Set(ACLPermission.allCases), of: entry.id) }
                                Button("None") { model.setSelectedPermissions([], of: entry.id) }
                            }
                            .disabled(model.applying)
                            Divider()
                            Button("Remove Entry") { model.remove(entry.id) }
                                .disabled(model.applying)
                        }
                    }
                }
                .accessibilityLabel("Access entries")
                .overlay {
                    if model.entries.isEmpty {
                        EmptyState("No Entries", systemImage: "person.2",
                                               description: Text("Only the Unix permissions apply. Add an entry to allow or deny someone more."))
                    }
                }
            }
            .frame(width: 260)
            Divider()
            if let index = model.entries.firstIndex(where: { $0.id == model.selection }) {
                EntryEditor(entry: $model.entries[index], principals: model.principals, isFolder: model.isFolder)
                    .frame(maxWidth: .infinity)
            } else {
                EmptyState("No Entry Selected", systemImage: "person.2.badge.key",
                           description: Text("Select an entry to change it, or add one with +."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func summary(_ entry: ACLEntry) -> String {
        let names = ACLPermission.allCases.filter(entry.permissions.contains).map { $0.title(forFolder: model.isFolder) }
        if names.isEmpty { return "Nothing" }
        if names.count == ACLPermission.allCases.count { return "Everything" }
        return names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : "")
    }

    private var accessTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("User", selection: Binding(get: { model.accessUser }, set: { model.accessUser = $0; model.computeAccess() })) {
                    ForEach(model.users) { Text($0.name).tag(ACLPrincipal?.some($0)) }
                }
                .frame(maxWidth: 300)
                Spacer()
            }
            Text("Combines the saved entries, the Unix permissions and the enclosing folder. Apply changes first to see their effect.")
                .font(.callout).foregroundStyle(Color.secondaryText)
            Table(model.access) {
                TableColumn("Permission") { Text($0.permission.title(forFolder: model.isFolder)).font(.content()) }
                TableColumn("Allowed") { access in
                    Image(systemName: access.allowed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(access.allowed ? Color.successText : Color.dangerText)
                        .accessibilityLabel(access.allowed ? "Allowed" : "Denied")
                }
                .width(64)
                TableColumn("Reason") { Text($0.reason).font(.content()).foregroundStyle(Color.secondaryText) }
            }
            .alternatingRowBackgrounds(.disabled)
            .accessibilityLabel("Effective access")
        }
        .padding(16)
    }
}

private struct EntryEditor: View {
    @Binding var entry: ACLEntry
    let principals: [ACLPrincipal]
    let isFolder: Bool

    var body: some View {
        Form {
            Section {
                HStack {
                    Picker("Allow or deny", selection: $entry.allow) {
                        Text("Allow").tag(true)
                        Text("Deny").tag(false)
                    }
                    .pickerStyle(.segmented).tint(.accentFill)
                    .labelsHidden()
                    .fixedSize()
                    Picker("User or group", selection: $entry.principal) {
                        ForEach(principals) { Text($0.displayName).tag($0) }
                        if !principals.contains(entry.principal) { Text(entry.principal.displayName).tag(entry.principal) }
                    }
                    .labelsHidden()
                }
            }
            Section {
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 6) {
                    ForEach(ACLPermission.allCases, id: \.self) { permission in
                        Toggle(permission.title(forFolder: isFolder), isOn: Binding(
                            get: { entry.permissions.contains(permission) },
                            set: { if $0 { entry.permissions.insert(permission) } else { entry.permissions.remove(permission) } }))
                            .toggleStyle(.checkbox)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                HStack {
                    Text("Permissions")
                    Spacer()
                    Menu("Preset") {
                        Button("Read Only") { entry.permissions = ACLPermission.readOnly }
                        Button("Read & Write") { entry.permissions = ACLPermission.readWrite }
                        Button("All") { entry.permissions = Set(ACLPermission.allCases) }
                        Button("None") { entry.permissions = [] }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            if isFolder {
                Section("Applies to") {
                    ForEach(ACLInheritance.allCases, id: \.self) { flag in
                        Toggle(flag.title, isOn: Binding(
                            get: { entry.inheritance.contains(flag) },
                            set: { if $0 { entry.inheritance.insert(flag) } else { entry.inheritance.remove(flag) } }))
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
