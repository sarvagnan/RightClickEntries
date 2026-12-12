import Foundation
import Testing
import UniformTypeIdentifiers
@testable import RightClickEntriesCore

struct LayoutTests {
    let context = MenuContext(templates: ["Text File.txt"], openWithApps: [AppRef(name: "TextEdit", path: "/System/Applications/TextEdit.app")],
                              compareTool: AppRef(name: "FileMerge", path: "/usr/bin/opendiff"))

    func titles(_ nodes: [VisibleNode]) -> [String] {
        nodes.map {
            switch $0 {
            case let .entry(_, entry): entry.title
            case let .submenu(title, _, _): "\(title) ▸"
            case .separator: "—"
            }
        }
    }

    @Test(arguments: [(MenuKind.items, ["/a.txt"]), (.items, ["/a.txt", "/b.txt"]), (.items, ["/F/", "/G/"]),
                      (.container, []), (.sidebar, []), (.toolbar, ["/x.zip"])])
    func standardLayoutMatchesTheDefaultMenu(_ kind: MenuKind, _ paths: [String]) {
        let selection = paths.map { URL(filePath: $0, directoryHint: $0.hasSuffix("/") ? .isDirectory : .notDirectory) }
        let compiled = MenuLayout.standard.compile(context)
        let classic = MenuConfig.makeDefault(templates: context.templates, openWithApps: context.openWithApps,
                                             compareTool: context.compareTool)
        #expect(titles(compiled.visibleTree(for: kind, selection: selection)) == titles(classic.visibleTree(for: kind, selection: selection)))
    }

    @Test func groupsShowOnlyWhenTheyMatchAndTagsStayConsistent() {
        let images = MenuRule(name: "Images", visibility: .init(conditions: [.conformsTo("public.image")]),
                              entries: [LayoutEntry(.app(AppRef(name: "Preview", path: "/System/Applications/Preview.app")))])
        let text = MenuRule(name: "Text", visibility: .init(conditions: [.fileExtension(["txt", "md"])]),
                            entries: [LayoutEntry(.builtIn(.checksums))])
        let everything = MenuRule(name: "Everything", entries: [LayoutEntry(.builtIn(.makeSymlink))])
        let config = MenuLayout(rules: [images, text, everything]).compile(context)
        let jpg = [URL(filePath: "/p.JPG")]
        #expect(titles(config.visibleTree(for: .items, selection: jpg)) == ["Open in Preview", "—", "Make Symlink"])
        #expect(config.matchingGroups(for: .items, selection: jpg) == ["Images", "Everything"])
        let md = [URL(filePath: "/n.md")]
        #expect(titles(config.visibleTree(for: .items, selection: md)) == ["Checksums…", "—", "Make Symlink"])

        // Every visible index must point at the same entry in the flattened list.
        let entries = config.entries
        for selection in [jpg, md] {
            for case let .entry(index, entry) in config.visibleTree(for: .items, selection: selection) {
                #expect(entries[index] == entry)
            }
        }
    }

    @Test func conditions() {
        func check(_ condition: Condition, _ paths: [String], kind: MenuKind = .items) -> Bool {
            condition.matches(kind: kind, selection: paths.map { URL(filePath: $0, directoryHint: $0.hasSuffix("/") ? .isDirectory : .notDirectory) })
        }
        #expect(check(.kind(.folder), ["/F/"]) && !check(.kind(.folder), ["/F/", "/a.txt"]))
        #expect(check(.kind(.app), ["/Applications/Safari.app/"]) && check(.kind(.package), ["/x.bundle/"]))
        #expect(check(.nameContains("REPORT"), ["/q3 report.pdf"]))
        #expect(check(.nameBeginsWith("img_"), ["/IMG_1.jpg"]) && !check(.nameBeginsWith("img_"), ["/a.jpg"]))
        #expect(check(.nameEndsWith("_final.psd"), ["/x_FINAL.psd"]))
        #expect(check(.nameMatches(regex: #"^\d{4}-"#), ["/2024-a.txt"]) && !check(.nameMatches(regex: "("), ["/a"]))
        #expect(check(.fileExtension([".JPG", "png"]), ["/a.jpg", "/b.png"]))
        #expect(check(.conformsTo("public.image"), ["/a.heic", "/b.png"]) && !check(.conformsTo("public.image"), ["/a.txt"]))
        #expect(check(.conformsTo("public.text"), ["/a.swift"]))
        #expect(check(.count(min: 2, max: 3), ["/a", "/b"]) && !check(.count(min: 2, max: 3), ["/a"]))
        #expect(check(.menu([.container, .toolbar]), [], kind: .toolbar) && !check(.menu([.container]), [], kind: .items))
        let any = VisibilityRule(match: .any, conditions: [.fileExtension(["txt"]), .kind(.folder)])
        #expect(any.matches(kind: .items, selection: [URL(filePath: "/F/", directoryHint: .isDirectory)]))
        let all = VisibilityRule(match: .all, conditions: [.fileExtension(["txt"]), .count(min: 2, max: nil)])
        #expect(!all.matches(kind: .items, selection: [URL(filePath: "/a.txt")]))
    }

