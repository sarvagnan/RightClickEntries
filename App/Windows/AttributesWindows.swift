import RightClickEntriesCore
import SwiftUI

// MARK: Dates

/// One editable date: whether to change it, and to what.
struct DateField: Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case created, modified, accessed, added
        var id: String { rawValue }

        var title: String {
            switch self {
            case .created: "Created"
            case .modified: "Modified"
            case .accessed: "Last Opened"
            case .added: "Date Added"
            }
        }
    }

    let kind: Kind
    var enabled = false
    var date: Date
    /// The Unix field holds text that isn't a time, so Apply waits until it's fixed.
    var unixInvalid = false
    /// What the items have now: one date, or nil when they differ.
    let current: Date?
    let isMixed: Bool
    var id: String { kind.id }
}

struct DatesView: View {
    let files: [URL]
    /// Kept current, so closing the window with a change set asks first.
    let draft: DraftState
    /// Applies the change; true when it succeeded (the window then closes).
    let onApply: (FileAttributes.DateChange) async -> JobCenter.Outcome
    let onCancel: () -> Void
    @State private var fields: [DateField]
    @State private var applying = false
    /// Why the last Apply failed, shown in the window until the next try.
    @State private var failure: String?

    init(files: [URL], draft: DraftState, onApply: @escaping (FileAttributes.DateChange) async -> JobCenter.Outcome,
         onCancel: @escaping () -> Void) {
        self.files = files
        self.draft = draft
        self.onApply = onApply
        self.onCancel = onCancel
        let infos = files.compactMap { try? FileAttributes.read($0) }
        func field(_ kind: DateField.Kind, _ value: (FileAttributes.Info) -> Date?) -> DateField {
            let values = infos.map(value)
            let first = values.first ?? nil
            let mixed = values.contains { $0 != first }
            return DateField(kind: kind, date: first ?? Date(), current: mixed ? nil : first, isMixed: mixed)
        }
        _fields = State(initialValue: [field(.created, \.created), field(.modified, \.modified),
                                       field(.accessed, \.accessed), field(.added, \.added)])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    ForEach($fields) { $field in
                        DateRow(field: $field)
                    }
                } footer: {
                    Text(files.count == 1 ? "Select a date to change it." : "\(files.count) items. Selected dates are set on all of them.")
                        .foregroundStyle(Color.secondaryText)
                }
            }
            .formStyle(.grouped)
            // The dates can't change while the change they describe is being applied.
            .disabled(applying)
            WindowFooter(command: .dates) {
                if let failure { FailureNote(failure) }
                Button("Set to Now") { commit(.touch()) }
                    .disabled(applying)
                    .help("Set Modified and Last Opened to now, like the touch command in Terminal")
            } buttons: {
                if applying { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                    // Not while the change is being applied: it would keep running unseen.
                    .disabled(applying)
                Button("Apply") { commit(change) }
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(change.isEmpty || applying || hasInvalidField)
                    .accessibilityIdentifier("dates-apply")
            }
        }
        .frame(minWidth: 580, minHeight: 360)
        .onChange(of: applying) { draft.busy = applying }
        .onChange(of: change, initial: true) {
            draft.question = change.isEmpty ? nil : "Discard the date changes for \(files.count == 1 ? files[0].lastPathComponent : "\(files.count) items")?"
        }
        .windowMenu("Dates", lockedWhile: applying, [
            .button("Set to Now", enabled: !applying) { commit(.touch()) },
            // Each row's checkbox: which dates the change sets.
            .menu("Change", fields.map { field in
                .toggle(field.kind.title, isOn: field.enabled) {
                    if let index = fields.firstIndex(where: { $0.kind == field.kind }) { fields[index].enabled.toggle() }
                }
            }),
            // Each row's Now button: ticks that date and sets it to the current time, unapplied.
            .menu("Use Current Time For", fields.map { field in
                .button(field.kind.title) {
                    guard let index = fields.firstIndex(where: { $0.kind == field.kind }) else { return }
                    fields[index].enabled = true
                    fields[index].date = Date()
                }
            }),
            .button("Apply", key: .return, enabled: !change.isEmpty && !applying && !hasInvalidField) { commit(change) },
        ])
    }

    /// Keeps the window and its edits until the change succeeds; a failure or a dismissed
    /// prompt leaves everything as it was, ready to try again.
    private func commit(_ change: FileAttributes.DateChange) {
        guard !applying else { return }
        applying = true
        failure = nil
        Task {
            failure = await onApply(change).failure
            applying = false
        }
    }

    /// A ticked date whose Unix field doesn't hold a time.
    private var hasInvalidField: Bool { fields.contains { $0.enabled && $0.unixInvalid } }

    private var change: FileAttributes.DateChange {
        func value(_ kind: DateField.Kind) -> Date? {
            fields.first { $0.kind == kind && $0.enabled }?.date
        }
        return .init(created: value(.created), modified: value(.modified), accessed: value(.accessed), added: value(.added))
    }
}

