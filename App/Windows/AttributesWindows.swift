import FinderToolsCore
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
    /// What the items have now: one date, or nil when they differ.
    let current: Date?
    let isMixed: Bool
    var id: String { kind.id }
}

struct DatesView: View {
    let files: [URL]
    let onApply: (FileAttributes.DateChange) -> Void
    let onCancel: () -> Void
    @State private var fields: [DateField]

    init(files: [URL], onApply: @escaping (FileAttributes.DateChange) -> Void, onCancel: @escaping () -> Void) {
        self.files = files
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
                    Text(files.count == 1 ? files[0].lastPathComponent : "\(files.count) items. Checked dates are set on all of them.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Touch") { onApply(.touch()) }
                    .help("Set Modified and Last Opened to now")
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") { onApply(change) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(change.isEmpty)
                    .accessibilityIdentifier("dates-apply")
            }
            .padding(12)
        }
        .frame(minWidth: 560, minHeight: 360)
    }

    private var change: FileAttributes.DateChange {
        func value(_ kind: DateField.Kind) -> Date? {
            fields.first { $0.kind == kind && $0.enabled }?.date
        }
        return .init(created: value(.created), modified: value(.modified), accessed: value(.accessed), added: value(.added))
    }
}

private struct DateRow: View {
    @Binding var field: DateField

    var body: some View {
        HStack {
            Toggle(field.kind.title, isOn: $field.enabled)
                .toggleStyle(.checkbox)
                .frame(width: 120, alignment: .leading)
            if field.enabled {
                DatePicker(field.kind.title, selection: $field.date, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                TextField("Unix time", value: unixSeconds, format: .number.grouping(.never))
                    .frame(width: 110)
                    .accessibilityIdentifier("unix-\(field.kind.rawValue)")
                    .help("Seconds since 1 Jan 1970")
                Button("Now") { field.date = Date() }
            } else {
                Text(field.isMixed ? "Mixed" : field.current?.formatted(date: .abbreviated, time: .standard) ?? "—")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("current-\(field.kind.rawValue)")
            }
            Spacer()
        }
    }

    private var unixSeconds: Binding<Int> {
        Binding(get: { Int(field.date.timeIntervalSince1970) },
                set: { field.date = Date(timeIntervalSince1970: TimeInterval($0)) })
    }
}

// MARK: Permissions

struct PermissionsView: View {
    let files: [URL]
    /// The new mode, plus a new owner and group (nil leaves them unchanged).
    let onApply: (FileAttributes.PermissionChange, String?, String?) -> Void
    let onCancel: () -> Void
    private let infos: [FileAttributes.Info]
    private let users: [String]
    private let groups: [String]
    @State private var mode: Int
    @State private var octal: String
    @State private var recursive = false
    @State private var owner: String?
    @State private var group: String?

    init(files: [URL], onApply: @escaping (FileAttributes.PermissionChange, String?, String?) -> Void, onCancel: @escaping () -> Void) {
        self.files = files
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                        GridRow {
                            Text("")
                            Text("Read").font(.caption).foregroundStyle(.secondary)
                            Text("Write").font(.caption).foregroundStyle(.secondary)
                            Text("Execute").font(.caption).foregroundStyle(.secondary)
                        }
                        row("Owner", shift: 6, who: infos.count == 1 ? infos[0].owner : nil)
                        row("Group", shift: 3, who: infos.count == 1 ? infos[0].group : nil)
                        row("Everyone", shift: 0, who: nil)
                    }
                    Picker("Owner", selection: $owner) {
                        Text("\(currentOwner) (unchanged)").tag(String?.none)
                        ForEach(users.filter { $0 != currentOwner }, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                    Picker("Group", selection: $group) {
                        Text("\(currentGroup) (unchanged)").tag(String?.none)
                        ForEach(groups.filter { $0 != currentGroup }, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                    HStack(spacing: 16) {
                        bit("Set User ID", 0o4000)
                        bit("Set Group ID", 0o2000)
                        bit("Sticky", 0o1000)
                    }
                    HStack {
                        TextField("Octal", text: $octal)
                            .frame(width: 70)
                            .font(.body.monospaced())
                            .onSubmit { if let value = FileAttributes.parseOctal(octal) { mode = value } }
                            .onChange(of: octal) { if let value = FileAttributes.parseOctal(octal) { mode = value } }
                            .accessibilityLabel("Octal mode")
                            .accessibilityIdentifier("octal")
                        Text(FileAttributes.symbolic(mode)).font(.body.monospaced()).foregroundStyle(.secondary)
                            .accessibilityIdentifier("symbolic")
                        if isMixed { Text("Items have different permissions now.").foregroundStyle(.orange) }
                    }
                    if hasFolders {
                        Toggle("Apply to enclosed items", isOn: $recursive)
                        if recursive {
                            Text("Files inside only get execute permission if they already had it.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    if needsAdmin {
                        Label(notOwned.isEmpty ? "Changing the owner or group asks for an administrator password."
                              : "You don't own \(notOwned.map { $0.url.lastPathComponent }.joined(separator: ", ")), so applying asks for an administrator password.",
                              systemImage: "lock")
                            .foregroundStyle(.orange)
                    } else {
                        Text(files.count == 1 ? files[0].lastPathComponent : "\(files.count) items get the same permissions.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: mode) {
                let text = String(mode, radix: 8)
                if FileAttributes.parseOctal(octal) != mode { octal = text }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(needsAdmin ? "Apply as Administrator…" : "Apply") { onApply(.init(mode: mode, recursive: recursive), owner, group) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("permissions-apply")
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 380)
    }

    private func row(_ title: String, shift: Int, who: String?) -> some View {
        GridRow {
            Text(who.map { "\(title) (\($0))" } ?? title)
            ForEach([4, 2, 1], id: \.self) { bit in
                Toggle(isOn: binding(bit << shift)) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .accessibilityLabel("\(title) \(bit == 4 ? "read" : bit == 2 ? "write" : "execute")")
            }
        }
    }

    private func bit(_ title: String, _ mask: Int) -> some View {
        Toggle(title, isOn: binding(mask)).toggleStyle(.checkbox)
    }

    private func binding(_ mask: Int) -> Binding<Bool> {
        Binding(get: { mode & mask != 0 }, set: { mode = $0 ? mode | mask : mode & ~mask })
    }
}