    @Test func conformsToUsesTheOriginalSpellingOfUnicodeExtensions() throws {
        let composed = try #require(URL(string: "file:///tmp/test.findertoolstype%C3%A9"))
        let decomposed = try #require(URL(string: "file:///tmp/test.findertoolstypee%CC%81"))
        let type = try #require(UTType(filenameExtension: composed.pathExtension))
        let target = try #require(UTType(type.identifier))
        let rule = MenuRule(name: "Custom Type", visibility: .init(conditions: [.conformsTo(target.identifier)]),
                            entries: [LayoutEntry(.builtIn(.makeSymlink))])
        let config = MenuLayout(rules: [rule]).compile(context)

        // The registry can resolve these Swift-equal extensions to different dynamic types.
        for selection in [[composed, decomposed], [decomposed, composed], [composed, composed]] {
            let matches = selection.allSatisfy { UTType(filenameExtension: $0.pathExtension)?.conforms(to: target) == true }
            let tree = config.visibleTree(for: .items, selection: selection)
            #expect(titles(tree) == (matches ? ["Make Symlink"] : []))
            #expect(config.matchingGroups(for: .items, selection: selection) == (matches ? ["Custom Type"] : []))
        }
    }

    @Test func hideIconsSubmenusAndScripts() throws {
        let f = try Fixture()
        let script = try f.file("Scripts/tidy.sh", "true")
        let scripts = [Script(url: script, kind: .shell, manifest: .init(title: "Tidy"))]
        let rule = MenuRule(name: "Mine", entries: [
            LayoutEntry(.builtIn(.makeSymlink), hideIcon: true),
            LayoutEntry(.submenu(title: "More", items: [.builtIn(.checksums), .script(path: script.path(percentEncoded: false))])),
            LayoutEntry(.script(path: "/gone.sh")),  // missing scripts drop out
        ])
        var context = context
        context.scripts = scripts
        let tree = MenuLayout(rules: [rule]).compile(context).visibleTree(for: .items, selection: [URL(filePath: "/a.txt")])
        #expect(titles(tree) == ["Make Symlink", "More ▸"])
        if case let .entry(_, entry) = tree[0] { #expect(entry.symbolName == nil) }
        if case let .submenu(_, _, children) = tree[1] { #expect(titles(children) == ["Checksums…", "Tidy"]) }
    }

    @Test func disabledRulesAreLeftOut() {
        var rule = MenuRule(name: "Off", entries: [LayoutEntry(.builtIn(.makeSymlink))])
        rule.enabled = false
        #expect(MenuLayout(rules: [rule]).compile(context).entries.isEmpty)
    }

    @Test func savesLoadsAndFallsBack() throws {
        let f = try Fixture()
        let url = f.root.appending(path: "MenuLayout.json")
        #expect(MenuLayout.load(from: url) == .standard)
        var layout = MenuLayout.standard
        layout.rules.append(MenuRule(name: "Images", visibility: .init(conditions: [.conformsTo("public.image")]), entries: []))
        try layout.save(to: url)
        #expect(MenuLayout.load(from: url) == layout)
        try Data("{broken".utf8).write(to: url)
        #expect(MenuLayout.load(from: url) == .standard)
    }

    @Test func savedLayoutsDropRetiredCommands() throws {
        let f = try Fixture()
        let url = f.root.appending(path: "MenuLayout.json")
        let json = """
            {"version": 1, "rules": [{"id": "6F1C2D3E-0000-4000-8000-000000000001", "name": "Mine", "enabled": false,
              "visibility": {"match": "all", "conditions": []},
              "entries": [
                {"id": "6F1C2D3E-0000-4000-8000-000000000002", "hideIcon": false, "item": {"builtIn": {"_0": "copyPath"}}},
                {"id": "6F1C2D3E-0000-4000-8000-000000000003", "hideIcon": false, "item": {"separator": {}}},
                {"id": "6F1C2D3E-0000-4000-8000-000000000004", "hideIcon": false, "item": {"builtIn": {"_0": "deletePermanently"}}},
                {"id": "6F1C2D3E-0000-4000-8000-000000000006", "hideIcon": false, "item": {"builtIn": {"_0": "expand"}}},
                {"id": "6F1C2D3E-0000-4000-8000-000000000007", "hideIcon": false, "item": {"builtIn": {"_0": "copyTo"}}},
                {"id": "6F1C2D3E-0000-4000-8000-000000000005", "hideIcon": false, "item": {"submenu": {"title": "More",
                  "items": [{"builtIn": {"_0": "deletePermanently"}}, {"builtIn": {"_0": "rename"}}, {"builtIn": {"_0": "moveTo"}}]}}}
              ]}]}
            """
        try Data(json.utf8).write(to: url)
        let layout = MenuLayout.load(from: url)
        #expect(layout != .standard, "A retired command shouldn’t throw away the whole layout")
        #expect(layout.rules.map(\.name) == ["Mine"] && layout.rules[0].enabled == false)
        #expect(layout.rules[0].entries.map(\.item) == [.builtIn(.copyPath), .separator,
                                                        .submenu(title: "More", items: [.builtIn(.rename)])])
    }

