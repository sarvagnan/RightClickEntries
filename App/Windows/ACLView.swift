import Observation
import RightClickEntriesCore
import SwiftUI

@MainActor @Observable
final class ACLModel {
    let url: URL
    private(set) var isFolder: Bool
    var entries: [ACLEntry] = [] {
        didSet { registerUndo(from: oldValue) }
    }
    private var original: [ACLEntry] = []
    private(set) var snapshot: ACL.Snapshot?
    /// The users and groups to choose from, loaded after the window opens: reading the
    /// directory takes long enough to delay the window.
    private(set) var principals: [ACLPrincipal] = []
    private(set) var principalsVersion = 0
    @ObservationIgnored private var nonGroupPrincipals: [ACLPrincipal] = []
    private(set) var error: String?
    var selection: ACLEntry.ID? {
        didSet {
            if selection != oldValue { selectionVersion &+= 1 }
        }
    }
    private(set) var accessUser: ACLPrincipal?
    private(set) var access: [ACL.Access] = []
    private(set) var accessError: String?
    private(set) var accessLoading = false
    private var loaded = false
    private var reloading = false
    private var currentUser: ACLPrincipal?
    private var addTask: Task<Void, Never>?
    @ObservationIgnored private var selectionVersion = 0
    @ObservationIgnored private var accessTask: Task<Void, Never>?

    init(url: URL) {
        self.url = url
        isFolder = url.hasDirectoryPath
    }

    /// True while Apply is running (and asking for an administrator).
    var applying = false
    /// Why the last Apply failed, shown in the window until the next try.
    var failure: String?
    private(set) var writeAccess: FileAttributes.SecurityAccess = .ordinary
    private(set) var checkingWriteAccess = false

    var hasChanges: Bool { !Self.entriesEqual(entries, original) }
    var loadingEntries: Bool { !loaded || reloading }
    var editingDisabled: Bool { loadingEntries || applying }
    var canAdd: Bool { !editingDisabled && addTask == nil }
    var canApply: Bool {
        !editingDisabled && !checkingWriteAccess && addTask == nil && snapshot != nil && hasChanges && writeAccess.blockingReason == nil
    }

    /// Structural comparison of entries without their random ids.
    private struct EntryKey: Equatable {
        let allow: Bool
        let principalUUID: String
        let permissions: Set<ACLPermission>
        let inheritance: Set<ACLInheritance>
        let inherited: Bool

        init(_ entry: ACLEntry) {
            allow = entry.allow
            principalUUID = entry.principal.uuid
            permissions = entry.permissions
            inheritance = entry.inheritance
            inherited = entry.inherited
        }
    }

    private static func entriesEqual(_ lhs: [ACLEntry], _ rhs: [ACLEntry]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices where EntryKey(lhs[index]) != EntryKey(rhs[index]) {
            return false
        }
        return true
    }

    func load() async {
        if !loaded {
            await reload()
        } else if accessTask == nil && access.isEmpty && accessError == nil {
            refreshAccess()
        }
    }

    func loadPrincipals() async {
        guard principals.isEmpty, let list = try? await Self.readOffMain({ ACL.principals() }),
              !Task.isCancelled else { return }
        nonGroupPrincipals = list.filter { !$0.isGroup }
        principals = list
        principalsVersion += 1
    }

