import Compression
import Foundation

/// What the extension sends to the host for one menu click.
public struct CommandEnvelope: Codable, Equatable, Sendable {
    /// Bump whenever the envelope or action meanings change, so a stale extension and a
    /// new host (or the reverse) fail loudly instead of doing the wrong thing.
    public static let currentProtocolVersion = 5

    public var protocolVersion: Int
    public var action: MenuAction
    public var menuKind: MenuKind
    /// The selected items. Empty for the container and sidebar menus.
    public var selection: [String]
    /// The folder Finder is showing, or the sidebar item that was clicked.
    public var folder: String?

    public init(action: MenuAction, menuKind: MenuKind, selection: [String], folder: String?,
                protocolVersion: Int = CommandEnvelope.currentProtocolVersion) {
        self.protocolVersion = protocolVersion
        self.action = action
        self.menuKind = menuKind
        self.selection = selection
        self.folder = folder
    }

    /// Whether there is at least one target item (either selected or the folder).
    public var hasItems: Bool { !selection.isEmpty || folder != nil }

    /// What most actions work on: the selection, or the folder when nothing is selected.
    public var items: [URL] {
        if !selection.isEmpty { return selection.map { URL(filePath: $0) } }
        return folder.map { [URL(filePath: $0, directoryHint: .isDirectory)] } ?? []
    }

    /// Whether the host needs to come to the front for this command (it shows a window or a
    /// confirmation). Everything else runs in the background so Finder keeps focus.
    public var needsActivation: Bool {
        switch action {
        case .checksums, .rename, .editDates, .editPermissions, .compareFolders, .showSizes, .editACL: true
        case let .runScript(_, showsOutput): showsOutput
        case let .compress(_, withPassword): withPassword
        default: false
        }
    }

    /// Where new files go and where a terminal opens: a single selected folder, otherwise
    /// the folder Finder is showing, otherwise the parent of the first selected item.
    public var workingFolder: URL? {
        if selection.count == 1 {
            let only = URL(filePath: selection[0])
            if only.hasDirectoryPath { return only }
            if let folder { return URL(filePath: folder, directoryHint: .isDirectory) }
            return only.deletingLastPathComponent()
        }
        if let folder { return URL(filePath: folder, directoryHint: .isDirectory) }
        return selection.first.map { URL(filePath: $0).deletingLastPathComponent() }
    }
}

/// Encodes envelopes as `rightclickentries://run?z=<base64url zlib>` (or `?p=<base64url JSON>`) and back.
public enum CommandURL {
    public static let scheme = "rightclickentries"
    static let host = "run"
    static let payloadKey = "p"
    static let compressedKey = "z"
    private static let maxEncodedPayloadChars = 24 * 1024 * 1024
    private static let maxDecodedBytes = 64 * 1024 * 1024
    private static let maxSelectionCount = 250_000
    private static let maxPathBytes = 16 * 1024
    private static let maxTotalExpandedBytes = 64 * 1024 * 1024

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case notACommandURL
        case badPayload
        case versionMismatch(received: Int, expected: Int)

