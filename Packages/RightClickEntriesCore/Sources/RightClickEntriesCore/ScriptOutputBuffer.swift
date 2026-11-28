import Synchronization

/// A bounded tail shared by a script's output callback and the window that displays it.
public final class ScriptOutputBuffer: Sendable {
    public struct Snapshot: Sendable {
        public fileprivate(set) var text = ""
        /// Changes when the buffer drops earlier output.
        public fileprivate(set) var generation = 0

        public init() {}
    }

    private static let byteLimit = 1_000_000
    private static let trimmedByteLimit = 800_000
    private static let marker = "…\n"
    private let state = Mutex(Snapshot())

    public init() {}

    public var snapshot: Snapshot { state.withLock { $0 } }

    public func append(_ chunk: String) {
        let chunkBytes = chunk.utf8.count
        guard chunkBytes > 0 else { return }
        state.withLock { snapshot in
            if chunkBytes <= Self.byteLimit - snapshot.text.utf8.count {
                snapshot.text += chunk
                return
            }

            // Leave headroom so later small chunks can be appended without another replacement.
            let payloadLimit = Self.trimmedByteLimit - Self.marker.utf8.count
            if chunkBytes >= payloadLimit {
                snapshot.text = Self.marker + Self.tail(of: chunk, maxBytes: payloadLimit)
            } else {
                let kept = Self.tail(of: snapshot.text, maxBytes: payloadLimit - chunkBytes)
                snapshot.text = Self.marker + kept + chunk
            }
            snapshot.generation += 1
        }
    }

    private static func tail(of text: String, maxBytes: Int) -> String {
        let bytes = text.utf8
        // Overflow guarantees that the requested suffix fits. Skip any partial leading scalar.
        var start = bytes.index(bytes.endIndex, offsetBy: -maxBytes)
        while start < bytes.endIndex && bytes[start] & 0xC0 == 0x80 {
            bytes.formIndex(after: &start)
        }
        return String(decoding: bytes[start...], as: UTF8.self)
    }
}