    func reload() async {
        guard !reloading else { return }
        reloading = true
        clearAccess()
        defer {
            reloading = false
            if !Task.isCancelled { refreshAccess() }
        }
        let url = url
        let initial = !loaded
        let previousEntries = entries
        guard let result = try? await Self.readOffMain({
            let metadata: (isFolder: Bool, user: ACLPrincipal?)? = if initial {
                ((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? url.hasDirectoryPath,
                 ACL.user(named: NSUserName()))
            } else {
                nil
            }
            return (metadata: metadata, acl: Result { try ACL.inspect(url) }, writeAccess: FileAttributes.securityAccess(on: url))
        }), !Task.isCancelled else { return }
        if let metadata = result.metadata {
            isFolder = metadata.isFolder
            currentUser = metadata.user
            if accessUser == nil { accessUser = metadata.user }
        }
        writeAccess = result.writeAccess
        loaded = true
        switch result.acl {
        case let .success((entries, snapshot)):
            guard self.entries == previousEntries else {
                self.snapshot = nil
                error = "The entries changed while Access Control was reloading. Reopen Access Control to review the saved entries."
                return
            }
            restoring = true
            self.entries = entries
            restoring = false
            original = entries
            self.snapshot = snapshot
            error = nil
        case let .failure(error):
            snapshot = nil
            self.error = "Couldn’t read its access control list: \(error). Check that \(url.lastPathComponent) still exists and that you can read it, then choose Access Control again."
        }
    }

    func refreshWriteAccess() async {
        guard !checkingWriteAccess else { return }
        checkingWriteAccess = true
        defer { checkingWriteAccess = false }
        let url = url
        if let access = try? await Self.readOffMain({ FileAttributes.securityAccess(on: url) }), !Task.isCancelled {
            writeAccess = access
        }
    }

    private static func readOffMain<Value: Sendable>(_ read: @escaping @Sendable () -> Value) async throws -> Value {
        try Task.checkCancellation()
        let query = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return read()
        }
        return try await withTaskCancellationHandler {
            try await query.value
        } onCancel: {
            query.cancel()
        }
    }

    /// Edit ▸ Undo for changes to the entries before Apply.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var restoring = false

    func registerUndo(from old: [ACLEntry]) {
        guard !restoring, let undoManager, !Self.entriesEqual(old, entries) else { return }
        undoManager.registerUndo(withTarget: UndoBox.shared) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let current = self.entries
                self.restoring = true
                self.entries = old
                self.restoring = false
                self.registerUndo(from: current)
            }
        }
        undoManager.setActionName("Change Entries")
    }

    func add() {
        guard canAdd else { return }
        if let currentUser {
            appendEntry(for: currentUser, select: true)
            return
        }
        // Retry if the current account couldn’t be resolved when the window opened.
        let previousSelectionVersion = selectionVersion
        addTask = Task { [weak self] in
            let user = try? await Self.readOffMain { ACL.user(named: NSUserName()) }
            guard let self, !Task.isCancelled else { return }
            addTask = nil
            guard let user, !editingDisabled else { return }
            currentUser = user
            appendEntry(for: user, select: selectionVersion == previousSelectionVersion)
        }
    }

    private func appendEntry(for user: ACLPrincipal, select: Bool) {
        let entry = ACLEntry(allow: true, principal: user, permissions: ACLPermission.readOnly)
        entries.append(entry)
        if select { selection = entry.id }
    }

    /// Removes the entry with `id` (the selected one by default); a right-clicked entry other
    /// than the selected one goes without changing the selection.
    func remove(_ id: ACLEntry.ID? = nil) {
        guard !editingDisabled else { return }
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
        guard !editingDisabled, let index = entries.firstIndex(where: { $0.id == (id ?? selection) }),
              entries.indices.contains(index + offset) else { return }
        entries.swapAt(index, index + offset)
    }

    var selectedEntry: ACLEntry? { entries.first { $0.id == selection } }

    /// The users for Who Can Do What, with the one shown even before the list has loaded,
    /// so its picker never shows blank.
    var users: [ACLPrincipal] {
        _ = principalsVersion
        guard let accessUser, !nonGroupPrincipals.contains(accessUser) else { return nonGroupPrincipals }
        return [accessUser] + nonGroupPrincipals
    }

    /// Changes the selected entry (the Access menu's routes to the entry editor).
    func editSelected(_ change: (inout ACLEntry) -> Void) {
        guard !editingDisabled, let index = entries.firstIndex(where: { $0.id == selection }) else { return }
        change(&entries[index])
    }

    /// Gives the selected entry one of the permission presets.
    func setSelectedPermissions(_ permissions: Set<ACLPermission>, of id: ACLEntry.ID? = nil) {
        guard !editingDisabled, let index = entries.firstIndex(where: { $0.id == (id ?? selection) }) else { return }
        entries[index].permissions = permissions
    }

    func selectAccessUser(_ user: ACLPrincipal?) {
        accessUser = user
        refreshAccess()
    }

    private func refreshAccess() {
        clearAccess()
        guard !loadingEntries, let user = accessUser else { return }
        let url = url
        accessLoading = true
        accessTask = Task { [weak self] in
            let result = try? await Self.readOffMain { Result { try ACL.effectiveAccess(for: user, on: url) } }
            // A native lookup can finish after cancellation, including after reselecting this user.
            guard let self, let result, !Task.isCancelled else { return }
            accessTask = nil
            accessLoading = false
            switch result {
            case let .success(rows): access = rows
            case let .failure(error): accessError = "Couldn’t determine effective access: \(error)"
            }
        }
    }

    private func clearAccess() {
        accessTask?.cancel()
        accessTask = nil
        access = []
        accessError = nil
        accessLoading = false
    }

    func cancelPendingQueries() {
        addTask?.cancel()
        addTask = nil
        if accessLoading { clearAccess() }
    }
}

