import CommonCrypto
import CryptoKit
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

    /// Hashes the file once, in 1 MB chunks, for every requested algorithm.
    /// `progress` gets the bytes read so far; return `true` from `isCancelled` to stop.
    public static func compute(_ url: URL, algorithms: [ChecksumAlgorithm],
                               progress: (Int64) -> Void = { _ in },
                               isCancelled: () -> Bool = { false }) throws -> [ChecksumAlgorithm: String] {
        let handle = try FileHandle(forReadingFrom: URL(filePath: PathFormat.posixPath(url)))
        defer { try? handle.close() }
        var hashers = algorithms.map { ($0, Hasher($0)) }
        var read: Int64 = 0
        while true {
            if isCancelled() { throw Cancelled() }
            let chunk = try autoreleasepool { try handle.read(upToCount: chunkSize) } ?? Data()
            if chunk.isEmpty { break }
            for index in hashers.indices { hashers[index].1.update(chunk) }
            read += Int64(chunk.count)
            progress(read)
        }
        return Dictionary(uniqueKeysWithValues: hashers.map { ($0.0, $0.1.finalize()) })
    }

    /// Normalizes a pasted checksum: lowercase hex with spaces, colons and dashes removed.
    public static func normalize(_ pasted: String) -> String {
        pasted.lowercased().filter { $0.isHexDigit }
    }

    /// The algorithms whose digest equals the pasted value.
    public static func matches(_ pasted: String, in digests: [ChecksumAlgorithm: String]) -> [ChecksumAlgorithm] {
        let value = normalize(pasted)
        guard !value.isEmpty else { return [] }
        return ChecksumAlgorithm.allCases.filter { digests[$0] == value }
    }
}

/// One running hash. CryptoKit covers everything except SHA-224, which uses CommonCrypto.
private struct Hasher {
    private enum State {
        case md5(Insecure.MD5)
        case sha1(Insecure.SHA1)
        case sha224(CC_SHA256_CTX)
        case sha256(SHA256)
        case sha384(SHA384)
        case sha512(SHA512)
    }

    private var state: State

    init(_ algorithm: ChecksumAlgorithm) {
        switch algorithm {
        case .md5: state = .md5(Insecure.MD5())
        case .sha1: state = .sha1(Insecure.SHA1())
        case .sha224:
            var context = CC_SHA256_CTX()
            CC_SHA224_Init(&context)
            state = .sha224(context)
        case .sha256: state = .sha256(SHA256())
        case .sha384: state = .sha384(SHA384())
        case .sha512: state = .sha512(SHA512())
        }
    }

    mutating func update(_ data: Data) {
        switch state {
        case var .md5(h): h.update(data: data); state = .md5(h)
        case var .sha1(h): h.update(data: data); state = .sha1(h)
        case var .sha224(context):
            data.withUnsafeBytes { _ = CC_SHA224_Update(&context, $0.baseAddress, CC_LONG($0.count)) }
            state = .sha224(context)
        case var .sha256(h): h.update(data: data); state = .sha256(h)
        case var .sha384(h): h.update(data: data); state = .sha384(h)
        case var .sha512(h): h.update(data: data); state = .sha512(h)
        }
    }

    func finalize() -> String {
        switch state {
        case let .md5(h): return hex(h.finalize())
        case let .sha1(h): return hex(h.finalize())
        case var .sha224(context):
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
            CC_SHA224_Final(&digest, &context)
            return hex(digest)
        case let .sha256(h): return hex(h.finalize())
        case let .sha384(h): return hex(h.finalize())
        case let .sha512(h): return hex(h.finalize())
        }
    }

    private func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
