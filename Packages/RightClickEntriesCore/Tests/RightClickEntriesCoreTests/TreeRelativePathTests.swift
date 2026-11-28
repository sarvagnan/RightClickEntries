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

    @Test func verifiedMovePreservesLinkNamesThroughSymlinkedAncestor() throws {
        let f = try Fixture()
        let tree = try makeTree(in: f)
        let alias = f.root.appending(path: "physical-link")
        try f.fm.createSymbolicLink(at: alias, withDestinationURL: tree.deletingLastPathComponent())
        let source = alias.appending(path: "tree")
        let destination = try f.folder("destination")
        var plan = try Transfer.plan([source], into: destination, mode: .move)
        plan.verify = true

        let result = try Transfer.apply(plan, fileManager: f.fm, sameVolume: { _, _ in false })
        guard case let .transferMove(move, true, _) = try #require(result.entry.steps.first) else {
            Issue.record("Expected a completed copy-and-remove move")
            return
        }
        #expect(Set(move.sourceTree.keys) == expectedPaths.union([""]))
        #expect(Set(move.copyTree.keys) == expectedPaths.union([""]))
        #expect(!f.exists("physical/tree"))
        #expect(f.read("physical/tree-sibling/secret") == "outside contents")
        #expect(f.read("destination/tree/nested/deep #%.txt") == "nested contents")
        let copied = destination.appending(path: "tree")
        for (name, target) in links {
            #expect(try f.fm.destinationOfSymbolicLink(atPath: copied.appending(path: name).path) == target)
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
