import Foundation
import Testing
@testable import RightClickEntriesCore

struct MenuConfigTests {
    let config = MenuConfig.makeDefault(templates: ["Text File.txt", "Notes.md"],
                                        openWithApps: [AppRef(name: "TextEdit", path: "/System/Applications/TextEdit.app")])

    func titles(_ nodes: [VisibleNode]) -> [String] {
        nodes.map {
            switch $0 {
            case let .entry(_, entry): entry.title
            case let .submenu(title, _, _): "\(title) ▸"
            case .separator: "—"
            }
        }
    }

    @Test func itemsMenuForFilesShowsEverything() {
        let tree = config.visibleTree(for: .items, selection: [URL(filePath: "/a.txt")])
        #expect(titles(tree) == ["Copy Path ▸", "New File ▸", "Make Symlink", "Open in Terminal", "Open in Editor ▸", "—",
                                 "Batch Rename…", "Change Dates…", "Permissions…", "Toggle Flag ▸", "Checksums…",
                                 "Access Control…", "Show Sizes…", "—",
                                 "Compress ▸"])
    }

    @Test func archivesGetNoExpandAndCompressOffers7zOnlyWithSevenZip() {
        // Finder already unpacks archives, so there's no Expand.
        let archives = config.visibleTree(for: .items, selection: [URL(filePath: "/a.zip"), URL(filePath: "/b.tar.gz")])
        #expect(!titles(archives).contains("Expand"))
        func compressTitles(_ config: MenuConfig) -> [String] {
            for case let .submenu("Compress", _, children) in config.visibleTree(for: .items, selection: [URL(filePath: "/a")]) {
                return titles(children)
            }
            return []
        }
        #expect(compressTitles(config) == ["ZIP", "TAR.GZ", "TAR.BZ2", "TAR.XZ", "TAR"])
        #expect(compressTitles(.makeDefault(sevenZip: true)).suffix(2) == ["7z", "7z with Password…"])
    }

    @Test func checksumsNeedFilesOnly() {
        let tree = config.visibleTree(for: .items, selection: [URL(filePath: "/a.txt"), URL(filePath: "/F/", directoryHint: .isDirectory)])
        #expect(!titles(tree).contains("Checksums…"))
    }

    @Test func containerMenuHidesSelectionActionsAndTrailingSeparator() {
        let tree = config.visibleTree(for: .container, selection: [])
        #expect(titles(tree) == ["Copy Path ▸", "New File ▸", "Open in Terminal", "—", "Show Sizes…"])
    }

    @Test func sidebarMenuHasNoNewFile() {
        #expect(titles(config.visibleTree(for: .sidebar, selection: [])) == ["Copy Path ▸", "Open in Terminal", "—", "Show Sizes…"])
    }

    @Test func entryIndicesMatchTheFlattenedList() {
        let entries = config.entries
        func check(_ nodes: [VisibleNode]) {
            for node in nodes {
                switch node {
                case let .entry(index, entry): #expect(entries[index] == entry)
                case let .submenu(_, _, children): check(children)
                case .separator: break
                }
            }
        }
        check(config.visibleTree(for: .items, selection: [URL(filePath: "/a.txt")]))
        check(config.visibleTree(for: .container, selection: []))
    }

    @Test func separatorsAreCollapsed() {
        let entry = MenuEntry("A", action: .checksums)
        let nodes: [MenuNode] = [.separator, .entry(entry), .separator, .separator,
                                 .submenu(title: "Empty", symbolName: nil, children: [.entry(MenuEntry("B", action: .checksums, menus: []))]),
                                 .separator]
        // The placed separator at the top stays, to set the items apart from Finder's own.
        #expect(titles(MenuConfig(nodes: nodes).visibleTree(for: .items, selection: [])) == ["—", "A"])
        #expect(titles(MenuConfig(nodes: nodes).visibleTree(for: .toolbar, selection: [])) == ["A"])
    }

    @Test func onlyAPlacedSeparatorLeadsTheMenu() {
        let a = MenuNode.entry(MenuEntry("A", action: .checksums))
        let b = MenuNode.entry(MenuEntry("B", action: .checksums))
        func tree(_ nodes: [MenuNode]) -> [String] { titles(MenuConfig(nodes: nodes).visibleTree(for: .items, selection: [])) }
        // Rules are set apart from each other, but not from Finder's items above them.
        #expect(tree([.group(name: "1", visibility: .init(), children: [a]),
                      .group(name: "2", visibility: .init(), children: [b])]) == ["A", "—", "B"])
        // A separator placed first in the first rule leads the menu.
        #expect(tree([.group(name: "1", visibility: .init(), children: [.separator, a]),
                      .group(name: "2", visibility: .init(), children: [.separator, b])]) == ["—", "A", "—", "B"])
        // One placed in a rule that doesn't show doesn't.
        #expect(tree([.group(name: "1", visibility: .init(conditions: [.fileExtension(["zzz"])]), children: [.separator, a]),
                      .group(name: "2", visibility: .init(), children: [b])]) == ["B"])
        // A submenu never starts with one.
        #expect(tree([.submenu(title: "S", symbolName: nil, children: [.separator, a])]) == ["S ▸"])
    }

    @Test func savesAndLoads() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ft-config-\(UUID().uuidString)/MenuConfig.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try MenuConfigStore.save(config, to: url)
        #expect(try MenuConfigStore.load(from: url) == config)
    }

    /// Some earlier builds wrote a `commandProtocolVersion` key, since removed.
    @Test func loadsConfigsWithTheRetiredProtocolKey() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ft-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        json["commandProtocolVersion"] = CommandEnvelope.currentProtocolVersion
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        #expect(try MenuConfigStore.load(from: url) == config)
    }

    @Test func rejectsOtherConfigVersions() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ft-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try MenuConfigStore.save(MenuConfig(nodes: [], version: 99), to: url)
        #expect(throws: MenuConfigStore.LoadError.self) { try MenuConfigStore.load(from: url) }
    }
}