struct ACLView: View {
    @State var model: ACLModel
    let onApply: (ACLModel) -> Void
    @State private var showingAccess = false
    @Environment(\.undoManager) private var undoManager

    private var applyTitle: String {
        model.writeAccess == .administrator && !Edition.isAppStore ? "Apply as Administrator…" : "Apply"
    }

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
                if showingAccess {
                    accessTab
                } else if model.loadingEntries {
                    ProgressView("Loading access entries…")
                } else {
                    // While Apply runs, the entries can't change under it.
                    entriesTab.disabled(model.editingDisabled)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            WindowFooter(command: .accessControl) {
                if let failure = model.failure {
                    FailureNote(failure).lineLimit(nil)
                } else if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.dangerText)
                } else if let reason = model.writeAccess.blockingReason {
                    Label(reason, systemImage: "lock").lineLimit(nil)
                } else if Edition.isAppStore {
                    Text("Earlier entries win. The App Store edition can save changes that macOS allows with your current access.")
                } else {
                    Text("Earlier entries win. Apply can ask for an administrator if macOS refuses the change.")
                }
            } buttons: {
                if model.writeAccess.blockingReason != nil {
                    Button("Check Again") {
                        Task { await model.refreshWriteAccess() }
                    }
                    .disabled(model.checkingWriteAccess || model.applying)
                }
            }
        }
        .frame(minWidth: 720, minHeight: 520)
        .onAppear { model.undoManager = undoManager }
        .task { await model.load() }
        .task { await model.loadPrincipals() }
        .onDisappear { model.cancelPendingQueries() }
        .windowMenu("Access", [
            .button("Add Entry", key: "n", modifiers: [.command, .shift], enabled: model.canAdd) { model.add() },
            .button("Remove Entry", enabled: model.selection != nil && !model.editingDisabled) { model.removeSelected() },
            .button("Move Entry Up", key: .upArrow, modifiers: [.command, .option], enabled: model.canMove(by: -1) && !model.editingDisabled) { model.move(by: -1) },
            .button("Move Entry Down", key: .downArrow, modifiers: [.command, .option], enabled: model.canMove(by: 1) && !model.editingDisabled) { model.move(by: 1) },
            .menu("Permissions Preset", enabled: model.selection != nil && !model.editingDisabled, [
                .button("Read Only") { model.setSelectedPermissions(ACLPermission.readOnly) },
                .button("Read & Write") { model.setSelectedPermissions(ACLPermission.readWrite) },
                .button("All") { model.setSelectedPermissions(Set(ACLPermission.allCases)) },
                .button("None") { model.setSelectedPermissions([]) },
            ]),
            // The entry editor's controls, for the selected entry.
            .toggle("Allow", isOn: model.selectedEntry?.allow == true, enabled: model.selection != nil && !model.editingDisabled) {
                model.editSelected { $0.allow = true }
            },
            .toggle("Deny", isOn: model.selectedEntry?.allow == false, enabled: model.selection != nil && !model.editingDisabled) {
                model.editSelected { $0.allow = false }
            },
            // The entry editor's User or group picker.
            .deferredMenu("User or Group", enabled: model.selection != nil && !model.editingDisabled) {
                let selected = model.selectedEntry?.principal
                return model.principals.map { principal in
                    WindowMenu.Item(id: "principal-\(principal.id)", title: principal.displayName,
                                    checked: selected == principal,
                                    action: { model.editSelected { $0.principal = principal } })
                }
            },
            .deferredMenu("Entry Permissions", enabled: model.selection != nil && !model.editingDisabled) {
                let permissions = model.selectedEntry?.permissions ?? []
                let isFolder = model.isFolder
                return ACLPermission.allCases.map { permission in
                    .toggle(permission.title(forFolder: isFolder), isOn: permissions.contains(permission)) {
                        model.editSelected { entry in
                            if entry.permissions.contains(permission) { entry.permissions.remove(permission) } else { entry.permissions.insert(permission) }
                        }
                    }
                }
            },
            .deferredMenu("Applies To", enabled: model.isFolder && model.selection != nil && !model.editingDisabled) {
                let inheritance = model.selectedEntry?.inheritance ?? []
                return ACLInheritance.allCases.map { flag in
                    .toggle(flag.title, isOn: inheritance.contains(flag)) {
                        model.editSelected { entry in
                            if entry.inheritance.contains(flag) { entry.inheritance.remove(flag) } else { entry.inheritance.insert(flag) }
                        }
                    }
                }
            },
            .divider("view"),
            .toggle("Entries", isOn: !showingAccess) { showingAccess = false },
            .toggle("Who Can Do What", isOn: showingAccess) { showingAccess = true },
            // Who Can Do What's User picker.
            .deferredMenu("Show Access For") {
                let selected = model.accessUser
                return model.users.map { user in
                    WindowMenu.Item(id: "access-\(user.id)", title: user.name, checked: selected == user,
                                    action: { showingAccess = true; model.selectAccessUser(user) })
                }
            },
            .divider("apply"),
            .button(applyTitle, key: .return, enabled: model.canApply) { onApply(model) },
        ])
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(applyTitle) { onApply(model) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(!model.canApply)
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
                        .disabled(!model.canAdd)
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
                EntryEditor(entry: $model.entries[index], principals: model.principals,
                            principalsVersion: model.principalsVersion, isFolder: model.isFolder)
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
                Picker("User", selection: Binding(get: { model.accessUser }, set: { model.selectAccessUser($0) })) {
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
            .overlay {
                if model.loadingEntries || model.accessLoading {
                    ProgressView("Checking effective access…")
                } else if let error = model.accessError {
                    FailureNote(error).padding()
                }
            }
        }
        .padding(16)
    }
}

private struct ACLPrincipalPicker: View, Equatable {
    let principals: [ACLPrincipal]
    let principalsVersion: Int
    let selection: ACLPrincipal
    let onSelect: @MainActor (ACLPrincipal) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.principalsVersion == rhs.principalsVersion && lhs.selection == rhs.selection
    }

    var body: some View {
        Picker("User or group", selection: Binding(get: { selection }, set: { onSelect($0) })) {
            ForEach(principals) { Text($0.displayName).tag($0) }
            if !principals.contains(selection) { Text(selection.displayName).tag(selection) }
        }
        .labelsHidden()
    }
}

private struct EntryEditor: View {
    @Binding var entry: ACLEntry
    let principals: [ACLPrincipal]
    let principalsVersion: Int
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
                    ACLPrincipalPicker(principals: principals, principalsVersion: principalsVersion,
                                       selection: entry.principal, onSelect: { entry.principal = $0 })
                        .equatable()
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
