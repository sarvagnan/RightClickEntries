import Synchronization

/// A bounded tail shared by a script's output callback and the window that displays it.
public final class ScriptOutputBuffer: Sendable {
    public struct Snapshot: Sendable {
        public fileprivate(set) var text = ""
        /// Changes when the buffer drops earlier output.
        public fileprivate(set) var generation = 0

        public init() {}
    }

    private struct State {
        var committed = Snapshot()
        var pending: [String] = []
        var pendingBytes = 0

        var totalBytes: Int { committed.text.utf8.count + pendingBytes }
    }

    private static let byteLimit = 1_000_000
    private static let trimmedByteLimit = 800_000
    private static let marker = "…\n"
    private let state = Mutex(State())

    public init() {}

    public var snapshot: Snapshot {
        state.withLock { state in
            if !state.pending.isEmpty {
                if state.committed.text.isEmpty && state.pending.count == 1 {
                    state.committed.text = state.pending.removeFirst()
                } else {
                    var combined = String()
                    combined.reserveCapacity(state.committed.text.utf8.count + state.pendingBytes)
                    combined.append(state.committed.text)
                    for piece in state.pending { combined.append(piece) }
                    state.committed.text = combined
                    state.pending.removeAll(keepingCapacity: true)
                }
                state.pendingBytes = 0
            }
            return state.committed
        }
    }

    public func append(_ chunk: String) {
        let chunkBytes = chunk.utf8.count
        guard chunkBytes > 0 else { return }
        state.withLock { state in
            if chunkBytes <= Self.byteLimit - state.totalBytes {
                state.pending.append(chunk)
                state.pendingBytes += chunkBytes
                return
            }

            // Leave headroom so later small chunks can be appended without another replacement.
            let payloadLimit = Self.trimmedByteLimit - Self.marker.utf8.count
            var trimmed = String()
            trimmed.reserveCapacity(Self.trimmedByteLimit)
            trimmed.append(Self.marker)

            if chunkBytes >= payloadLimit {
                Self.appendTail(of: chunk, maxBytes: payloadLimit, to: &trimmed)
            } else {
                var remaining = payloadLimit - chunkBytes
                var firstFullPending = state.pending.count
                var boundaryPiece: String?
                var boundaryMaxBytes = 0

                for index in state.pending.indices.reversed() {
                    let piece = state.pending[index]
                    let pieceBytes = piece.utf8.count
                    if pieceBytes <= remaining {
                        remaining -= pieceBytes
                        firstFullPending = index
                    } else {
                        boundaryPiece = piece
                        boundaryMaxBytes = remaining
                        remaining = 0
                        break
                    }
                }

                if remaining > 0 {
                    let committedBytes = state.committed.text.utf8.count
                    if committedBytes <= remaining {
                        trimmed.append(state.committed.text)
                    } else {
                        Self.appendTail(of: state.committed.text, maxBytes: remaining, to: &trimmed)
                    }
                } else if let boundaryPiece, boundaryMaxBytes > 0 {
                    Self.appendTail(of: boundaryPiece, maxBytes: boundaryMaxBytes, to: &trimmed)
                }

                for index in firstFullPending..<state.pending.count {
                    trimmed.append(state.pending[index])
                }
                trimmed.append(chunk)
            }

            state.committed.text = trimmed
            state.committed.generation += 1
            state.pending.removeAll(keepingCapacity: true)
            state.pendingBytes = 0
        }
    }

    private static func appendTail(of text: String, maxBytes: Int, to result: inout String) {
        let bytes = text.utf8
        // Overflow guarantees that the requested suffix fits. Skip any partial leading scalar.
        var start = bytes.index(bytes.endIndex, offsetBy: -maxBytes)
        while start < bytes.endIndex && bytes[start] & 0xC0 == 0x80 {
            bytes.formIndex(after: &start)
        }
        result.append(contentsOf: text[start...])
    }
}
