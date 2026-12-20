import Foundation
import Observation

/// Main-actor-owned retained output. It never writes to disk and is capped per project.
@MainActor
final class ProjectOutputHistory {
    private var buffers: [UUID: LogBuffer] = [:]

    func buffer(for projectID: UUID) -> LogBuffer {
        if let buffer = buffers[projectID] { return buffer }
        let buffer = LogBuffer()
        buffers[projectID] = buffer
        return buffer
    }

    func remove(projectID: UUID) { buffers[projectID] = nil }
}

@MainActor
@Observable
final class LogBuffer {
    // Only publish completed batches. A single read can update thousands of rows.
    private(set) var revision = 0
    @ObservationIgnored private(set) var clearGeneration = 0

    func publish() { revision += 1 }

    func begin(_ label: String, operationID: UUID) {
        appendRaw(RunLogEntry(runID: operationID, stream: nil, text: label + "\n"))
        trimIfNeeded(runID: operationID, stream: nil)
        publish()
    }

    func clear() {
        storage.removeAll()
        headIndex = 0
        entryIndices.removeAll()
        truncationMarkerID = nil
        byteCount = 0
        didTruncate = false
        clearGeneration += 1
        publish()
    }

    static let maximumBytes = 2 * 1024 * 1024
    /// A byte cap alone is not enough for output made of thousands of tiny lines.
    /// Keep the retained representation bounded by both bytes and entry metadata.
    static let maximumEntries = 16_384

    private static let truncationMarker = "[Dev Manager truncated retained output to stay within its bounded log buffer.]\n"

    @ObservationIgnored private var storage: [RunLogEntry] = []
    @ObservationIgnored private var headIndex = 0
    @ObservationIgnored private var entryIndices: [UUID: Int] = [:]
    @ObservationIgnored private var truncationMarkerID: UUID?
    @ObservationIgnored private var byteCount = 0
    @ObservationIgnored private(set) var didTruncate = false

    var isEmpty: Bool { activeEntryCount == 0 }

    var entries: [RunLogEntry] {
        Array(storage[headIndex..<storage.endIndex])
    }

    func append(runID: UUID, stream: RunOutputStream, text: String) {
        guard !text.isEmpty else { return }
        appendRaw(RunLogEntry(runID: runID, stream: stream, text: text))
        trimIfNeeded(runID: runID, stream: stream)
    }

    @discardableResult
    func upsertPartial(runID: UUID, stream: RunOutputStream, text: String, entryID: UUID?) -> UUID {
        guard !text.isEmpty else { return entryID ?? UUID() }
        if let entryID, let index = entryIndices[entryID], index >= headIndex {
            let oldText = storage[index].text
            storage[index] = RunLogEntry(id: entryID, runID: runID, stream: stream, text: text)
            byteCount += text.utf8.count - oldText.utf8.count
            trimIfNeeded(runID: runID, stream: stream)
            if let currentIndex = entryIndices[entryID], currentIndex >= headIndex {
                return entryID
            }
        }

        let entry = RunLogEntry(runID: runID, stream: stream, text: text)
        appendRaw(entry)
        trimIfNeeded(runID: runID, stream: stream)
        // A newly appended row normally survives because trimming removes the
        // oldest rows. If an extreme bound evicts it, force the caller to start
        // a fresh partial row rather than accidentally reusing the marker ID.
        return entryIndices[entry.id] == nil ? UUID() : entry.id
    }

    @discardableResult
    func finishPartial(entryID: UUID, replacingTextWith replacement: String? = nil) -> Bool {
        guard let index = entryIndices[entryID] else { return false }
        let entry = storage[index]
        let text = (replacement ?? entry.text) + "\n"
        storage[index] = RunLogEntry(id: entryID, runID: entry.runID, stream: entry.stream, text: text)
        byteCount += text.utf8.count - entry.text.utf8.count
        trimIfNeeded(runID: entry.runID, stream: entry.stream)
        return true
    }

    func snapshot() -> ([RunLogEntry], Bool) {
        (entries, didTruncate)
    }

    private func appendRaw(_ entry: RunLogEntry) {
        storage.append(entry)
        entryIndices[entry.id] = storage.index(before: storage.endIndex)
        byteCount += entry.text.utf8.count
    }

