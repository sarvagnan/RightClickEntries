import AppKit
import Carbon
import RightClickEntriesCore
import SwiftUI

/// Every RightClickEntries command, acting on what's selected in Finder. Finder's own menu bar
/// can't hold an extension's commands, so this is their menu bar route: in the app's menu
/// bar and in the menu bar item. Grouped as in the Command Guide; submenus as in Finder's.
struct FinderSelectionMenu: View {
    let app: AppModel
    /// One level only: each command's submenu items are listed in its place, named with the
    /// command ("Copy Path: POSIX Path"). For the menu bar item, where this menu is already a
    /// submenu.
    var flat = false

    var body: some View {
        let terminal = app.publisher.currentContext().terminal
        let shortcuts = app.hotKeys.keyboardShortcuts(terminal: terminal)
        // Groups as in the Command Guide, set apart by separators. No section headings: macOS
        // draws menu headings too faint to read (about 2:1).
        if flat {
            let groups = app.publisher.flatFinderSelectionGroups()
            ForEach(Array(groups.enumerated()), id: \.offset) { index, items in
                if index > 0 { Divider() }
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    FinderSelectionEntryButton(entry: item.entry, title: item.title, app: app, shortcuts: shortcuts)
                }
            }
        } else {
            let groups = app.publisher.finderSelectionGroups()
            ForEach(Array(groups.enumerated()), id: \.offset) { index, nodes in
                if index > 0 { Divider() }
                ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
                    FinderSelectionNodeView(node: node, app: app, shortcuts: shortcuts)
                }
            }
        }
        // Apps added to Finder's menu with Add ▸ App….
        let apps = app.publisher.customApps()
        if !apps.isEmpty {
            Divider()
            ForEach(apps, id: \.path) { appRef in
                Button("Open in \(appRef.name)") { app.runOnFinderSelection(.openWith(appPath: appRef.path), title: "Open in \(appRef.name)") }
            }
        }
        Divider()
        Button("Command Guide") { app.showGuide() }
    }
}

extension FinderSelectionMenu {
    /// Every entry, in order, with a submenu's entries named after it ("Copy Path: POSIX Path").
    static func flatten(_ nodes: [MenuNode], prefix: String? = nil) -> [(entry: MenuEntry, title: String)] {
        nodes.flatMap { node -> [(entry: MenuEntry, title: String)] in
            switch node {
            case let .entry(entry): [(entry, prefix.map { "\($0): \(entry.title)" } ?? entry.title)]
            case .separator: []
            case let .group(_, _, children): flatten(children, prefix: prefix)
            case let .submenu(title, _, children): flatten(children, prefix: prefix.map { "\($0): \(title)" } ?? title)
            }
        }
    }
}

/// One leaf menu button for a Finder Selection command.
private struct FinderSelectionEntryButton: View {
    let entry: MenuEntry
    let title: String
    let app: AppModel
    let shortcuts: [MenuAction: KeyboardShortcut]

    var body: some View {
        Button { app.runOnFinderSelection(entry.action, title: entry.title) } label: {
            if let symbol = entry.symbolName { Label(title, systemImage: symbol) } else { Text(title) }
        }
        // The global shortcut set for this command in Settings, shown where the command is.
        .keyboardShortcut(shortcuts[entry.action])
    }
}

/// One entry, or a submenu of them, without type-erased `AnyView`.
private struct FinderSelectionNodeView: View {
    let node: MenuNode
    let app: AppModel
    let shortcuts: [MenuAction: KeyboardShortcut]

    var body: some View {
        switch node {
        case let .entry(entry):
            FinderSelectionEntryButton(entry: entry, title: entry.title, app: app, shortcuts: shortcuts)
        case let .submenu(title, symbol, children):
            Menu {
                ForEach(Array(FinderSelectionMenu.flatten(children).enumerated()), id: \.offset) { _, item in
                    FinderSelectionEntryButton(entry: item.entry, title: item.title, app: app, shortcuts: shortcuts)
                }
            } label: {
                if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
            }
        case .separator:
            Divider()
        case let .group(_, _, children):
            ForEach(Array(FinderSelectionMenu.flatten(children).enumerated()), id: \.offset) { _, item in
                FinderSelectionEntryButton(entry: item.entry, title: item.title, app: app, shortcuts: shortcuts)
            }
        }
    }
}

