import Foundation

/// Text formats for "Copy Path". Phase 0 has only POSIX; the other formats arrive in Phase 1.
public enum PathFormat {
    /// One POSIX path per line, without a trailing slash on folders (matching Finder's
    /// own "Copy as Pathname").
    public static func posix(_ urls: [URL]) -> String {
        urls.map { posixPath($0) }.joined(separator: "\n")
    }

    static func posixPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }
}
