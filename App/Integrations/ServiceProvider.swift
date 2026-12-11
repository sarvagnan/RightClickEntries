import AppKit
import Darwin
import RightClickEntriesCore

/// Commands in the Services menu (Finder ▸ Services, or right-click ▸ Services), declared under
/// NSServices in Info.plist. Shortcuts can be assigned in System Settings ▸ Keyboard.
@MainActor
final class ServiceProvider: NSObject {
    private let perform: (CommandEnvelope) -> Void
    private let selectionQueue = DispatchQueue(label: "com.sarvagnan.RightClickEntries.services-selection", qos: .userInitiated)

    init(perform: @escaping (CommandEnvelope) -> Void) {
        self.perform = perform
    }

    @objc func copyPOSIXPath(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        run(.copyPath(.posix), pasteboard, error)
    }

    @objc func batchRename(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        run(.rename, pasteboard, error)
    }

    @objc func checksums(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        run(.checksums, pasteboard, error)
    }

    @objc func showSizes(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        run(.showSizes, pasteboard, error)
    }

    @objc func compressZIP(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        run(.compress(.zip, withPassword: false), pasteboard, error)
    }

    private func run(_ action: MenuAction, _ pasteboard: NSPasteboard, _ error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "No files were passed to RightClickEntries." as NSString
            return
        }
        // Consume the Services pasteboard and report input errors within the callback.
        // The serial queue preserves request order while the main thread handles input.
        selectionQueue.async { [weak self] in
            let envelope = CommandEnvelope(action: action, menuKind: .items, selection: Self.paths(urls), folder: nil)
            DispatchQueue.main.async { [weak self] in self?.perform(envelope) }
        }
    }

    /// POSIX paths with a trailing slash on folders, as Finder passes them to the extension.
    nonisolated static func paths(_ urls: [URL]) -> [String] {
        urls.map { url in
            let path = PathFormat.posixPath(url)
            guard path != "/" else { return path }
            if url.hasDirectoryPath { return path + "/" }
            var st = stat()
            if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                return path + "/"
            }
            return path
        }
    }
}
