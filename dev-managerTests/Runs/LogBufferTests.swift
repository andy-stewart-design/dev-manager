import Foundation
import Observation
import os
import Testing
@testable import dev_manager

@Suite(.serialized)
struct LogBufferTests {
    @Test("output observes published batches, including the first batch after clearing")
    @MainActor
    func batchedDisplayUpdates() {
        let buffer = LogBuffer()
        let section = ProjectOutputSection(buffer: buffer, position: .init(), state: nil, terminalInput: nil)
        let updates = OSAllocatedUnfairLock(initialState: 0)
        let runID = UUID()

        func observeDisplay() {
            // SwiftUI re-evaluates the section after each invalidation.
            withObservationTracking {
                _ = section.body
            } onChange: {
                updates.withLock { $0 += 1 }
            }
        }

        observeDisplay()
        buffer.append(runID: runID, stream: .stdout, text: "first\n")
        buffer.append(runID: runID, stream: .stderr, text: "second\n")
        #expect(updates.withLock { $0 } == 0)
        buffer.publish()
        #expect(updates.withLock { $0 } == 1)

        observeDisplay()
        buffer.clear()
        #expect(updates.withLock { $0 } == 2)
        observeDisplay()
        buffer.begin("[RUN] npm run dev", operationID: UUID())
        #expect(updates.withLock { $0 } == 3)
    }

    @Test("complete lines do not create partial rows")
    @MainActor
    func completeLinesAndEntryBound() {
        let buffer = LogBuffer()
        let accumulator = RunOutputAccumulator()
        let runID = UUID()
        let data = Data(String(repeating: "x\n", count: 100_000).utf8)

        accumulator.consume(data: data, stream: .stdout, runID: runID, logBuffer: buffer)
        accumulator.finish(stream: .stdout, runID: runID, logBuffer: buffer)

        #expect(buffer.entries.count <= LogBuffer.maximumEntries)
        #expect(buffer.entries.reduce(0) { $0 + $1.text.utf8.count } <= LogBuffer.maximumBytes)
        #expect(buffer.didTruncate)
        #expect(buffer.entries.contains { $0.text.contains("truncated") })
    }

    @Test("evicted payloads are released before storage compaction")
    @MainActor
    func evictedPayloadsAreReleasedBeforeCompaction() {
        let buffer = LogBuffer()
        let runID = UUID()
        let payload = String(repeating: "x", count: 16 * 1024)

        for index in 0..<200 {
            buffer.append(runID: runID, stream: .stdout, text: "\(index)-\(payload)\n")
        }

        let (snapshot, didTruncate) = buffer.snapshot()
        let mirror = Mirror(reflecting: buffer)
        let storage = mirror.children.first { $0.label == "storage" }?.value as? [RunLogEntry]
        let headIndex = mirror.children.first { $0.label == "headIndex" }?.value as? Int
        #expect(snapshot.count < 200)
        #expect(didTruncate)
        #expect(headIndex ?? 0 > 0)
        #expect(headIndex ?? 1024 < 1024)
        #expect(storage?.prefix(headIndex ?? 0).allSatisfy { $0.text.isEmpty } == true)
    }

    @Test("unterminated partial output has a bounded explanatory marker")
    @MainActor
    func unterminatedLineIsBounded() {
        let buffer = LogBuffer()
        let accumulator = RunOutputAccumulator()
        let runID = UUID()

        accumulator.consume(data: Data(repeating: UInt8(ascii: "x"), count: 131_072), stream: .stderr, runID: runID, logBuffer: buffer)
        accumulator.finish(stream: .stderr, runID: runID, logBuffer: buffer)

        #expect(buffer.entries.reduce(0) { $0 + $1.text.utf8.count } <= LogBuffer.maximumBytes)
        #expect(buffer.entries.contains { $0.text.contains("unterminated") || $0.text.contains("truncated") })
    }

    @Test("finite output finishes in delivery order and rejects late chunks")
    @MainActor
    func finiteOutputInbox() async {
        var delivered: [String] = []
        let inbox = OutputInbox { stream, data, eof, _ in
            delivered.append(eof ? "end \(stream.rawValue)" : String(decoding: data, as: UTF8.self))
        }
        inbox.enqueue(stream: .stdout, data: Data("first".utf8), eof: false)
        inbox.enqueue(stream: .stderr, data: Data("second".utf8), eof: false)
        inbox.finish()
        inbox.enqueue(stream: .stdout, data: Data("late".utf8), eof: false)
        await Task.yield()
        #expect(delivered == ["first", "second", "end stdout", "end stderr"])
    }

    @Test("EOF finishes retained partials without restoring evicted text", arguments: [false, true], [false, true])
    @MainActor
    func partialEOF(evicted: Bool, incompleteUTF8: Bool) {
        let buffer = LogBuffer()
        let accumulator = RunOutputAccumulator()
        let runID = UUID()
        var data = Data("partial".utf8)
        if incompleteUTF8 { data.append(contentsOf: "🙂".utf8.prefix(2)) }
        accumulator.consume(data: data, stream: .stdout, runID: runID, logBuffer: buffer)
        let preview = buffer.entries.first
        #expect(preview?.text == "partial")

        if evicted {
            buffer.append(runID: runID, stream: .stderr,
                          text: String(repeating: "x", count: LogBuffer.maximumBytes) + "\n")
            #expect(!buffer.entries.contains { $0.id == preview?.id })
        }
        accumulator.finish(stream: .stdout, runID: runID, logBuffer: buffer)

        let entries = buffer.entries.filter { $0.stream == .stdout }
        let suffix = incompleteUTF8 ? "�\n" : "\n"
        if evicted {
            #expect(entries.map(\.text) == (incompleteUTF8 ? [suffix] : []))
        } else {
            #expect(entries.map(\.text) == ["partial" + suffix])
            #expect(entries.first?.id == preview?.id)
        }
    }

    @Test("partial lines preserve split UTF8 CR progress blanks and stream order")
    @MainActor
    func partialLineSemantics() {
        let buffer = LogBuffer()
        let accumulator = RunOutputAccumulator()
        let runID = UUID()

        accumulator.consume(data: Data("one\n\nprogress 1\r".utf8), stream: .stdout, runID: runID, logBuffer: buffer)
        accumulator.consume(data: Data("progress 2\rfinal\n".utf8), stream: .stdout, runID: runID, logBuffer: buffer)
        accumulator.consume(data: Data("err\n".utf8), stream: .stderr, runID: runID, logBuffer: buffer)
        let smile = Array("🙂\n".utf8)
        accumulator.consume(data: Data(smile.prefix(2)), stream: .stdout, runID: runID, logBuffer: buffer)
        accumulator.consume(data: Data(smile.dropFirst(2)), stream: .stdout, runID: runID, logBuffer: buffer)
        accumulator.finish(stream: .stdout, runID: runID, logBuffer: buffer)
        accumulator.finish(stream: .stderr, runID: runID, logBuffer: buffer)

        let output = buffer.entries
        #expect(output.filter { $0.stream == .stdout }.contains { $0.text == "one\n" })
        #expect(output.contains { $0.text == "\n" })
        #expect(output.contains { $0.stream == .stdout && $0.text == "final\n" })
        #expect(output.contains { $0.stream == .stderr && $0.text == "err\n" })
        #expect(output.contains { $0.text == "🙂\n" })
        #expect(output.filter { $0.text.contains("progress") }.count <= 1)
    }
}
