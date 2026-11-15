import FinderToolsCore
import Observation
import SwiftUI

@MainActor @Observable
final class ACLModel {
    let url: URL
    let isFolder: Bool
    var entries: [ACLEntry] = []
    private(set) var original: [ACLEntry] = []
    let principals: [ACLPrincipal]
    private(set) var error: String?
    var selection: ACLEntry.ID?
    var accessUser: ACLPrincipal?
    private(set) var access: [ACL.Access] = []

    init(url: URL) {
        self.url = url
        isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? url.hasDirectoryPath
        principals = ACL.principals()
        accessUser = ACL.user(named: NSUserName())
        reload()
    }

    var hasChanges: Bool { entries.map(comparable) != original.map(comparable) }

    /// Entries compared without their random ids.
    private func comparable(_ entry: ACLEntry) -> String {
        "\(entry.allow)|\(entry.principal.uuid)|\(entry.permissions.map(\.rawValue).sorted())|\(entry.inheritance.map(\.rawValue).sorted())|\(entry.inherited)"
    }

    func reload() {
        do {
            entries = try ACL.read(url)
            original = entries
            error = nil
        } catch {
            self.error = "\(error)"
        }
        computeAccess()
    }

    func add() {
        guard let me = ACL.user(named: NSUserName()) else { return }
        let entry = ACLEntry(allow: true, principal: me, permissions: ACLPermission.readOnly)
        entries.append(entry)
        selection = entry.id
    }

    func removeSelected() {
        entries.removeAll { $0.id == selection }
        selection = nil
    }

    func move(by offset: Int) {
        guard let index = entries.firstIndex(where: { $0.id == selection }), entries.indices.contains(index + offset) else { return }
        entries.swapAt(index, index + offset)
    }

    func computeAccess() {
        guard let user = accessUser else { access = []; return }
        access = (try? ACL.effectiveAccess(for: user, on: url)) ?? []
    }
}

struct ACLView: View {
    @State var model: ACLModel
    let onApply: (ACLModel) -> Void
    let onClose: () -> Void
    @State private var showingAccess = false

    var body: some View {
        VStack(spacing: 0) {
            // A segmented picker rather than a TabView, which would take over the window title.
            Picker("View", selection: $showingAccess) {
                Text("Entries").tag(false)
                Text("Effective Access").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(10)
            Divider()
            Group {
                if showingAccess { accessTab } else { entriesTab }
            }
            .frame(maxHeight: .infinity)
            Divider()
            HStack {
                if let error = model.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                Spacer()
                Button("Close", role: .cancel) { onClose() }.keyboardShortcut(.cancelAction)
                Button("Apply") { onApply(model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.hasChanges)
                    .accessibilityIdentifier("acl-apply")
            }
            .padding(12)
        }
        .frame(minWidth: 680, minHeight: 520)
    }

    private var entriesTab: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(selection: $model.selection) {
                    ForEach(model.entries) { entry in
                        HStack {
                            Image(systemName: entry.allow ? "checkmark.circle" : "nosign")
                                .foregroundStyle(entry.allow ? .green : .red)
                                .accessibilityLabel(entry.allow ? "Allow" : "Deny")
                            Text(entry.principal.displayName)
                            if entry.inherited { Text("inherited").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Text("\(entry.permissions.count)").foregroundStyle(.secondary).help("Permissions")
                        }
                        .tag(entry.id)
                    }
                }
                .overlay { if model.entries.isEmpty { Text("No ACL entries. POSIX permissions apply.").foregroundStyle(.secondary).padding() } }
                HStack {
                    Button { model.add() } label: { Image(systemName: "plus") }.help("Add Entry").accessibilityLabel("Add entry")
                    Button { model.removeSelected() } label: { Image(systemName: "minus") }
                        .disabled(model.selection == nil).help("Remove Entry").accessibilityLabel("Remove entry")
                    Spacer()
                    Button { model.move(by: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(model.selection == nil).help("Move Up (earlier entries win)").accessibilityLabel("Move up")
                    Button { model.move(by: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(model.selection == nil).help("Move Down").accessibilityLabel("Move down")
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
            .frame(minWidth: 220)

            if let index = model.entries.firstIndex(where: { $0.id == model.selection }) {
                EntryEditor(entry: $model.entries[index], principals: model.principals, isFolder: model.isFolder)
                    .frame(minWidth: 380)
            } else {
                Text("Select an entry to edit it.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var accessTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("User", selection: Binding(get: { model.accessUser }, set: { model.accessUser = $0; model.computeAccess() })) {
                ForEach(model.principals.filter { !$0.isGroup }) { Text($0.name).tag(ACLPrincipal?.some($0)) }
            }
            .frame(maxWidth: 320)
            Text("Based on the saved ACL and POSIX permissions; apply changes first to see their effect.")
                .font(.caption).foregroundStyle(.secondary)
            Table(model.access) {
                TableColumn("Permission") { Text($0.permission.title(forFolder: model.isFolder)) }
                TableColumn("") { access in
                    Image(systemName: access.allowed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(access.allowed ? .green : .red)
                        .accessibilityLabel(access.allowed ? "Allowed" : "Denied")
                }
                .width(30)
                TableColumn("Why") { Text($0.reason).foregroundStyle(.secondary) }
            }
        }
        .padding(12)
    }
}

private struct EntryEditor: View {
    @Binding var entry: ACLEntry
    let principals: [ACLPrincipal]
    let isFolder: Bool

    var body: some View {
        Form {
            Picker("Type", selection: $entry.allow) {
                Text("Allow").tag(true)
                Text("Deny").tag(false)
            }
            .pickerStyle(.segmented)
            Picker("User or group", selection: $entry.principal) {
                ForEach(principals) { Text($0.displayName).tag($0) }
                if !principals.contains(entry.principal) { Text(entry.principal.displayName).tag(entry.principal) }
            }
            Section("Permissions") {
                HStack {
                    Button("Read Only") { entry.permissions = ACLPermission.readOnly }
                    Button("Read & Write") { entry.permissions = ACLPermission.readWrite }
                    Button("All") { entry.permissions = Set(ACLPermission.allCases) }
                    Button("None") { entry.permissions = [] }
                }
                .buttonStyle(.borderless)
                ForEach(ACLPermission.allCases, id: \.self) { permission in
                    Toggle(permission.title(forFolder: isFolder), isOn: Binding(
                        get: { entry.permissions.contains(permission) },
                        set: { if $0 { entry.permissions.insert(permission) } else { entry.permissions.remove(permission) } }))
                }
            }
            if isFolder {
                Section("Inheritance") {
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
