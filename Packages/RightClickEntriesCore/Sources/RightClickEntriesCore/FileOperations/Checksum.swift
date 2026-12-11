import CommonCrypto
import CryptoKit
import Darwin
import Dispatch
import Foundation

public enum ChecksumAlgorithm: String, CaseIterable, Codable, Sendable {
    case md5, sha1, sha224, sha256, sha384, sha512

    public var title: String {
        switch self {
        case .md5: "MD5"
        case .sha1: "SHA-1"
        case .sha224: "SHA-224"
        case .sha256: "SHA-256"
        case .sha384: "SHA-384"
        case .sha512: "SHA-512"
        }
    }

    /// Hex digest length, used to guess which algorithm a pasted value came from.
    public var hexLength: Int {
        switch self {
        case .md5: 32
        case .sha1: 40
        case .sha224: 56
        case .sha256: 64
        case .sha384: 96
        case .sha512: 128
        }
    }
}

public enum Checksum {
    public struct Cancelled: Error {}

    static let chunkSize = 1 << 20
    private static let parallelThreshold = 65_536
    private static let validHexLengths = Set(ChecksumAlgorithm.allCases.map(\.hexLength))

    /// Hashes the file once, in 1 MB chunks, for every requested algorithm.
    /// `progress` gets the bytes read so far; return `true` from `isCancelled` to stop.
    public static func compute(_ url: URL, algorithms: [ChecksumAlgorithm],
                               progress: (Int64) -> Void = { _ in },
                               isCancelled: () -> Bool = { false }) throws -> [ChecksumAlgorithm: String] {
        let path = PathFormat.posixPath(url)
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path])
        }
        defer { close(fd) }
        _ = fcntl(fd, F_RDAHEAD, 1)

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 4_096)
        defer { buffer.deallocate() }
        let baseAddress = buffer.baseAddress!

        let hashers = algorithms.map { ($0, makeHasher($0)) }
        var totalRead: Int64 = 0
        while true {
            if isCancelled() { throw Cancelled() }
            var chunkRead = 0
            while chunkRead < chunkSize {
                let count = Darwin.read(fd, baseAddress.advanced(by: chunkRead), chunkSize - chunkRead)
                if count > 0 {
                    chunkRead += count
                } else if count == 0 {
                    break
                } else {
                    let code = errno
                    if code == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
                }
            }
            if chunkRead == 0 { break }
            let slice = UnsafeRawBufferPointer(start: baseAddress, count: chunkRead)
            if hashers.count > 1, chunkRead >= parallelThreshold {
                let sendableSlice = SendableBuffer(buffer: slice)
                DispatchQueue.concurrentPerform(iterations: hashers.count) { index in
                    hashers[index].1.update(sendableSlice.buffer)
                }
            } else {
                for index in hashers.indices {
                    hashers[index].1.update(slice)
                }
            }
            totalRead += Int64(chunkRead)
            progress(totalRead)
        }
        return Dictionary(uniqueKeysWithValues: hashers.map { ($0.0, $0.1.finalize()) })
    }

    /// Normalizes a pasted checksum: lowercase hex with spaces, colons and dashes removed.
    public static func normalize(_ pasted: String) -> String {
        pasted.lowercased().filter { $0.isHexDigit }
    }

    /// What a pasted value is: a digest to compare, or why it can't be one.
    public enum Pasted: Equatable, Sendable {
        case empty
        /// Lowercase hex of a length some algorithm produces.
        case digest(String)
        /// Characters other than hex digits and separators, and no digest among them.
        case notHex
        /// Only hex digits, but a length no algorithm produces (often a partial paste).
        case wrongLength(Int)
    }

    /// Reads a pasted checksum. Spaces, colons and dashes between digits are ignored; a digest
    /// inside other text (`sha256sum` output, "SHA256 (file) = …") is found.
    public static func parse(_ pasted: String) -> Pasted {
        let compact = pasted.lowercased().filter { !$0.isWhitespace && $0 != ":" && $0 != "-" }
        if compact.isEmpty { return .empty }
        if compact.allSatisfy(\.isHexDigit) {
            return validHexLengths.contains(compact.count) ? .digest(compact) : .wrongLength(compact.count)
        }
        let tokens = pasted.lowercased().split { !$0.isHexDigit }
        if let token = tokens.first(where: { validHexLengths.contains($0.count) }) { return .digest(String(token)) }
        return .notHex
    }

    /// The algorithms whose digest equals the pasted value.
    public static func matches(_ pasted: String, in digests: [ChecksumAlgorithm: String]) -> [ChecksumAlgorithm] {
        guard case let .digest(value) = parse(pasted) else { return [] }
        return ChecksumAlgorithm.allCases.filter { digests[$0] == value }
    }
}