extension AppModel {
    /// Runs a command on Finder's selection (or, with nothing selected, its front window's
    /// folder), as the global keyboard shortcuts do.
    func runOnFinderSelection(_ resolveAction: @autoclosure @escaping @Sendable () -> MenuAction?, title: String) {
        FinderSelection.queue.async {
            guard let action = resolveAction() else { return }
            let result = Result { try FinderSelection.query() }
            DispatchQueue.main.async {
                switch result {
                case let .success(selection):
                    self.router.perform(CommandEnvelope(action: action,
                                                        menuKind: selection.paths.isEmpty ? .container : .items,
                                                        selection: selection.paths, folder: selection.folder))
                case let .failure(error):
                    Notifier.post("\(title): \(error.localizedDescription)")
                }
            }
        }
    }
}

/// Queries Finder's current selection and insertion location directly over Carbon Apple Events
/// on a dedicated serial queue (no subprocess spawn or NSAppleScript overhead).
struct FinderSelection: Codable, Sendable {
    static let workerArgument = "--finder-selection-worker"
    // Keep queries in the order requested and avoid overlapping Automation requests.
    fileprivate static let queue = DispatchQueue(label: "com.sarvagnan.RightClickEntries.finder-selection", qos: .userInitiated)

    // Finder.sdef four-character codes.
    private static let selectionProperty: OSType = 0x7365_6C65      // 'sele'
    private static let insertionLocation: OSType = 0x7069_6E73      // 'pins'
    private static let aliasListType: DescType = 0x616C_7374        // 'alst'

    let paths: [String]
    let folder: String

    private enum Reply: Codable {
        case selection(FinderSelection)
        case failure(String)
    }

    private struct QueryError: LocalizedError {
        var message = "Finder didn’t answer."

        var errorDescription: String? {
            "Couldn’t get Finder’s selection: \(message) Allow RightClickEntries under System Settings ▸ Privacy & Security ▸ Automation."
        }
    }

    /// Queries Finder directly via Carbon `AESendMessage` off the main thread.
    fileprivate static func query() throws -> FinderSelection {
        guard !Edition.isAppStore else { throw QueryError() }
        let paths = try querySelectionPaths()
        let folder = try queryInsertionLocation()
        return FinderSelection(paths: paths, folder: folder)
    }