    private func trimIfNeeded(runID: UUID, stream: RunOutputStream?) {
        guard byteCount > Self.maximumBytes || activeEntryCount > Self.maximumEntries else { return }
        didTruncate = true

        // Reserve room for an explanatory marker before adding it. This also makes
        // the single-entry case useful: retain the tail of a huge write rather than
        // dropping the whole line just to make room for the marker.
        if truncationMarkerID == nil {
            trimRaw(byteLimit: max(0, Self.maximumBytes - Self.truncationMarker.utf8.count), entryLimit: max(1, Self.maximumEntries - 1))
            let marker = RunLogEntry(runID: runID, stream: stream, text: Self.truncationMarker)
            appendRaw(marker)
            truncationMarkerID = marker.id
        }

        trimRaw(byteLimit: Self.maximumBytes, entryLimit: Self.maximumEntries)
        // The marker can itself become the oldest retained entry after later output.
        // Reinsert it at the tail so the current snapshot always explains truncation.
        if truncationMarkerID == nil {
            trimRaw(byteLimit: max(0, Self.maximumBytes - Self.truncationMarker.utf8.count), entryLimit: max(1, Self.maximumEntries - 1))
            let marker = RunLogEntry(runID: runID, stream: stream, text: Self.truncationMarker)
            appendRaw(marker)
            truncationMarkerID = marker.id
            trimRaw(byteLimit: Self.maximumBytes, entryLimit: Self.maximumEntries)
        }
        compactIfUseful()
    }

    private var activeEntryCount: Int { storage.count - headIndex }

    private func trimRaw(byteLimit: Int, entryLimit: Int) {
        while activeEntryCount > entryLimit || byteCount > byteLimit {
            if activeEntryCount == 0 { return }
            if activeEntryCount == 1 {
                guard byteCount > byteLimit else {
                    removeOldest()
                    continue
                }
                let index = headIndex
                let entry = storage[index]
                let bytes = Array(entry.text.utf8.suffix(max(0, byteLimit)))
                let retained = String(decoding: bytes, as: UTF8.self)
                storage[index] = RunLogEntry(id: entry.id, runID: entry.runID, stream: entry.stream, text: retained)
                byteCount = retained.utf8.count
                return
            }
            removeOldest()
        }
    }

    private func removeOldest() {
        guard headIndex < storage.endIndex else { return }
        let removed = storage[headIndex]
        entryIndices.removeValue(forKey: removed.id)
        if truncationMarkerID == removed.id { truncationMarkerID = nil }
        byteCount -= removed.text.utf8.count
        // Keep the tombstone's metadata for amortized compaction, but release the
        // potentially large payload as soon as the entry leaves the active window.
        storage[headIndex] = RunLogEntry(id: removed.id, runID: removed.runID, stream: removed.stream, text: "")
        headIndex += 1
        compactIfUseful()
    }

    private func compactIfUseful() {
        guard headIndex > 1024, headIndex * 2 >= storage.count else { return }
        storage.removeFirst(headIndex)
        headIndex = 0
        entryIndices.removeAll(keepingCapacity: true)
        for index in storage.indices { entryIndices[storage[index].id] = index }
    }
}

/// Install PTYs merge both streams. Remove terminal formatting and cursor
/// controls from the plain text log, even when a sequence crosses reads.
struct TerminalText {
    private enum State { case text, escape, control, title, titleEscape }
    private var state = State.text

    mutating func consume(_ data: Data) -> Data {
        guard state != .text || data.contains(0x1b) else { return data }
        var text = Data()
        for byte in data {
            switch state {
            case .text:
                if byte == 0x1b { state = .escape }
                else { text.append(byte) }
            case .escape:
                switch byte {
                case 0x5b: state = .control // CSI
                case 0x5d: state = .title   // OSC
                default: state = .text
                }
            case .control:
                if (0x40...0x7e).contains(byte) { state = .text }
            case .title:
                if byte == 0x07 { state = .text }
                else if byte == 0x1b { state = .titleEscape }
            case .titleEscape:
                state = byte == 0x5c ? .text : .title
            }
        }
        return text
    }
}

/// Keeps stream-local incomplete lines out of the lifecycle coordinator. It preserves
/// split UTF-8, treats CR as progress, and bounds unterminated output per stream.
@MainActor
final class RunOutputAccumulator {
    private static let maximumIncompleteLineBytes = 64 * 1024
    private var clearGeneration = 0

    private func discardClearedPartials(in buffer: LogBuffer) {
        guard clearGeneration != buffer.clearGeneration else { return }
        clearGeneration = buffer.clearGeneration
        partialLines.removeAll()
        partialEntryIDs.removeAll()
        partialLineDroppedBytes.removeAll()
    }

    private var partialLines: [RunOutputStream: Data] = [:]
    private var partialEntryIDs: [RunOutputStream: UUID] = [:]
    private var partialLineDroppedBytes: [RunOutputStream: Int] = [:]