private struct SendableBuffer: @unchecked Sendable {
    let buffer: UnsafeRawBufferPointer
}

/// Reference-backed running hashers so each algorithm mutates in place without enum copying
/// and can be updated concurrently on separate threads.
private class HasherBase: @unchecked Sendable {
    func update(_ buffer: UnsafeRawBufferPointer) {}
    func finalize() -> String { "" }
}

private final class MD5Hasher: HasherBase, @unchecked Sendable {
    private var state = Insecure.MD5()
    override func update(_ buffer: UnsafeRawBufferPointer) { state.update(bufferPointer: buffer) }
    override func finalize() -> String { hexString(state.finalize()) }
}

private final class SHA1Hasher: HasherBase, @unchecked Sendable {
    private var state = Insecure.SHA1()
    override func update(_ buffer: UnsafeRawBufferPointer) { state.update(bufferPointer: buffer) }
    override func finalize() -> String { hexString(state.finalize()) }
}

private final class SHA224Hasher: HasherBase, @unchecked Sendable {
    private var context = CC_SHA256_CTX()

    override init() {
        super.init()
        CC_SHA224_Init(&context)
    }

    override func update(_ buffer: UnsafeRawBufferPointer) {
        _ = CC_SHA224_Update(&context, buffer.baseAddress, CC_LONG(buffer.count))
    }

    override func finalize() -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
        CC_SHA224_Final(&digest, &context)
        return hexString(digest)
    }
}

private final class SHA256Hasher: HasherBase, @unchecked Sendable {
    private var state = SHA256()
    override func update(_ buffer: UnsafeRawBufferPointer) { state.update(bufferPointer: buffer) }
    override func finalize() -> String { hexString(state.finalize()) }
}

private final class SHA384Hasher: HasherBase, @unchecked Sendable {
    private var state = SHA384()
    override func update(_ buffer: UnsafeRawBufferPointer) { state.update(bufferPointer: buffer) }
    override func finalize() -> String { hexString(state.finalize()) }
}

private final class SHA512Hasher: HasherBase, @unchecked Sendable {
    private var state = SHA512()
    override func update(_ buffer: UnsafeRawBufferPointer) { state.update(bufferPointer: buffer) }
    override func finalize() -> String { hexString(state.finalize()) }
}

private func makeHasher(_ algorithm: ChecksumAlgorithm) -> HasherBase {
    switch algorithm {
    case .md5: MD5Hasher()
    case .sha1: SHA1Hasher()
    case .sha224: SHA224Hasher()
    case .sha256: SHA256Hasher()
    case .sha384: SHA384Hasher()
    case .sha512: SHA512Hasher()
    }
}

private let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

private func hexString<D: ContiguousBytes>(_ bytes: D) -> String {
    bytes.withUnsafeBytes { raw in
        String(unsafeUninitializedCapacity: raw.count * 2) { buffer in
            var index = 0
            for byte in raw {
                buffer[index] = hexDigits[Int(byte >> 4)]
                buffer[index + 1] = hexDigits[Int(byte & 0x0F)]
                index += 2
            }
            return index
        }
    }
}