    /// Kept for compatibility if anything invokes `--finder-selection-worker` directly.
    @MainActor static func writeWorkerReply() -> Int32 {
        guard !Edition.isAppStore else { return EXIT_FAILURE }
        let reply: Reply
        do {
            reply = .selection(try query())
        } catch let error as QueryError {
            reply = .failure(error.message)
        } catch {
            reply = .failure(error.localizedDescription)
        }
        do {
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(reply))
            return EXIT_SUCCESS
        } catch {
            return EXIT_FAILURE
        }
    }

    private static func querySelectionPaths() throws -> [String] {
        for requestedType in [aliasListType, DescType(typeAlias), DescType(typeFileURL)] {
            var result: AEDesc
            do {
                result = try sendGetData(property: selectionProperty, requestedType: requestedType)
            } catch let error as AEStatusError where error.status == OSStatus(errAECoercionFail) {
                continue
            }
            defer { AEDisposeDesc(&result) }
            if let paths = try? extractFilePaths(from: &result) {
                return paths
            }
        }
        throw QueryError()
    }

    private static func queryInsertionLocation() throws -> String {
        var result = try sendGetData(property: insertionLocation, requestedType: DescType(typeAlias))
        defer { AEDisposeDesc(&result) }
        if let path = filePath(from: &result) {
            return path
        }
        // `insertion location` is a Finder specifier property: Finder returns an object specifier
        // (`obj `) for the container, which a follow-up `getd` resolves to `typeAlias` / `pURL`.
        if result.descriptorType == DescType(typeObjectSpecifier) {
            var resolved = try sendGetData(directObject: &result, requestedType: DescType(typeAlias))
            defer { AEDisposeDesc(&resolved) }
            if let path = filePath(from: &resolved) {
                return path
            }
            var urlDesc = try sendGetProperty(0x7055_524C, of: &result) // 'pURL'
            defer { AEDisposeDesc(&urlDesc) }
            if let path = decodeURLText(from: &urlDesc) {
                return path
            }
        }
        throw QueryError()
    }

    private struct AEStatusError: Error {
        let status: OSStatus
    }

    private static func sendGetData(property: OSType, requestedType: DescType) throws -> AEDesc {
        let spec = NSAppleEventDescriptor.record()
        spec.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
        spec.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
        spec.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        spec.setDescriptor(NSAppleEventDescriptor(typeCode: property), forKeyword: AEKeyword(keyAEKeyData))
        guard let objectSpecifier = spec.coerce(toDescriptorType: DescType(typeObjectSpecifier)),
              let rawSpec = objectSpecifier.aeDesc else {
            throw QueryError()
        }
        var copy = AEDesc()
        guard AEDuplicateDesc(rawSpec, &copy) == noErr else { throw QueryError() }
        defer { AEDisposeDesc(&copy) }
        return try sendGetData(directObject: &copy, requestedType: requestedType)
    }

    private static func sendGetProperty(_ property: OSType, of container: UnsafePointer<AEDesc>) throws -> AEDesc {
        var record = AERecord()
        guard AECreateList(nil, 0, true, &record) == noErr else { throw QueryError() }
        defer { AEDisposeDesc(&record) }
        var desired = OSType(cProperty)
        var form = OSType(formPropertyID)
        var prop = property
        guard AEPutParamPtr(&record, AEKeyword(keyAEDesiredClass), DescType(typeType), &desired, MemoryLayout<OSType>.size) == noErr,
              AEPutParamDesc(&record, AEKeyword(keyAEContainer), container) == noErr,
              AEPutParamPtr(&record, AEKeyword(keyAEKeyForm), DescType(typeEnumerated), &form, MemoryLayout<OSType>.size) == noErr,
              AEPutParamPtr(&record, AEKeyword(keyAEKeyData), DescType(typeType), &prop, MemoryLayout<OSType>.size) == noErr else {
            throw QueryError()
        }
        var spec = AEDesc()
        guard AECoerceDesc(&record, DescType(typeObjectSpecifier), &spec) == noErr else { throw QueryError() }
        defer { AEDisposeDesc(&spec) }
        return try sendGetData(directObject: &spec, requestedType: nil)
    }

    private static func sendGetData(directObject: UnsafePointer<AEDesc>, requestedType: DescType?) throws -> AEDesc {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAEGetData),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        guard let eventDesc = event.aeDesc else { throw QueryError() }
        var mutableEvent = AEDesc()
        guard AEDuplicateDesc(eventDesc, &mutableEvent) == noErr else { throw QueryError() }
        defer { AEDisposeDesc(&mutableEvent) }
        guard AEPutParamDesc(&mutableEvent, AEKeyword(keyDirectObject), directObject) == noErr else {
            throw QueryError()
        }
        if let requestedType {
            var typeValue = requestedType
            guard AEPutParamPtr(&mutableEvent, AEKeyword(keyAERequestedType), DescType(typeType), &typeValue, MemoryLayout<DescType>.size) == noErr else {
                throw QueryError()
            }
        }

        var reply = AppleEvent()
        let sendStatus = AESendMessage(&mutableEvent, &reply, AESendMode(kAEWaitReply | kAECanInteract), Int(kAEDefaultTimeout))
        if sendStatus != noErr {
            throw mapError(sendStatus, message: nil)
        }
        defer { AEDisposeDesc(&reply) }

        var errNumDesc = AEDesc()
        if AEGetParamDesc(&reply, AEKeyword(keyErrorNumber), DescType(typeSInt32), &errNumDesc) == noErr {
            defer { AEDisposeDesc(&errNumDesc) }
            var errNum: Int32 = 0
            if AEGetDescData(&errNumDesc, &errNum, MemoryLayout<Int32>.size) == noErr, errNum != noErr {
                if OSStatus(errNum) == OSStatus(errAECoercionFail) {
                    throw AEStatusError(status: OSStatus(errNum))
                }
                throw mapError(OSStatus(errNum), message: replyErrorString(&reply))
            }
        }

        var directReply = AEDesc()
        let paramStatus = AEGetParamDesc(&reply, AEKeyword(keyDirectObject), DescType(typeWildCard), &directReply)
        guard paramStatus == noErr else {
            throw mapError(OSStatus(paramStatus), message: replyErrorString(&reply))
        }
        return directReply
    }

    private static func decodeURLText(from desc: UnsafePointer<AEDesc>) -> String? {
        var utf8 = AEDesc()
        let status: OSErr
        if desc.pointee.descriptorType == DescType(typeUTF8Text) {
            status = AEDuplicateDesc(desc, &utf8)
        } else {
            status = AECoerceDesc(desc, DescType(typeUTF8Text), &utf8)
        }
        guard status == noErr else { return nil }
        defer { AEDisposeDesc(&utf8) }
        let size = AEGetDescDataSize(&utf8)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard AEGetDescData(&utf8, &bytes, size) == noErr else { return nil }
        guard let text = String(bytes: bytes, encoding: .utf8), let url = URL(string: text), url.isFileURL else { return nil }
        return url.path(percentEncoded: false)
    }

    private static func extractFilePaths(from desc: inout AEDesc) throws -> [String] {
        if desc.descriptorType == DescType(typeNull) { return [] }
        if desc.descriptorType == DescType(typeAEList) {
            var count: Int = 0
            guard AECountItems(&desc, &count) == noErr else { throw QueryError() }
            var paths: [String] = []
            paths.reserveCapacity(count)
            for index in 1...max(count, 1) where index <= count {
                var item = AEDesc()
                var keyword: AEKeyword = 0
                guard AEGetNthDesc(&desc, index, DescType(typeWildCard), &keyword, &item) == noErr else {
                    throw QueryError()
                }
                defer { AEDisposeDesc(&item) }
                guard let path = filePath(from: &item) else { throw QueryError() }
                paths.append(path)
            }
            return paths
        }
        guard let single = filePath(from: &desc) else { throw QueryError() }
        return [single]
    }

    private static func filePath(from desc: UnsafePointer<AEDesc>) -> String? {
        if desc.pointee.descriptorType == DescType(typeFileURL) {
            return decodeFileURL(from: desc)
        }
        var coerced = AEDesc()
        guard AECoerceDesc(desc, DescType(typeFileURL), &coerced) == noErr else { return nil }
        defer { AEDisposeDesc(&coerced) }
        return decodeFileURL(from: &coerced)
    }

    private static func decodeFileURL(from desc: UnsafePointer<AEDesc>) -> String? {
        let size = AEGetDescDataSize(desc)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard AEGetDescData(desc, &bytes, size) == noErr else { return nil }
        guard let url = URL(dataRepresentation: Data(bytes), relativeTo: nil) else { return nil }
        return url.path(percentEncoded: false)
    }

    private static func replyErrorString(_ reply: UnsafePointer<AppleEvent>) -> String? {
        var errStrDesc = AEDesc()
        guard AEGetParamDesc(reply, AEKeyword(keyErrorString), DescType(typeUTF8Text), &errStrDesc) == noErr else {
            return nil
        }
        defer { AEDisposeDesc(&errStrDesc) }
        let size = AEGetDescDataSize(&errStrDesc)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard AEGetDescData(&errStrDesc, &bytes, size) == noErr else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func mapError(_ status: OSStatus, message: String?) -> QueryError {
        switch Int(status) {
        case Int(errAEEventNotPermitted):
            QueryError(message: "RightClickEntries isn’t allowed to control Finder.")
        case Int(procNotFound):
            QueryError(message: "Finder isn’t running.")
        case Int(errAETimeout):
            QueryError(message: "Finder didn’t answer in time.")
        default:
            QueryError(message: message.flatMap { $0.isEmpty ? nil : $0 } ?? "Finder didn’t answer.")
        }
    }
}