private struct DateRow: View {
    @Binding var field: DateField
    /// The Unix field's text, kept apart from the date so a half-typed or mistyped value can
    /// be shown and explained instead of silently dropped.
    @State private var unixText = ""

    private var unixValue: Int? {
        Int(unixText.trimmingCharacters(in: .whitespaces))
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            row
            if field.enabled, unixValue == nil {
                Label("Type whole seconds since 1 January 1970, such as 1700000000.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(Color.dangerText)
            }
        }
        .onAppear { unixText = String(Int(field.date.timeIntervalSince1970)) }
        .onChange(of: field.date) {
            if unixValue != Int(field.date.timeIntervalSince1970) { unixText = String(Int(field.date.timeIntervalSince1970)) }
        }
        .onChange(of: unixText) {
            field.unixInvalid = unixValue == nil
            if let unixValue, unixValue != Int(field.date.timeIntervalSince1970) {
                field.date = Date(timeIntervalSince1970: TimeInterval(unixValue))
            }
        }
    }

    private var row: some View {
        HStack {
            Toggle(field.kind.title, isOn: $field.enabled)
                .toggleStyle(.checkbox)
                .frame(width: 120, alignment: .leading)
            if field.enabled {
                DatePicker(field.kind.title, selection: $field.date, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                Button("Now") { field.date = Date() }
                    .accessibilityLabel("Set \(field.kind.title) to now")
                Spacer()
                // The label sits outside the field, so all ten digits fit.
                Text("Unix").foregroundStyle(Color.secondaryText)
                TextField("Unix time", text: $unixText, prompt: .hint("Unix time"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 104)
                    .accessibilityLabel("\(field.kind.title) as Unix time")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(Color.secondaryText)
                    .accessibilityIdentifier("unix-\(field.kind.rawValue)")
                    .help("The same date as seconds since 1 January 1970")
            } else {
                Text(field.isMixed ? "Mixed" : field.current?.formatted(date: .abbreviated, time: .standard) ?? "—")
                    .foregroundStyle(Color.secondaryText)
                    .accessibilityIdentifier("current-\(field.kind.rawValue)")
            }
            Spacer()
        }
    }

}

// MARK: Permissions

struct PermissionsView: View {
    let files: [URL]
    /// Kept current, so closing the window with a change set asks first.
    let draft: DraftState
    /// The new mode, plus a new owner and group (nil leaves them unchanged).
    /// Applies the change; true when it succeeded (the window then closes).
    let onApply: (FileAttributes.PermissionChange, String?, String?) async -> JobCenter.Outcome
    let onCancel: () -> Void
    @State private var applying = false
    /// Why the last Apply failed, shown in the window until the next try.
    @State private var failure: String?
    private let infos: [FileAttributes.Info]
    private let users: [String]
    private let groups: [String]
    @State private var mode: Int
    @State private var octal: String
    @State private var recursive = false
    @State private var owner: String?
    @State private var group: String?
    @AppStorage("showsSpecialBits") private var showsSpecialBits = false

    init(files: [URL], draft: DraftState, onApply: @escaping (FileAttributes.PermissionChange, String?, String?) async -> JobCenter.Outcome,
         onCancel: @escaping () -> Void) {
        self.files = files
        self.draft = draft
        self.onApply = onApply
        self.onCancel = onCancel
        let infos = files.compactMap { try? FileAttributes.read($0) }
        self.infos = infos
        let principals = ACL.principals()
        users = Array(Set(principals.filter { !$0.isGroup }.map(\.name) + infos.map(\.owner))).sorted()
        groups = Array(Set(principals.filter(\.isGroup).map(\.name) + infos.map(\.group))).sorted()
        let start = infos.first?.permissions ?? 0o644
        _mode = State(initialValue: start)
        _octal = State(initialValue: String(start, radix: 8))
    }

    private var notOwned: [FileAttributes.Info] { infos.filter { !$0.isOwnedByCurrentUser } }
    private var needsAdmin: Bool { !notOwned.isEmpty || owner != nil || group != nil }
    private var currentOwner: String { Set(infos.map(\.owner)).count == 1 ? infos[0].owner : "Mixed" }
    private var currentGroup: String { Set(infos.map(\.group)).count == 1 ? infos[0].group : "Mixed" }
    private var hasFolders: Bool { infos.contains(where: \.isDirectory) }
    private var isMixed: Bool { Set(infos.map(\.permissions)).count > 1 }
    /// The octal field holds something that isn’t a mode; Apply waits until it’s fixed.
    private var octalInvalid: Bool { FileAttributes.parseOctal(octal) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                        GridRow {
                            Text("")
                            Text("")
                            Text("Read").font(.caption).foregroundStyle(Color.secondaryText).gridColumnAlignment(.center)
                            Text("Write").font(.caption).foregroundStyle(Color.secondaryText).gridColumnAlignment(.center)
                            Text("Run").font(.caption).foregroundStyle(Color.secondaryText).gridColumnAlignment(.center)
                        }
                        row("Owner", shift: 6) {
                            Picker("Owner", selection: $owner) {
                                Text(currentOwner).tag(String?.none)
                                ForEach(users.filter { $0 != currentOwner }, id: \.self) { Text($0).tag(String?.some($0)) }
                            }
                            .labelsHidden().fixedSize()
                        }
                        row("Group", shift: 3) {
                            Picker("Group", selection: $group) {
                                Text(currentGroup).tag(String?.none)
                                ForEach(groups.filter { $0 != currentGroup }, id: \.self) { Text($0).tag(String?.some($0)) }
                            }
                            .labelsHidden().fixedSize()
                        }
                        row("Everyone", shift: 0) { Text("everyone else").foregroundStyle(Color.secondaryText) }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    HStack {
                        Text(FileAttributes.symbolic(mode)).font(.body.monospaced()).foregroundStyle(Color.secondaryText)
                            .accessibilityIdentifier("symbolic")
                        if isMixed { Text("Items differ now").font(.callout).foregroundStyle(Color.warningText) }
                        Spacer()
                        Text("Octal").fixedSize()
                        TextField("Octal", text: $octal, prompt: .hint("Octal"))
                            .labelsHidden()
                            .frame(width: 64)
                            .font(.body.monospaced())
                            .multilineTextAlignment(.trailing)
                            .onSubmit { if let value = FileAttributes.parseOctal(octal) { mode = value } }
                            .onChange(of: octal) { if let value = FileAttributes.parseOctal(octal) { mode = value } }
                            .accessibilityLabel("Octal mode")
                            .accessibilityIdentifier("octal")
                    }
                    if octalInvalid {
                        Label("Use three or four digits from 0 to 7, such as 644 or 0755.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.dangerText)
                            .font(.callout)
                    }
                    if hasFolders {
                        Toggle(isOn: $recursive) {
                            Text("Also change items inside")
                            Text("Files inside only get Run permission if they already had it.").foregroundStyle(Color.secondaryText)
                        }
                    }
                    // Stays open or closed between windows and launches.
                    DisclosureGroup("Special bits", isExpanded: $showsSpecialBits) {
                        HStack(spacing: 16) {
                            bit("Set User ID", 0o4000)
                            bit("Set Group ID", 0o2000)
                            bit("Sticky", 0o1000)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            // Locked while the change (and any administrator prompt) is in progress.
            .disabled(applying)
            .onChange(of: mode) {
                let text = String(mode, radix: 8)
                if FileAttributes.parseOctal(octal) != mode { octal = text }
            }
            WindowFooter(command: .permissions) {
                if let failure {
                    FailureNote(failure)
                } else if needsAdmin {
                    Label(notOwned.isEmpty ? "Changing the owner or group asks for an administrator."
                          : "You don’t own \(notOwned.map { $0.url.lastPathComponent }.joined(separator: ", ")), so applying asks for an administrator.",
                          systemImage: "lock")
                } else {
                    Text(files.count == 1 ? "" : "\(files.count) items get the same permissions.")
                }
            } buttons: {
                if applying { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                    // Not while the change is being applied: it would keep running unseen.
                    .disabled(applying)
                Button(needsAdmin ? "Apply as Administrator…" : "Apply") { commit() }
                    .keyboardShortcut(.defaultAction).tint(.accentFill)
                    .disabled(octalInvalid || applying)
                    .accessibilityIdentifier("permissions-apply")
            }
        }
        .frame(minWidth: 520, minHeight: 400)
        .onChange(of: applying) { draft.busy = applying }
        .onChange(of: [mode, recursive ? 1 : 0, owner == nil ? 0 : 1, group == nil ? 0 : 1, octalInvalid ? 1 : 0], initial: true) {
            // An octal value still being fixed counts as a change too.
            let changed = mode != (infos.first?.permissions ?? mode) || recursive || owner != nil || group != nil || octalInvalid
            draft.question = changed ? "Discard the permission changes for \(files.count == 1 ? files[0].lastPathComponent : "\(files.count) items")?" : nil
        }
        .windowMenu("Permissions", lockedWhile: applying, [
            // The grid, the owner and group pickers, the toggle and the special bits, as menus too.
            access("Owner", shift: 6),
            access("Group", shift: 3),
            access("Everyone", shift: 0),
            .menu("Special Bits", [("Set User ID", 0o4000), ("Set Group ID", 0o2000), ("Sticky", 0o1000)].map { title, mask in
                .toggle(title, isOn: mode & mask != 0) { mode ^= mask }
            }),
            .divider("who"),
            .menu("Change Owner To", [.toggle("\(currentOwner) (Unchanged)", isOn: owner == nil) { owner = nil }]
                  + users.filter { $0 != currentOwner }.map { user in .toggle(user, isOn: owner == user) { owner = user } }),
            .menu("Change Group To", [.toggle("\(currentGroup) (Unchanged)", isOn: group == nil) { group = nil }]
                  + groups.filter { $0 != currentGroup }.map { name in .toggle(name, isOn: group == name) { group = name } }),
            .toggle("Also Change Items Inside", isOn: recursive, enabled: hasFolders) { recursive.toggle() },
            .divider("apply"),
            .button(needsAdmin ? "Apply as Administrator…" : "Apply", key: .return, enabled: !octalInvalid && !applying) { commit() },
        ])
    }

    /// Keeps the window and its edits through the administrator prompt and the change; a
    /// dismissed prompt or a failure leaves everything as it was, ready to try again.
    private func commit() {
        guard !applying else { return }
        applying = true
        let change = FileAttributes.PermissionChange(mode: mode, recursive: recursive)
        failure = nil
        Task {
            failure = await onApply(change, owner, group).failure
            applying = false
        }
    }

    private func row<Who: View>(_ title: String, shift: Int, @ViewBuilder who: () -> Who) -> some View {
        GridRow {
            Text(title)
            who()
            ForEach([4, 2, 1], id: \.self) { bit in
                Toggle(isOn: binding(bit << shift)) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .gridColumnAlignment(.center)
                    .accessibilityLabel("\(title) \(bit == 4 ? "read" : bit == 2 ? "write" : "run")")
            }
        }
    }

    /// Read, Write and Run for one row of the grid, as a submenu of the Permissions menu.
    private func access(_ who: String, shift: Int) -> WindowMenu.Item {
        .menu("\(who) Can", [("Read", 4), ("Write", 2), ("Run", 1)].map { title, bit in
            let mask = bit << shift
            return WindowMenu.Item(id: "\(who)-\(title)", title: title, checked: mode & mask != 0, action: { mode ^= mask })
        })
    }

    private func bit(_ title: String, _ mask: Int) -> some View {
        Toggle(title, isOn: binding(mask)).toggleStyle(.checkbox)
    }

    private func binding(_ mask: Int) -> Binding<Bool> {
        Binding(get: { mode & mask != 0 }, set: { mode = $0 ? mode | mask : mode & ~mask })
    }
}
