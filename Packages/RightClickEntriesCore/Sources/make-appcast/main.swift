import Appcast
import Foundation

// Writes a one-item Sparkle appcast for a release (scripts/release.sh):
//
//   make-appcast --short-version 1.2.0 --version 7 --minimum-system-version 27.0 \
//       --url https://github.com/…/RightClickEntries-1.2.0.dmg --length 12345 \
//       --ed-signature <sign_update -p output> [--notes notes.md] [--title RightClickEntries] \
//       [--link <feed URL>] [--allow-loopback-http] --output appcast.xml
//
// --allow-loopback-http is for the VM's update test, which serves the disk image from 127.0.0.1.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("make-appcast: \(message)\n".utf8))
    exit(1)
}

func run(_ arguments: [String]) {
    var options: [String: String] = [:]
    var flags: Set<String> = []
    var arguments = arguments[...]
    while let argument = arguments.popFirst() {
        guard argument.hasPrefix("--") else { fail("unexpected argument \(argument)") }
        let name = String(argument.dropFirst(2))
        if name == "allow-loopback-http" {
            flags.insert(name)
            continue
        }
        guard let value = arguments.popFirst() else { fail("\(argument) needs a value") }
        options[name] = value
    }

    func required(_ name: String) -> String {
        guard let value = options[name], !value.isEmpty else { fail("--\(name) is required") }
        return value
    }

    guard let url = URL(string: required("url")) else { fail("--url isn't a URL") }
    guard let length = Int64(required("length")) else { fail("--length isn't a number") }
    guard let link = URL(string: options["link"] ?? "https://github.com/sarvagnan/RightClickEntries/releases") else { fail("--link isn't a URL") }
    var notes: AppcastItem.Notes?
    if let path = options["notes"] {
        let file = URL(filePath: path)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { fail("can't read the notes file \(path)") }
        notes = AppcastItem.Notes(text: text, format: AppcastItem.NotesFormat(pathExtension: file.pathExtension))
    }
    let item = AppcastItem(shortVersion: required("short-version"), version: required("version"),
                           minimumSystemVersion: required("minimum-system-version"), enclosureURL: url, length: length,
                           edSignature: required("ed-signature"), publishedAt: Date(), notes: notes)
    do {
        let xml = try Appcast.xml(title: options["title"] ?? "RightClickEntries", link: link, item: item,
                                  allowingLoopbackHTTP: flags.contains("allow-loopback-http"))
        try Data(xml.utf8).write(to: URL(filePath: required("output")), options: .atomic)
    } catch {
        fail("\(error)")
    }
}

run(Array(CommandLine.arguments.dropFirst()))
