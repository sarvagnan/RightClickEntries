import Foundation
import Testing
@testable import FinderToolsCore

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
        #expect(titles(tree) == ["Copy Path ▸", "New File ▸", "Make Symlink", "Open in Terminal", "Open With ▸", "—",
                                 "Batch Rename…", "Change Dates…", "Permissions…", "Toggle Flag ▸", "Checksums…",
                                 "Access Control…", "Show Sizes…", "—",
                                 "Compress ▸", "Copy To ▸", "Move To ▸", "—", "Delete Permanently…"])
    }

    @Test func expandNeedsArchivesAndCompressOffers7zOnlyWithSevenZip() {
        let archives = config.visibleTree(for: .items, selection: [URL(filePath: "/a.zip"), URL(filePath: "/b.tar.gz")])
        #expect(titles(archives).contains("Expand"))
        #expect(!titles(config.visibleTree(for: .items, selection: [URL(filePath: "/a.zip"), URL(filePath: "/b.txt")])).contains("Expand"))
        func compressTitles(_ config: MenuConfig) -> [String] {
            for case let .submenu("Compress", _, children) in config.visibleTree(for: .items, selection: [URL(filePath: "/a")]) {
                return titles(children)
            }
            return []
        }
        #expect(compressTitles(config) == ["ZIP", "TAR.GZ", "TAR.BZ2", "TAR.XZ", "TAR"])
        #expect(compressTitles(.makeDefault(sevenZip: true)).suffix(2) == ["7z", "7z with Password…"])
    }

    @Test func copyToListsRecentFoldersThenChoose() {
        let config = MenuConfig.makeDefault(recentFolders: ["/Users/me/Backups", "/Volumes/Ext/Inbox"])
        for case let .submenu("Copy To", _, children) in config.visibleTree(for: .items, selection: [URL(filePath: "/a")]) {
            #expect(titles(children) == ["Backups", "Inbox", "—", "Choose Folder…"])
            return
        }
        Issue.record("No Copy To submenu")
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
        #expect(titles(MenuConfig(nodes: nodes).visibleTree(for: .items, selection: [])) == ["A"])
    }

    @Test func savesAndLoads() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ft-config-\(UUID().uuidString)/MenuConfig.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try MenuConfigStore.save(config, to: url)
        #expect(try MenuConfigStore.load(from: url) == config)
    }

    @Test func rejectsOtherConfigVersions() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ft-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try MenuConfigStore.save(MenuConfig(nodes: [], version: 99), to: url)
        #expect(throws: MenuConfigStore.LoadError.self) { try MenuConfigStore.load(from: url) }
    }
}
