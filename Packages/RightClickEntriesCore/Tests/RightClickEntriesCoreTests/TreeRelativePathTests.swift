import Foundation
import Testing
@testable import RightClickEntriesCore

struct TreeRelativePathTests {
    private let links = [
        "file-link": "target",
        "dir-link": "nested",
        "outside-link": "../tree-sibling",
        "dangling-link": "missing",
        "nested/nested-link": "../target",
    ]

    private func makeTree(in f: Fixture) throws -> URL {
        let tree = try f.folder("physical/tree")
        try f.file("physical/tree/target", "target contents")
        try f.file("physical/tree/nested/deep #%.txt", "nested contents")
        try f.file("physical/tree-sibling/secret", "outside contents")
        for (name, target) in links {
            try f.fm.createSymbolicLink(atPath: tree.appending(path: name).path, withDestinationPath: target)
        }
        return tree
    }

    private var expectedPaths: Set<String> {
        Set(links.keys).union(["target", "nested", "nested/deep #%.txt"])
    }

    @Test func scanKeepsLinkNamesUnderBothRootSpellings() throws {
        let f = try Fixture()
        let tree = try makeTree(in: f)
        let alias = f.root.appending(path: "tree-link")
        try f.fm.createSymbolicLink(at: alias, withDestinationURL: tree)

        for root in [tree, alias] {
            let entries = try FolderCompare.scan(root)
            #expect(Set(entries.keys) == expectedPaths)
            #expect(entries.values.filter(\.isDirectory).map(\.path) == ["nested"])
            #expect(entries.allSatisfy { $0.key == $0.value.path })
        }
    }

    @Test func siblingWithSharedPrefixIsOutsideTheTree() throws {
        let f = try Fixture()
        let tree = try FolderCompare.resolvedDirectory(makeTree(in: f))
        let prefix = FolderCompare.relativePrefix(under: tree)
        let sibling = tree.deletingLastPathComponent().appending(path: "tree-sibling/secret")
        #expect(FolderCompare.relativePath(of: sibling, prefix: prefix) == nil)
    }
}
