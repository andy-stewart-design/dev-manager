import AppKit
import SwiftUI

/// Window-local reading positions. A nil anchor means follow the tail.
@MainActor
final class ProjectOutputPositions {
    struct Anchor {
        let entryID: UUID
        let offset: Int
        let verticalOffset: CGFloat
    }

    final class Position {
        var anchor: Anchor?
        var clearGeneration = 0
    }

    private var positions: [UUID: Position] = [:]

    func position(for projectID: UUID) -> Position {
        if let position = positions[projectID] { return position }
        let position = Position()
        positions[projectID] = position
        return position
    }

    func retain(_ projectIDs: Set<UUID>) {
        positions = positions.filter { projectIDs.contains($0.key) }
    }
}

struct ProjectOutputSection: View {
    let buffer: LogBuffer
    let position: ProjectOutputPositions.Position
    let state: RunState?
    let terminalInput: ProvisioningTerminalInput?

    var body: some View {
        // Subscribe even when the text view isn't mounted yet.
        let revision = buffer.revision
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if buffer.isEmpty {
                        Text("")
                    } else {
                        OutputTextView(buffer: buffer, revision: revision, position: position)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 280, alignment: .top)
                if let terminalInput {
                    InstallPromptInput(input: terminalInput)
                        .id(ObjectIdentifier(terminalInput))
                }
                if let cleanupError = state?.cleanupError {
                    Label(cleanupError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        } header: {
            HStack {
                Text("Output")
                Spacer()
                Button("Clear") {
                    position.anchor = nil
                    buffer.clear()
                }
                .buttonStyle(.borderless)
                .disabled(buffer.isEmpty)
                .accessibilityLabel("Clear output")
            }
        }
    }
}

/// Input belongs to one install, never to the next operation in this view.
private struct InstallPromptInput: View {
    let input: ProvisioningTerminalInput
    @State private var answer = ""
    @State private var pending = Data()
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                SecureField("Reply to an install prompt", text: $answer)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                Button("Send", action: submit)
                    .help("Send your reply and press Return, or send an empty reply to accept the default.")
                arrow("up", key: "A")
                arrow("down", key: "B")
                arrow("left", key: "D")
                arrow("right", key: "C")
                Button("Space") { send(" ") }
                Button("EOF") { send("\u{04}") }
                    .help("Send Control-D to the install process.")
            }
            .buttonStyle(.bordered)
            .disabled(!pending.isEmpty)
            if failed {
                Text("Couldn’t send the full reply. Check Output before trying again.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: pending.isEmpty) {
            guard !pending.isEmpty else { return }
            let deadline = ContinuousClock.now + .seconds(2)
            while !pending.isEmpty, !Task.isCancelled {
                let count = input.send(pending)
                pending = Data(pending.dropFirst(count))
                if pending.isEmpty { return }
                guard ContinuousClock.now < deadline else {
                    failed = true
                    pending = Data()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private func arrow(_ direction: String, key: String) -> some View {
        Button { send("\u{1b}[" + key) } label: { Image(systemName: "arrow." + direction) }
            .accessibilityLabel("Send " + direction + " arrow")
    }

    private func submit() {
        send(answer + "\r")
        answer = ""
    }

    private func send(_ reply: String) {
        guard pending.isEmpty else { return }
        failed = false
        pending = Data(reply.utf8)
    }
}

/// Keep one selectable text document, rather than laying out a view for each line.
private struct OutputTextView: NSViewRepresentable {
    let buffer: LogBuffer
    let revision: Int
    let position: ProjectOutputPositions.Position

    func makeNSView(context: Context) -> OutputScrollView {
        OutputScrollView(position: position)
    }

    func updateNSView(_ view: OutputScrollView, context: Context) {
        view.update(buffer: buffer, revision: revision)
    }
}

private final class OutputScrollView: NSScrollView {
    private let position: ProjectOutputPositions.Position
    private let textColor = NSColor.secondaryLabelColor
    private let output = NSTextView(frame: .zero)
    private let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    private var revision: Int?
    private var entries: [RunLogEntry] = []
    private var starts: [Int] = []
    private var restoring = false

    init(position: ProjectOutputPositions.Position) {
        self.position = position
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        output.drawsBackground = false
        output.isEditable = false
        output.isSelectable = true
        output.isRichText = false
        output.font = font
        output.textColor = textColor
        output.textContainerInset = .zero
        output.textContainer?.lineFragmentPadding = 0
        output.textContainer?.widthTracksTextView = true
        output.isVerticallyResizable = true
        output.autoresizingMask = [.width]
        output.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        output.setAccessibilityLabel("Project output")
        documentView = output
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(rememberPosition),
                                               name: NSView.boundsDidChangeNotification, object: contentView)
    }

    required init?(coder: NSCoder) { nil }

    func update(buffer: LogBuffer, revision: Int) {
        guard self.revision != revision else { return }
        self.revision = revision
        if position.clearGeneration != buffer.clearGeneration {
            position.clearGeneration = buffer.clearGeneration
            position.anchor = nil
        }
        let next = buffer.entries
        // Leave the unchanged prefix intact on ordinary appends, including selection.
        let prefix = zip(entries, next).prefix { $0.0 == $0.1 }.count
        guard prefix != entries.count || prefix != next.count else { return }
        let start = prefix < starts.count ? starts[prefix] : (output.string as NSString).length
        starts.removeSubrange(prefix...)
        var suffix = ""
        var offset = start
        var needsNewline = prefix > 0 && !next[prefix - 1].text.hasSuffix("\n")
        for entry in next.dropFirst(prefix) {
            starts.append(offset)
            if needsNewline {
                suffix += "\n"
                offset += 1
            }
            suffix += entry.text
            offset += entry.text.utf16.count
            needsNewline = !entry.text.hasSuffix("\n")
        }
        entries = next
        restoring = true
        let storage = output.textStorage!
        let selection = output.selectedRange()
        storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start),
                                  with: NSAttributedString(string: suffix, attributes: [.font: font, .foregroundColor: textColor]))
        if NSMaxRange(selection) <= start { output.setSelectedRange(selection) }
        restoring = false
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        let wasRestoring = restoring
        restoring = true
        defer { restoring = wasRestoring }
        super.layout()
        guard contentSize.width > 0, contentSize.height > 0,
              let manager = output.layoutManager, let container = output.textContainer else { return }
        output.setFrameSize(NSSize(width: contentSize.width, height: output.frame.height))
        manager.ensureLayout(for: container)
        let height = max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
        output.setFrameSize(NSSize(width: contentSize.width, height: max(height, contentSize.height)))
        let bottom = max(0, output.frame.height - contentView.bounds.height)
        let y: CGFloat
        if let anchor = position.anchor {
            let index = entries.firstIndex { $0.id == anchor.entryID }
            if let index, manager.numberOfGlyphs > 0 {
                let end = index + 1 < starts.count ? starts[index + 1] : (output.string as NSString).length
                let character = min(starts[index] + anchor.offset, end - 1)
                let glyph = manager.glyphIndexForCharacter(at: character)
                y = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + anchor.verticalOffset
            } else {
                // The line being read has aged out. Stay at the oldest retained text.
                y = 0
            }
        } else {
            y = bottom
        }
        contentView.scroll(to: NSPoint(x: 0, y: min(bottom, max(0, y))))
        reflectScrolledClipView(contentView)
    }

    @objc private func rememberPosition() {
        guard !restoring, contentView.bounds.height > 0 else { return }
        let bounds = contentView.bounds
        if bounds.maxY >= output.frame.height - 2 {
            position.anchor = nil
            return
        }
        guard let manager = output.layoutManager, let container = output.textContainer,
              manager.numberOfGlyphs > 0 else { return }
        let glyph = manager.glyphIndex(for: NSPoint(x: 0, y: bounds.minY), in: container)
        let character = manager.characterIndexForGlyph(at: glyph)
        guard let index = starts.lastIndex(where: { $0 <= character }) else { return }
        let lineY = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        position.anchor = .init(entryID: entries[index].id, offset: character - starts[index],
                                verticalOffset: bounds.minY - lineY)
    }
}