        public var description: String {
            switch self {
            case .notACommandURL:
                "The URL isn’t a RightClickEntries command."
            case .badPayload:
                "The command payload couldn’t be read."
            case let .versionMismatch(received, expected):
                "The Finder extension speaks protocol \(received) but the app expects \(expected). "
                    + "Reinstall so both come from the same build."
            }
        }
    }

    private struct CompactEnvelope: Encodable {
        var v: Int
        var a: MenuAction
        var k: MenuKind
        var d: String?
        var s: [String]
        var f: String?
    }

    // Decodes protocolVersion first so a newer envelope with unknown fields still yields a version error.
    private struct CheckedEnvelope: Decodable {
        let version: Int
        let envelope: CommandEnvelope?

        private enum CodingKeys: String, CodingKey {
            case protocolVersion, action, menuKind, selection, folder
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let version = try container.decode(Int.self, forKey: .protocolVersion)
            self.version = version
            guard version == CommandEnvelope.currentProtocolVersion else {
                envelope = nil
                return
            }
            let action = try container.decode(MenuAction.self, forKey: .action)
            let menuKind = try container.decode(MenuKind.self, forKey: .menuKind)
            let folder = try container.decodeIfPresent(String.self, forKey: .folder)
            let selection = try CommandURL.decodeBoundedSelection(from: container, forKey: .selection,
                                                                  prefix: nil, folder: folder)
            envelope = CommandEnvelope(action: action, menuKind: menuKind, selection: selection,
                                       folder: folder, protocolVersion: version)
        }
    }

    private struct CheckedCompactEnvelope: Decodable {
        let version: Int
        let envelope: CommandEnvelope?

        private enum CodingKeys: String, CodingKey {
            case v, a, k, d, s, f
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let version = try container.decode(Int.self, forKey: .v)
            self.version = version
            guard version == CommandEnvelope.currentProtocolVersion else {
                envelope = nil
                return
            }
            let action = try container.decode(MenuAction.self, forKey: .a)
            let menuKind = try container.decode(MenuKind.self, forKey: .k)
            let prefix = try container.decodeIfPresent(String.self, forKey: .d)
            let folder = try container.decodeIfPresent(String.self, forKey: .f)
            let selection = try CommandURL.decodeBoundedSelection(from: container, forKey: .s,
                                                                  prefix: prefix, folder: folder)
            envelope = CommandEnvelope(action: action, menuKind: menuKind, selection: selection,
                                       folder: folder, protocolVersion: version)
        }
    }

    private static func decodeBoundedSelection<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K,
        prefix: String?,
        folder: String?
    ) throws -> [String] {
        let prefixBytes = prefix?.utf8.count ?? 0
        guard prefixBytes <= maxPathBytes else {
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Prefix exceeds safe bounds")
        }
        if let folder, folder.utf8.count > maxPathBytes {
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Folder exceeds safe bounds")
        }
        var list = try container.nestedUnkeyedContainer(forKey: key)
        if let count = list.count, count > maxSelectionCount {
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Selection count exceeds safe bounds")
        }
        var result: [String] = []
        if let count = list.count {
            result.reserveCapacity(min(count, 4096))
        }
        let hasPrefix = prefix.map { !$0.isEmpty } ?? false
        var totalExpanded = 0
        while !list.isAtEnd {
            guard result.count < maxSelectionCount else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Selection count exceeds safe bounds")
            }
            let element = try list.decode(String.self)
            let (pathLen, lenOverflow) = prefixBytes.addingReportingOverflow(element.utf8.count)
            guard !lenOverflow, pathLen <= maxPathBytes else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Path exceeds safe bounds")
            }
            let (nextTotal, totalOverflow) = totalExpanded.addingReportingOverflow(pathLen)
            guard !totalOverflow, nextTotal <= maxTotalExpandedBytes else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Expanded selection exceeds safe bounds")
            }
            totalExpanded = nextTotal
            if hasPrefix, let prefix {
                result.append(prefix + element)
            } else {
                result.append(element)
            }
        }
        return result
    }

    /// Info.plist key advertised by hosts that accept compressed `?z=` command URLs.
    public static let hostCapabilityPlistKey = "RightClickEntriesCommandProtocolVersion"

    /// Verifies that the receiving host app bundle at `appURL` advertises the current command
    /// protocol in its on-disk `Info.plist`. Reads the plist directly (bypassing `Bundle` caching)
    /// so a downgrade replacing the bundle at the same path immediately falls back to `?p=`.
    public static func hostSupportsCompressedCommands(at appURL: URL?) -> Bool {
        guard let appURL else { return false }
        let plistURL = appURL.appending(path: "Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plistURL),
              let version = dict[hostCapabilityPlistKey] as? Int else {
            return false
        }
        return version == CommandEnvelope.currentProtocolVersion
    }

    public static func encode(_ envelope: CommandEnvelope, compressed: Bool = true) throws -> URL {
        let encoder = JSONEncoder()
        if compressed, envelope.selection.count > 1 {
            let compact = makeCompact(envelope)
            let compactJSON = try encoder.encode(compact)
            if let compressedData = deflate(compactJSON) {
                return URL(string: "\(scheme)://\(host)?\(compressedKey)=\(compressedData.base64URLEncodedString())")!
            }
        }
        let json = try encoder.encode(envelope)
        if compressed, json.count > 200 {
            let compact = makeCompact(envelope)
            let compactJSON = try encoder.encode(compact)
            if let compressedData = deflate(compactJSON), compressedData.count < json.count {
                return URL(string: "\(scheme)://\(host)?\(compressedKey)=\(compressedData.base64URLEncodedString())")!
            }
        }
        return URL(string: "\(scheme)://\(host)?\(payloadKey)=\(json.base64URLEncodedString())")!
    }

    public static func decode(_ url: URL) throws(DecodeError) -> CommandEnvelope {
        guard url.scheme == scheme, url.host() == host else {
            throw .notACommandURL
        }
        guard let rawQuery = url.query(percentEncoded: true),
              rawQuery.utf8.count <= maxEncodedPayloadChars + 64 else {
            throw .badPayload
        }
        let extracted: (isCompressed: Bool, payload: Substring)
        if !rawQuery.contains("&"), !rawQuery.contains("%") {
            if rawQuery.hasPrefix("\(compressedKey)=") {
                extracted = (true, rawQuery.dropFirst(2))
            } else if rawQuery.hasPrefix("\(payloadKey)=") {
                extracted = (false, rawQuery.dropFirst(2))
            } else {
                throw .badPayload
            }
        } else {
            // Scan query fields incrementally with a strict field-count cap so a hostile URL
            // packed with millions of tiny `&` fields cannot allocate unbounded URLQueryItems.
            var fieldCount = 0
            var foundCompressed: Substring?
            var foundPayload: Substring?
            var cursor = rawQuery.startIndex
            while cursor <= rawQuery.endIndex {
                fieldCount += 1
                guard fieldCount <= 64 else { throw .badPayload }
                let amp = rawQuery[cursor...].firstIndex(of: "&") ?? rawQuery.endIndex
                let pair = rawQuery[cursor..<amp]
                if let eq = pair.firstIndex(of: "=") {
                    let rawKey = pair[..<eq]
                    let rawValue = pair[pair.index(after: eq)...]
                    let key = rawKey.contains("%") ? (rawKey.removingPercentEncoding ?? "") : String(rawKey)
                    if key == compressedKey, foundCompressed == nil {
                        foundCompressed = rawValue
                    } else if key == payloadKey, foundPayload == nil {
                        foundPayload = rawValue
                    }
                }
                if amp == rawQuery.endIndex { break }
                cursor = rawQuery.index(after: amp)
            }
            if let value = foundCompressed {
                let decoded = value.contains("%") ? (value.removingPercentEncoding ?? "")[...] : value
                extracted = (true, decoded)
            } else if let value = foundPayload {
                let decoded = value.contains("%") ? (value.removingPercentEncoding ?? "")[...] : value
                extracted = (false, decoded)
            } else {
                throw .badPayload
            }
        }
        guard extracted.payload.utf8.count <= maxEncodedPayloadChars,
              let rawData = Data(base64URLEncoded: extracted.payload) else {
            throw .badPayload
        }
        let decoder = JSONDecoder()
        if extracted.isCompressed {
            guard let jsonData = inflate(rawData),
                  let checked = try? decoder.decode(CheckedCompactEnvelope.self, from: jsonData) else {
                throw .badPayload
            }
            guard let envelope = checked.envelope else {
                throw .versionMismatch(received: checked.version, expected: CommandEnvelope.currentProtocolVersion)
            }
            return envelope
        }
        guard let checked = try? decoder.decode(CheckedEnvelope.self, from: rawData) else {
            throw .badPayload
        }
        guard let envelope = checked.envelope else {
            throw .versionMismatch(received: checked.version, expected: CommandEnvelope.currentProtocolVersion)
        }
        return envelope
    }

    private static func makeCompact(_ envelope: CommandEnvelope) -> CompactEnvelope {
        if let prefix = commonUTF8Prefix(of: envelope.selection) {
            let dropCount = prefix.utf8.count
            let suffixes = envelope.selection.map { path in
                let start = path.utf8.index(path.utf8.startIndex, offsetBy: dropCount)
                return String(path[start...])
            }
            return CompactEnvelope(v: envelope.protocolVersion, a: envelope.action, k: envelope.menuKind,
                                   d: prefix, s: suffixes, f: envelope.folder)
        }
        return CompactEnvelope(v: envelope.protocolVersion, a: envelope.action, k: envelope.menuKind,
                               d: nil, s: envelope.selection, f: envelope.folder)
    }

    private static func commonUTF8Prefix(of paths: [String]) -> String? {
        guard paths.count >= 2, let first = paths.first, !first.isEmpty else { return nil }
        let prefixBytes = Array(first.utf8)
        var prefixLen = prefixBytes.count
        for path in paths.dropFirst() {
            let matched = path.utf8.withContiguousStorageIfAvailable { bytes -> Int in
                let limit = min(prefixLen, bytes.count)
                var index = 0
                while index < limit && prefixBytes[index] == bytes[index] { index += 1 }
                return index
            } ?? {
                var index = 0
                for byte in path.utf8 {
                    if index >= prefixLen || prefixBytes[index] != byte { break }
                    index += 1
                }
                return index
            }()
            prefixLen = matched
            if prefixLen == 0 { return nil }
        }
        // Keep the cut on a UTF-8 scalar boundary so prefix + suffix is lossless.
        while prefixLen > 0 && prefixLen < prefixBytes.count && (prefixBytes[prefixLen] & 0xC0) == 0x80 {
            prefixLen -= 1
        }
        guard prefixLen > 0, prefixLen * (paths.count - 1) > 8 else { return nil }
        return String(decoding: prefixBytes[..<prefixLen], as: UTF8.self)
    }

    static func deflate(_ source: Data) -> Data? {
        guard !source.isEmpty, source.count <= Int(UInt32.max) else { return nil }
        let dstCapacity = source.count + 64
        var output = Data(count: 4 + dstCapacity)
        var rawSize = UInt32(source.count).littleEndian
        withUnsafeBytes(of: &rawSize) { header in
            output.replaceSubrange(0..<4, with: header)
        }
        let written: Int = source.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return output.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstBase + 4, dstCapacity, srcBase, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        output.count = 4 + written
        return output
    }

    private static func inflate(_ source: Data) -> Data? {
        guard source.count >= 5 else { return nil }
        let expectedSize = source.withUnsafeBytes { raw -> Int in
            let b0 = UInt32(raw[0])
            let b1 = UInt32(raw[1]) << 8
            let b2 = UInt32(raw[2]) << 16
            let b3 = UInt32(raw[3]) << 24
            return Int(b0 | b1 | b2 | b3)
        }
        guard expectedSize > 0, expectedSize <= maxDecodedBytes else { return nil }
        // Allocate one extra byte so truncated streams that overflow expectedSize are rejected.
        var output = Data(count: expectedSize + 1)
        let decoded: Int = source.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return output.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, expectedSize + 1, srcBase + 4, source.count - 4, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == expectedSize else { return nil }
        output.count = expectedSize
        return output
    }
}

