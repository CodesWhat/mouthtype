import SwiftUI

/// The files in the queue, shown once there are two or more: up to four and a half rows, then it scrolls. A click or the arrow keys
/// picks the file the window shows.
struct FileTranscriptionList: View {
    nonisolated static let rowHeight: CGFloat = 28
    nonisolated static let visibleRows: CGFloat = 4.5

    /// How tall the rows are for `count` files with `available` points to use. Every file when they fit, else whole rows
    /// and half of the next one, so a list with more to scroll to never ends on a row edge. Never under a row and a half.
    nonisolated static func rowsHeight(count: Int, available: CGFloat) -> CGFloat {
        let all = CGFloat(count) * rowHeight
        let most = min(all, visibleRows * rowHeight)
        if available >= most { return most }
        let whole = ((available / rowHeight) - 0.5).rounded(.down)
        return min(all, (max(1, whole) + 0.5) * rowHeight)
    }

    let queue: FileTranscriptionQueue
    var clearFinished: () -> Void
    var remove: (FileTranscriptionQueue.Item.ID) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            DesignHairline()
            rows
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("\(queue.items.count) files" + (queue.isPaused ? " \u{00B7} Paused" : "")).designEyebrow()
                .accessibilityIdentifier("file-queue-title")
            Spacer(minLength: 8)
            // The file card cancels the file it shows, so this is for when another row is picked.
            if let running = queue.runningID, running != queue.shown?.id {
                Button("Cancel current", action: queue.cancel).buttonStyle(.designSecondary)
                    .accessibilityLabel("Cancel the file being transcribed").accessibilityIdentifier("file-cancel-current")
            }
            if queue.canResume {
                Button("Resume", action: queue.resume).buttonStyle(.designPrimary)
                    .accessibilityLabel("Resume transcribing").accessibilityIdentifier("file-resume")
            } else if queue.canPause {
                Button("Pause", action: queue.pause).buttonStyle(.designSecondary)
                    .accessibilityLabel("Pause after this file").help("Pause after this file").accessibilityIdentifier("file-pause")
            }
            if queue.canClearFinished {
                Button("Clear finished", action: clearFinished).buttonStyle(.designSecondary).accessibilityIdentifier("file-clear")
            }
        }
        .frame(minHeight: 28).padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 4)
    }

    private var rows: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(queue.items) { item in
                        // Scrolled to, a row brings half of the one under it, so the list doesn't end on a row edge.
                        row(item).overlay(alignment: .top) {
                            Color.clear.frame(height: Self.rowHeight * 1.5).allowsHitTesting(false).accessibilityHidden(true)
                                .id("peek-\(item.id)")
                        }
                    }
                }
            }
            .focusable()
            .focused($focused)
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            .accessibilityElement(children: .contain).accessibilityLabel("Files")
            // No animation, so there is nothing for Reduce Motion to turn off.
            .onChange(of: queue.shown?.id, initial: true) { _, id in if let id { proxy.scrollTo("peek-\(id)") } }
        }
        // A short window shows fewer, down to a row and a half during the speaker model download at the minimum size.
        .modifier(RowsHeight(count: queue.items.count))
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        queue.moveSelection(by: offset)
        return .handled
    }

    private func row(_ item: FileTranscriptionQueue.Item) -> some View {
        let selected = item.id == queue.shown?.id
        let tone = FileTranscriptionView.tone(item.model.state)
        return HStack(spacing: 8) {
            Button {
                queue.select(item.id)
                focused = true
            } label: {
                HStack(spacing: 12) {
                    Text(item.model.filename).font(DesignFont.sans(DesignFont.detail, selected ? .medium : .regular))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        Circle().fill(tone.dot).frame(width: 6, height: 6)
                        Text(item.model.statusText).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(tone.text)
                    }.fixedSize()
                }
                .frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.model.filename), \(item.model.statusText)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(item.model.filename)
            Button {
                remove(item.id)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(DesignPalette.ink2)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Remove \(item.model.filename)").help("Remove from the list")
        }
        .padding(.leading, 16).padding(.trailing, 11)
        .frame(height: Self.rowHeight)
        .background(selected ? DesignPalette.sel : .clear)
    }
}

/// Sizes the list to `FileTranscriptionList.rowsHeight` of whatever height it is offered.
private struct RowsHeight: ViewModifier {
    let count: Int

    func body(content: Content) -> some View { Rows(count: count) { content } }

    private struct Rows: Layout {
        let count: Int

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let height = FileTranscriptionList.rowsHeight(count: count, available: proposal.height ?? .infinity)
            let width = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: height)).width ?? 0
            return CGSize(width: width, height: height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}
