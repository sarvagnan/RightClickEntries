import AppIntents
import AppKit
import FinderToolsCore
import UniformTypeIdentifiers

// Actions for Shortcuts (and therefore Finder's Quick Actions, via a shortcut that takes files).

enum PathFormatOption: String, AppEnum {
    case posix, shellEscaped, quoted, tilde, fileURL, hfs, windows, name, smbURL

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Path Format"
    static let caseDisplayRepresentations: [PathFormatOption: DisplayRepresentation] = [
        .posix: "POSIX Path", .shellEscaped: "Shell-Escaped Path", .quoted: "Quoted Path", .tilde: "Path with ~",
        .fileURL: "File URL", .hfs: "HFS Path", .windows: "Windows Path", .name: "File Name", .smbURL: "SMB URL",
    ]

    var style: PathStyle { PathStyle(rawValue: rawValue)! }
}

enum ChecksumOption: String, AppEnum {
    case md5, sha1, sha224, sha256, sha384, sha512

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Checksum"
    static let caseDisplayRepresentations: [ChecksumOption: DisplayRepresentation] = [
        .md5: "MD5", .sha1: "SHA-1", .sha224: "SHA-224", .sha256: "SHA-256", .sha384: "SHA-384", .sha512: "SHA-512",
    ]

    var algorithm: ChecksumAlgorithm { ChecksumAlgorithm(rawValue: rawValue)! }
}

enum ArchiveOption: String, AppEnum {
    case zip, tarGz, tarBz2, tarXz, tar

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Archive Format"
    static let caseDisplayRepresentations: [ArchiveOption: DisplayRepresentation] = [
        .zip: "ZIP", .tarGz: "TAR.GZ", .tarBz2: "TAR.BZ2", .tarXz: "TAR.XZ", .tar: "TAR",
    ]

    var format: ArchiveFormat { ArchiveFormat(rawValue: rawValue)! }
}

struct IntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

private func fileURLs(_ files: [IntentFile]) throws -> [URL] {
    let urls = files.compactMap(\.fileURL)
    guard !urls.isEmpty else { throw IntentError(message: "These files have no location on disk.") }
    return urls
}

struct CopyPathIntent: AppIntent {
    static let title: LocalizedStringResource = "Copy Path"
    static let description = IntentDescription("Copies the files' paths to the clipboard in the chosen format and returns them.")

    @Parameter(title: "Files", supportedContentTypes: [.item])
    var files: [IntentFile]

    @Parameter(title: "Format", default: .posix)
    var format: PathFormatOption

    static var parameterSummary: some ParameterSummary {
        Summary("Copy \(\.$format) of \(\.$files)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let text = try PathFormat.format(try fileURLs(files), as: format.style, context: .live())
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        return .result(value: text)
    }
}

struct ChecksumIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Checksum"
    static let description = IntentDescription("Returns a file's checksum as lowercase hex.")

    @Parameter(title: "File", supportedContentTypes: [.data])
    var file: IntentFile

    @Parameter(title: "Algorithm", default: .sha256)
    var algorithm: ChecksumOption

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$algorithm) of \(\.$file)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let url = file.fileURL else { throw IntentError(message: "The file has no location on disk.") }
        let algorithm = algorithm.algorithm
        let digest = try await Task.detached { try Checksum.compute(url, algorithms: [algorithm])[algorithm] ?? "" }.value
        return .result(value: digest)
    }
}

struct CompressIntent: AppIntent {
    static let title: LocalizedStringResource = "Compress Files"
    static let description = IntentDescription("Makes an archive next to the files and returns it. Undo it from the Finder Tools menu.")

    @Parameter(title: "Files", supportedContentTypes: [.item])
    var files: [IntentFile]

    @Parameter(title: "Format", default: .zip)
    var format: ArchiveOption

    static var parameterSummary: some ParameterSummary {
        Summary("Compress \(\.$files) as \(\.$format)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let urls = try fileURLs(files)
        let format = format.format
        let (archive, entry) = try await Task.detached { try Archiver.compress(urls, format: format) }.value
        try? Journal().append(entry)
        await MainActor.run { AppModel.current?.jobs.reloadUndo() }
        return .result(value: IntentFile(fileURL: archive))
    }
}

struct FinderToolsShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CopyPathIntent(), phrases: ["Copy path with \(.applicationName)"],
                    shortTitle: "Copy Path", systemImageName: "doc.on.clipboard")
        AppShortcut(intent: ChecksumIntent(), phrases: ["Get a checksum with \(.applicationName)"],
                    shortTitle: "Get Checksum", systemImageName: "number")
        AppShortcut(intent: CompressIntent(), phrases: ["Compress files with \(.applicationName)"],
                    shortTitle: "Compress", systemImageName: "archivebox")
    }
}
