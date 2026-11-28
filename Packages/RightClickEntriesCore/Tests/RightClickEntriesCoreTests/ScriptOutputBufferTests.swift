import Testing
@testable import RightClickEntriesCore

struct ScriptOutputBufferTests {
    @Test func frequentSmallChunksTrimOnceAndLeaveRoomToAppend() {
        let buffer = ScriptOutputBuffer()
        buffer.append(String(repeating: "界", count: 333_333) + "A")
        let full = buffer.snapshot
        #expect(full.text.utf8.count == 1_000_000)
        #expect(full.generation == 0)

        let chunk = "界é😀e\u{301}ह\n"
        for _ in 0..<512 { buffer.append(chunk) }
        let snapshot = buffer.snapshot
        #expect(snapshot.text.utf8.count <= 1_000_000)
        #expect(snapshot.generation == 1)
        #expect(snapshot.text.hasPrefix("…\n界"))
        #expect(snapshot.text.hasSuffix("A" + String(repeating: chunk, count: 512)))
        #expect(!snapshot.text.contains("\u{FFFD}"))
        #expect(full.text.utf8.count == 1_000_000)
    }

    @Test func oversizedChunkKeepsAnExactScalarAlignedTail() {
        let buffer = ScriptOutputBuffer()
        buffer.append("discard this earlier output")
        let tail = "tail界😀\n"
        buffer.append(String(repeating: "é", count: 300_000)
                      + String(repeating: "界", count: 266_664) + tail)
        let snapshot = buffer.snapshot
        let expected = "…\n" + String(repeating: "界", count: 266_661) + tail
        #expect(snapshot.text.utf8.elementsEqual(expected.utf8))
        #expect(snapshot.text.utf8.count == 799_999)
        #expect(snapshot.generation == 1)

        buffer.append("e")
        buffer.append("\u{301}\n")
        let appended = buffer.snapshot
        #expect(appended.text.utf8.elementsEqual((expected + "e\u{301}\n").utf8))
        #expect(appended.generation == 1)
    }
}