    func consume(data: Data, stream: RunOutputStream, runID: UUID, logBuffer: LogBuffer) {
        discardClearedPartials(in: logBuffer)
        var remainder = partialLines[stream] ?? Data()
        var cursor = data.startIndex

        while cursor < data.endIndex {
            var delimiter = cursor
            while delimiter < data.endIndex, data[delimiter] != 10, data[delimiter] != 13 {
                delimiter = data.index(after: delimiter)
            }
            remainder.append(data[cursor..<delimiter])

            if delimiter == data.endIndex {
                break
            }

            if data[delimiter] == 10 {
                if remainder.isEmpty {
                    if let entryID = partialEntryIDs.removeValue(forKey: stream) {
                        logBuffer.finishPartial(entryID: entryID)
                    } else {
                        // LF still represents a real blank output line.
                        appendLine(remainder, stream: stream, runID: runID, logBuffer: logBuffer)
                    }
                } else if partialEntryIDs[stream] != nil {
                    // A CR or an earlier chunk exposed this as progress. Update that
                    // one entry once, then finish it; do not create a second row.
                    publishPartial(remainder, stream: stream, runID: runID, logBuffer: logBuffer)
                    if let entryID = partialEntryIDs.removeValue(forKey: stream) {
                        logBuffer.finishPartial(entryID: entryID)
                    }
                } else {
                    // Complete LF-terminated lines do not need a temporary upsert.
                    appendLine(remainder, stream: stream, runID: runID, logBuffer: logBuffer)
                }
                remainder.removeAll(keepingCapacity: true)
            } else {
                // CR is a progress update. Keep its latest text in one stream-local
                // entry until a later LF or EOF supplies the terminating newline.
                if !remainder.isEmpty {
                    publishPartial(remainder, stream: stream, runID: runID, logBuffer: logBuffer)
                }
                remainder.removeAll(keepingCapacity: true)
            }
            cursor = data.index(after: delimiter)
        }

        if remainder.count > Self.maximumIncompleteLineBytes {
            let excess = remainder.count - Self.maximumIncompleteLineBytes
            remainder = Data(remainder.suffix(Self.maximumIncompleteLineBytes))
            partialLineDroppedBytes[stream, default: 0] += excess
        }
        partialLines[stream] = remainder
        if !remainder.isEmpty {
            publishPartial(remainder, stream: stream, runID: runID, logBuffer: logBuffer)
        }
    }

    func finish(stream: RunOutputStream, runID: UUID, logBuffer: LogBuffer) {
        discardClearedPartials(in: logBuffer)
        let remainder = partialLines.removeValue(forKey: stream) ?? Data()
        let visibleCount = partialDisplayByteCount(remainder)
        let pending = remainder.dropFirst(visibleCount)
        // Already displayed bytes may have aged out. Only bytes withheld from
        // the partial preview (e.g. an incomplete UTF-8 sequence) are new at EOF.
        let finished = partialEntryIDs.removeValue(forKey: stream).map { entryID in
            logBuffer.finishPartial(entryID: entryID, replacingTextWith:
                pending.isEmpty ? nil : String(decoding: remainder, as: UTF8.self))
        } ?? false
        if !finished, !pending.isEmpty {
            appendLine(pending, stream: stream, runID: runID, logBuffer: logBuffer)
        }
        if let dropped = partialLineDroppedBytes.removeValue(forKey: stream), dropped > 0 {
            logBuffer.append(runID: runID, stream: stream, text: "[Dev Manager truncated \(dropped) bytes from an unterminated line.]\n")
        }
    }

    private func publishPartial(_ data: Data, stream: RunOutputStream, runID: UUID, logBuffer: LogBuffer) {
        let text = String(decoding: data.prefix(partialDisplayByteCount(data)), as: UTF8.self)
        guard !text.isEmpty else { return }
        let entryID = logBuffer.upsertPartial(runID: runID, stream: stream, text: text, entryID: partialEntryIDs[stream])
        partialEntryIDs[stream] = entryID
    }

    private func appendLine(_ data: Data, stream: RunOutputStream, runID: UUID, logBuffer: LogBuffer) {
        var line = String(decoding: data, as: UTF8.self)
        if line.last == "\r" { line.removeLast() }
        logBuffer.append(runID: runID, stream: stream, text: line + "\n")
    }

    private func partialDisplayByteCount(_ data: Data) -> Int {
        let bytes = Array(data)
        var trailingStart = bytes.count
        var continuationCount = 0
        while trailingStart > 0, (bytes[trailingStart - 1] & 0xC0) == 0x80 {
            continuationCount += 1; trailingStart -= 1
        }
        var validEnd = bytes.count
        if trailingStart == 0 { validEnd = 0 } else {
            let lead = bytes[trailingStart - 1]
            let expectedCount: Int
            if lead & 0x80 == 0 { expectedCount = 0 }
            else if lead & 0xE0 == 0xC0 { expectedCount = 1 }
            else if lead & 0xF0 == 0xE0 { expectedCount = 2 }
            else if lead & 0xF8 == 0xF0 { expectedCount = 3 }
            else { expectedCount = 0 }
            if expectedCount > continuationCount { validEnd = trailingStart - 1 }
            else if expectedCount < continuationCount { validEnd = trailingStart }
        }
        return validEnd
    }
}