    @Test func extensionsAreURLPathExtensions() {
        // URL.pathExtension: none when the text after the last dot has a space, or for a dotfile.
        let listed = ["2 final", "gz", "jpg", "hidden"]
        for name in ["Version 1.2 final", "a.txt", "Archive.tar.gz", ".hidden", "Photo.JPG", "notes."] {
            let url = URL(filePath: "/tmp/\(name)")
            let expected = listed.contains(url.pathExtension.lowercased())
            #expect(Condition.fileExtension(listed).matches(kind: .items, selection: [url]) == expected, "\(name)")
            let entry = MenuEntry("Script", action: .makeSymlink, extensions: listed)
            #expect(entry.isVisible(in: .items, selection: [url]) == expected, "\(name)")
        }
        #expect(!Condition.fileExtension(listed).matches(kind: .items, selection: [URL(filePath: "/tmp/Version 1.2 final")]))
    }

    /// Swift String equality treats “é” and “e” + U+0301 as equal, but ICU doesn’t, so each
    /// spelling of a pattern needs its own compiled regex.
    @Test func regexCacheKeepsCanonicallyEquivalentPatternsApart() throws {
        let composed = "^\u{E9}t\u{E9} cache$"
        let decomposed = "^e\u{301}te\u{301} cache$"
        #expect(composed == decomposed)
        let url = try #require(URL(string: "file:///tmp/%C3%A9t%C3%A9%20cache"))
        func icu(_ pattern: String) throws -> Bool {
            let name = url.lastPathComponent
            let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            return regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        }
        #expect(try icu(composed) != icu(decomposed))
        for pattern in [composed, decomposed, composed] {
            #expect(try Condition.nameMatches(regex: pattern).matches(kind: .items, selection: [url]) == icu(pattern))
        }
    }
}

struct EditorScenarioTests {
    /// The Finder check’s edit: Everything off, a .txt rule with Batch Rename.
    @Test func txtRuleAloneShowsBatchRename() throws {
        var layout = MenuLayout.standard
        layout.rules[0].enabled = false
        layout.rules.append(MenuRule(name: "New Rule", visibility: .init(conditions: [.fileExtension(["txt"])]),
                                     entries: [LayoutEntry(.builtIn(.rename))]))
        let config = layout.compile(MenuContext())
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(MenuConfig.self, from: data)
        let tree = decoded.visibleTree(for: .items, selection: [URL(filePath: "/Users/Shared/RightClickEntriesFixtures/abc.txt")])
        #expect(tree.count == 1)
        if case let .entry(index, entry)? = tree.first {
            #expect(entry.title == "Batch Rename…")
            #expect(decoded.entries[index] == entry)
        }
    }
}