extension Data {
    private static let base64URLAlphabet: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    func base64URLEncodedString() -> String {
        guard !isEmpty else { return "" }
        let outCount = (count * 4 + 2) / 3
        return withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let alphabet = Self.base64URLAlphabet
            return String(unsafeUninitializedCapacity: outCount) { dst in
                var i = 0
                var o = 0
                let n = bytes.count
                while i + 3 <= n {
                    let b0 = Int(bytes[i])
                    let b1 = Int(bytes[i + 1])
                    let b2 = Int(bytes[i + 2])
                    dst[o] = alphabet[b0 >> 2]
                    dst[o + 1] = alphabet[((b0 & 0x03) << 4) | (b1 >> 4)]
                    dst[o + 2] = alphabet[((b1 & 0x0F) << 2) | (b2 >> 6)]
                    dst[o + 3] = alphabet[b2 & 0x3F]
                    i += 3
                    o += 4
                }
                let rem = n - i
                if rem == 1 {
                    let b0 = Int(bytes[i])
                    dst[o] = alphabet[b0 >> 2]
                    dst[o + 1] = alphabet[(b0 & 0x03) << 4]
                    o += 2
                } else if rem == 2 {
                    let b0 = Int(bytes[i])
                    let b1 = Int(bytes[i + 1])
                    dst[o] = alphabet[b0 >> 2]
                    dst[o + 1] = alphabet[((b0 & 0x03) << 4) | (b1 >> 4)]
                    dst[o + 2] = alphabet[(b1 & 0x0F) << 2]
                    o += 3
                }
                return o
            }
        }
    }

    init?<S: StringProtocol>(base64URLEncoded string: S) {
        let utf8 = string.utf8
        let count = utf8.count
        let mod = count & 3
        if mod == 1 { return nil }
        let pad = (4 - mod) & 3
        var standard = Data(count: count + pad)
        standard.withUnsafeMutableBytes { dstRaw in
            let dst = dstRaw.bindMemory(to: UInt8.self)
            var i = 0
            for byte in utf8 {
                switch byte {
                case 0x2D: dst[i] = 0x2B
                case 0x5F: dst[i] = 0x2F
                default: dst[i] = byte
                }
                i += 1
            }
            for p in 0..<pad {
                dst[i + p] = 0x3D
            }
        }
        self.init(base64Encoded: standard)
    }
}
