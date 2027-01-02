import AppKit
import MouthtypeCore
import SwiftUI
import UniformTypeIdentifiers

/// The open and save panels and the questions of the Transcribe Audio File window.
@MainActor enum FileTranscriptionPanels {
    static let contentTypes = AudioFileTypes.extensions.compactMap { UTType(filenameExtension: $0) }
    static let message = "\(AudioFileTypes.names), \(AudioFileLimits.standardSummary) each. Your originals stay unchanged."

    static func chooseFiles(queue: FileTranscriptionQueue, over window: NSWindow?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose audio or video files"
        panel.prompt = "Transcribe"
        panel.message = message
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = contentTypes
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            queue.add(panel.urls)
        }
    }

    /// Make notes. Without the model it offers the download, with its size, and makes nothing: notes are asked for again
    /// once it is here.
    static func makeNotes(queue: FileTranscriptionQueue) {
        makeNotes(queue: queue) { name, sizeMB in
            CleanupModelDownloadConfirmation.askToDownload(name: name, sizeMB: sizeMB, detail: "Meeting notes are made with it.")
        }
    }

    static func makeNotes(queue: FileTranscriptionQueue, ask: (_ name: String, _ sizeMB: Int) -> Bool) {
        guard let model = queue.notesModel, let item = queue.shown, queue.canMakeNotes(item) else { return }
        switch model.notesModelStatus {
        case .downloaded: queue.makeNotes(item.id)
        case .downloading: break
        case .missing: if ask(model.notesModelName, model.notesModelSizeMB) { model.downloadNotesModel() }
        }
    }

    /// Clear Finished, asking first when it would drop a transcript that hasn't been copied or saved.
    static func clearFinished(queue: FileTranscriptionQueue, over window: NSWindow?) {
        guard let window else { return }
        clearFinished(queue: queue) { unsaved, answer in
            clearAlert(unsaved: unsaved).beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
        }
    }

    static func clearFinished(queue: FileTranscriptionQueue, ask: (Int, @escaping @MainActor (Bool) -> Void) -> Void) {
        let finished = queue.finishedFiles
        guard finished.unsavedCount > 0 else { return queue.clear(finished) }
        ask(finished.unsavedCount) { clear in
            if clear { queue.clear(finished) }
        }
    }

    /// Takes one file off the list, asking first when its transcript hasn't been copied or saved.
    static func remove(_ id: FileTranscriptionQueue.Item.ID, queue: FileTranscriptionQueue, over window: NSWindow?) {
        guard let window else { return }
        remove(id, queue: queue) { answer in
            clearAlert(unsaved: 1).beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
        }
    }

    static func remove(_ id: FileTranscriptionQueue.Item.ID, queue: FileTranscriptionQueue, ask: (@escaping @MainActor (Bool) -> Void) -> Void) {
        guard let model = queue.items.first(where: { $0.id == id })?.model else { return }
        guard model.isUnsaved else { return queue.remove(id) }
        let revision = model.revision
        ask { remove in
            // A transcript that changed under the question isn't the one that was asked about.
            if remove, model.revision == revision { queue.remove(id) }
        }
    }

    static func clearAlert(unsaved: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = unsaved == 1 ? "Clear 1 unsaved transcript?" : "Clear \(unsaved) unsaved transcripts?"
        alert.informativeText =
            (unsaved == 1 ? "It hasn\u{2019}t" : "They haven\u{2019}t") + " been copied or saved. Clearing can\u{2019}t be undone."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Clear").hasDestructiveAction = true
        makeCancelDefault(alert)
        return alert
    }

    /// Delete meeting, which always asks first.
    static func deleteMeeting(queue: FileTranscriptionQueue, over window: NSWindow?) {
        guard let window else { return }
        deleteMeeting(queue: queue) { answer in
            deleteMeetingAlert().beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
        }
    }

    static func deleteMeeting(queue: FileTranscriptionQueue, ask: (@escaping @MainActor (Bool) -> Void) -> Void) {
        guard let item = queue.shown, queue.canDeleteMeeting(item) else { return }
        ask { delete in
            if delete { Task { await queue.deleteMeeting(item.id) } }
        }
    }

    static func deleteMeetingAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Delete this meeting?"
        alert.informativeText = "This removes the recording, transcript and notes from this Mac. You can\u{2019}t undo it."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        makeCancelDefault(alert)
        return alert
    }

    /// Asked before a run replaces notes, meeting names or unsaved transcripts.
    static func replaceAlert(_ filenames: [String], hasNotes: Bool = false, hasNames: Bool = false) -> NSAlert {
        let alert = NSAlert()
        let one = filenames.count == 1
        let names = filenames.joined(separator: ", ")
        let transcripts = "\(filenames.count) \(hasNotes || hasNames ? "" : "unsaved ")\(one ? "transcript" : "transcripts")"
        let companions = hasNotes ? "notes" : hasNames ? "speaker names" : nil
        alert.messageText = "Replace \(transcripts)\(companions.map { (one ? " and its " : " and their ") + $0 } ?? "")?"
        alert.informativeText =
            if hasNotes {
                "Running \(names) again replaces the \(one ? "transcript" : "transcripts"), including any notes and speaker names."
            } else if hasNames {
                "Running \(names) again replaces the \(one ? "transcript" : "transcripts") and speaker names."
            } else {
                "\(names) \(one ? "hasn\u{2019}t" : "haven\u{2019}t") been copied or saved. "
                    + "Running again replaces \(one ? "it" : "them"), including any speaker names."
            }
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Run again").hasDestructiveAction = true
        makeCancelDefault(alert)
        return alert
    }

    /// Asked when quitting would lose transcripts or unfinished files. At least one count is above zero.
    static func quitAlert(_ losses: FileTranscriptionQueue.QuitLosses) -> NSAlert {
        func files(_ count: Int) -> String { "\(count) \(count == 1 ? "file" : "files")" }
        var named: [String] = []
        if losses.unsaved > 0 { named.append("\(losses.unsaved) unsaved \(losses.unsaved == 1 ? "transcript" : "transcripts")") }
        if losses.unsavedNames { named.append("unsaved speaker names") }
        if losses.makingNotes { named.append("notes still being made") }
        if losses.transcribing > 0 { named.append("\(files(losses.transcribing)) still being transcribed") }
        if losses.waiting > 0 { named.append("\(files(losses.waiting)) waiting") }
        let last = named.removeLast()
        let alert = NSAlert()
        alert.messageText = "Quit with " + (named.isEmpty ? last : named.joined(separator: ", ") + " and " + last) + "?"
        let unfinished = losses.transcribing + losses.waiting
        if losses.unsaved == 0, !losses.unsavedNames, !losses.makingNotes {
            alert.informativeText =
                unfinished == 1
                ? "It won\u{2019}t be transcribed. Your original file stays unchanged."
                : "They won\u{2019}t be transcribed. Your original files stay unchanged."
        } else {
            var detail: [String] = []
            if losses.unsaved > 0 {
                detail.append(
                    losses.unsaved == 1
                        ? "Copy or save it before quitting, or it\u{2019}s lost." : "Copy or save them before quitting, or they\u{2019}re lost.")
            }
            if losses.unsavedNames { detail.append("Speaker names you haven\u{2019}t saved are lost.") }
            if losses.makingNotes { detail.append("The notes won\u{2019}t be finished.") }
            if losses.transcribing > 0, losses.waiting > 0 {
                detail.append("Unfinished files won\u{2019}t be transcribed.")
            } else if losses.transcribing > 0 {
                detail.append("The file being transcribed won\u{2019}t be finished.")
            } else if losses.waiting > 0 {
                detail.append("Waiting files won\u{2019}t be transcribed.")
            }
            alert.informativeText = detail.joined(separator: " ")
        }
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit")
        makeCancelDefault(alert)
        return alert
    }

    /// AppKit gives a button titled Cancel the Escape key and leaves the alert with no default. This makes it the default
    /// and keeps Escape, through a button that is never drawn.
    static func makeCancelDefault(_ alert: NSAlert) {
        let cancel = alert.buttons[0]
        cancel.keyEquivalent = "\r"
        alert.layout()
        let escape = NSButton(title: "", target: cancel, action: #selector(NSButton.performClick(_:)))
        escape.keyEquivalent = "\u{1b}"
        escape.frame = .zero
        escape.isTransparent = true
        escape.setAccessibilityElement(false)
        alert.window.contentView?.addSubview(escape)
    }

    /// One folder and one format for every ready transcript.
    static func saveAll(queue: FileTranscriptionQueue, over window: NSWindow?) {
        guard queue.readyItems.count > 1, let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Save all transcripts"
        panel.prompt = "Save All"
        panel.message = "Choose a folder. Nothing in it is overwritten."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        let formats = TranscriptFormat.allCases
        let popup = formatPopup(hasWords: queue.readyItems.contains { $0.model.hasWords })
        panel.accessoryView = formatRow(popup)
        panel.isAccessoryViewDisclosed = true
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let folder = panel.url else { return }
            guard let report = queue.saveAll(to: folder, as: formats[max(0, popup.indexOfSelectedItem)]).report else { return }
            let alert = NSAlert()
            alert.messageText = report.title
            alert.informativeText = report.detail
            alert.beginSheetModal(for: window)
        }
    }

    private static func formatPopup(hasWords: Bool) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.autoenablesItems = false
        for format in TranscriptFormat.allCases {
            popup.addItem(withTitle: format.title)
            popup.lastItem?.isEnabled = format == .text || hasWords
        }
        return popup
    }

    private static func formatRow(_ popup: NSPopUpButton) -> NSStackView {
        let row = NSStackView(views: [NSTextField(labelWithString: "Format:"), popup])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        return row
    }

    static func saveText(model: FileTranscriptionModel, over window: NSWindow?) {
        // Taken now, so the save still works if the queue reaches this file while the panel is open.
        guard let snapshot = model.snapshot(), let window else { return }
        let panel = NSSavePanel()
        panel.title = "Save transcript"
        panel.allowsOtherFileTypes = false
        let sourceName = (snapshot.filename as NSString).deletingPathExtension
        var opened = false
        let formats = TranscriptFormat.allCases
        let popup = formatPopup(hasWords: snapshot.hasWords)
        func apply(_ format: TranscriptFormat) {
            let type = format == .text ? UTType.utf8PlainText : UTType(filenameExtension: format.fileExtension)
            panel.allowedContentTypes = type.map { [$0] } ?? []
            // The panel opens on the source name. Later format changes keep what the user typed and swap the extension.
            let baseName = opened ? (panel.nameFieldStringValue as NSString).deletingPathExtension : sourceName
            opened = true
            panel.nameFieldStringValue = baseName + "." + format.fileExtension
        }
        let picker = FormatPicker(popup: popup, formats: formats, apply: apply)
        popup.target = picker
        popup.action = #selector(FormatPicker.changed)
        panel.accessoryView = formatRow(popup)
        apply(.text)
        panel.beginSheetModal(for: window) { response in
            withExtendedLifetime(picker) {}
            guard response == .OK, let url = panel.url else { return }
            do { try model.save(snapshot, to: url, as: formats[max(0, popup.indexOfSelectedItem)]) } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn't save the transcript"
                alert.informativeText = error.localizedDescription
                alert.beginSheetModal(for: window)
            }
        }
    }
}

/// Target for the save panel's format popup.
@MainActor private final class FormatPicker: NSObject {
    let popup: NSPopUpButton
    let formats: [TranscriptFormat]
    let apply: (TranscriptFormat) -> Void
    init(popup: NSPopUpButton, formats: [TranscriptFormat], apply: @escaping (TranscriptFormat) -> Void) {
        self.popup = popup
        self.formats = formats
        self.apply = apply
    }
    @objc func changed() { apply(formats[max(0, popup.indexOfSelectedItem)]) }
}

/// The Transcribe Audio File window content: header, a row for the shown file with its status chip, the list once there
/// are two or more files, the raw transcript card, then Copy and Save.
struct FileTranscriptionView: View {
    static let size = NSSize(width: 720, height: 540)
    static let minimumSize = NSSize(width: 600, height: 460)
    static let summary = "\(AudioFileTypes.names), \(AudioFileLimits.standardSummary) each. Drop files here or choose them. Your originals stay unchanged."

    let queue: FileTranscriptionQueue
    var choose: () -> Void
    var save: () -> Void
    var saveAll: () -> Void
    var clearFinished: () -> Void
    var remove: (FileTranscriptionQueue.Item.ID) -> Void = { _ in }
    var makeNotes: () -> Void = {}
    var deleteMeeting: () -> Void = {}

    private var model: FileTranscriptionModel? { queue.shown?.model }
    /// With one file the window has no list.
    private var listed: Bool { queue.items.count > 1 }
    private var busy: Bool { model?.isBusy == true }
    private var hasResult: Bool { model?.hasResult == true }

    var body: some View {
        VStack(alignment: .leading, spacing: listed ? 10 : 16) {
            // The list needs the height the summary takes.
            DesignPageHeader(
                title: "Transcribe a file",
                summary: listed ? nil : Self.summary,
                titleSize: 26)
            fileCard
            speakersRow
            // The list takes its rows before the transcript takes the rest.
            if listed { FileTranscriptionList(queue: queue, clearFinished: clearFinished, remove: remove).layoutPriority(1) }
            transcriptCard
            HStack(spacing: 8) {
                Button("Copy") { model?.copy() }.buttonStyle(.designSecondary)
                    .disabled(!hasResult || busy).accessibilityLabel("Copy transcript").accessibilityIdentifier("file-copy")
                Button("Save\u{2026}", action: save).buttonStyle(.designSecondary)
                    .disabled(!hasResult || busy).accessibilityLabel("Save transcript").accessibilityIdentifier("file-save")
                if offersNotes {
                    // The longest label here. Without its own width it wraps while the line after the buttons still has room to give up.
                    Button(notesButtonTitle, action: makeNotes)
                        .buttonStyle(.designSecondary).fixedSize().disabled(!canAskForNotes).accessibilityIdentifier("file-make-notes")
                }
                if queue.readyItems.count > 1 {
                    Button("Save all\u{2026}", action: saveAll).buttonStyle(.designSecondary)
                        .accessibilityLabel("Save all transcripts").accessibilityIdentifier("file-save-all")
                }
                if listed || queue.isBusy {
                    Button("Add files\u{2026}", action: choose).buttonStyle(.designSecondary)
                        .accessibilityLabel("Add audio or video files").accessibilityIdentifier("file-add")
                }
                Spacer(minLength: 8)
                // Short where the buttons leave no room for the whole line, so it never adds height.
                ViewThatFits(in: .horizontal) {
                    Text("On your Mac \u{00B7} Nothing is pasted automatically").font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2).fixedSize()
                    Text("On your Mac").font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2).fixedSize()
                }
            }
        }
        .padding(.horizontal, 28).padding(.top, 40).padding(.bottom, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DesignPalette.bg)
        .font(DesignFont.sans(DesignFont.body))
        .foregroundStyle(DesignPalette.ink)
        .tint(SettingsTheme.control)
        .dropDestination(for: URL.self) { urls, _ in queue.add(urls) }
        // The sheet stays with the file and transcript it was opened for. The queue holds it, so quit and update can see it.
        .sheet(item: Bindable(queue).openNaming) { draft in SpeakerNamesSheet(queue: queue, naming: draft) { queue.openNaming = nil } }
    }

    // MARK: File row

    private var fileCard: some View {
        VStack(spacing: 0) {
            // A long name doesn't fit on one line, so two buttons stack to leave it more width.
            ViewThatFits(in: .horizontal) {
                fileRow(stacked: false)
                fileRow(stacked: true)
            }
            if model?.state == .downloadingSpeakerModel, let progress = model?.speakerModelProgress {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress.fraction).progressViewStyle(.linear).tint(DesignPalette.accentMark)
                        .accessibilityLabel("Downloading the speaker model").accessibilityIdentifier("file-speaker-download")
                    Text("Downloading the speaker model \u{00B7} \(ModelDownloadFormat.caption(progress))")
                        .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2)
                }.padding(.horizontal, 16).padding(.bottom, listed ? 8 : 12)
            } else if busy {
                ProgressView().progressViewStyle(.linear).tint(DesignPalette.accentMark)
                    .padding(.horizontal, 16).padding(.bottom, listed ? 8 : 12).accessibilityLabel("Transcribing")
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
    }

    private func fileRow(stacked: Bool) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "music.note").font(.system(size: 16, weight: .medium)).foregroundStyle(DesignPalette.accentText)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.c1)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                FileTranscriptionName(filename: model?.filename)
                Text(detail).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            // With two or more files each row of the list carries its status.
            if !listed, let model { chip(model) }
            // Only a window with one file ever has more than one.
            if stacked, !listed {
                VStack(alignment: .trailing, spacing: 6) { cardButtons(sameWidth: true) }.fixedSize(horizontal: true, vertical: false)
            } else {
                cardButtons(sameWidth: false)
            }
        }.padding(.horizontal, 16).padding(.vertical, listed ? 8 : 12)
    }

    /// With `sameWidth`, Choose another and Delete meeting fill their column, so one stacked on the other lines up.
    @ViewBuilder private func cardButtons(sameWidth: Bool) -> some View {
        if let item = queue.shown {
            if item.model.isBusy {
                Button("Cancel", action: queue.cancel).buttonStyle(.designSecondary)
                    .disabled(item.model.state == .cancelling).accessibilityLabel("Cancel transcription").accessibilityIdentifier("file-cancel")
            } else {
                if item.canRetry {
                    Button("Try again") { queue.retry(item.id) }.buttonStyle(.designSecondary).accessibilityIdentifier("file-retry")
                }
                if queue.canRunAgain(item) {
                    Button("Run again") { queue.retry(item.id) }.buttonStyle(.designSecondary).accessibilityIdentifier("file-run-again")
                }
                if !listed, queue.canResume {
                    Button("Resume", action: queue.resume).buttonStyle(.designPrimary)
                        .accessibilityLabel("Resume transcribing").accessibilityIdentifier("file-resume")
                }
                if !listed, !queue.isBusy {
                    Button(action: choose) { Text("Choose another\u{2026}").frame(maxWidth: sameWidth ? .infinity : nil) }.buttonStyle(.designSecondary)
                        .accessibilityLabel("Choose another file").accessibilityIdentifier("file-choose")
                }
                if queue.canDeleteMeeting(item) {
                    Button(action: deleteMeeting) { Text("Delete meeting\u{2026}").frame(maxWidth: sameWidth ? .infinity : nil) }.buttonStyle(.designSecondary)
                        .accessibilityIdentifier("file-delete-meeting")
                }
                // The list has a remove button on each row. A single waiting file has no row.
                if !listed, item.model.state == .idle {
                    Button("Remove") { remove(item.id) }.buttonStyle(.designSecondary)
                        .accessibilityLabel("Remove \(item.model.filename)").accessibilityIdentifier("file-remove")
                }
            }
        } else {
            Button("Choose files\u{2026}", action: choose).buttonStyle(.designPrimary)
                .accessibilityLabel("Choose audio or video files").accessibilityIdentifier("file-choose")
        }
    }

    /// The box as it shows for the file on screen. One that always identifies speakers leaves the saved choice alone.
    var speakersBox: (isOn: Bool, isDisabled: Bool, help: String) {
        let always = queue.shown?.alwaysIdentifiesSpeakers == true
        return (always || queue.identifySpeakers, always || queue.isBusy, always ? "Always on for meeting recordings." : "")
    }

    private var speakersRow: some View {
        HStack(spacing: 10) {
            Toggle("Identify speakers", isOn: Binding(get: { speakersBox.isOn }, set: { queue.setIdentifySpeakers($0) }))
                .toggleStyle(.checkbox).font(DesignFont.sans(DesignFont.body)).fixedSize().disabled(speakersBox.isDisabled)
                .help(speakersBox.help).accessibilityIdentifier("file-speakers")
            Text("Labels who is talking. The first time, it downloads a \(ModelDownloadFormat.size(FluidSpeakerDiarizer.downloadBytes)) model.")
                .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var detail: String {
        guard let model else { return "Pick or drop one or more audio or video files." }
        let parts = [model.duration.map(Self.durationText), model.fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }]
        let text = parts.compactMap { $0 }.joined(separator: " \u{00B7} ")
        if !text.isEmpty { return text }
        return model.state == .failed ? "Not transcribed." : "Length shows when it finishes."
    }

    static func durationText(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded()))
        return whole >= 60 ? "\(whole / 60) min \(whole % 60) s" : "\(whole) s"
    }

    private func chip(_ model: FileTranscriptionModel) -> some View {
        let tone = Self.tone(model.state)
        return HStack(spacing: 6) {
            Circle().fill(tone.dot).frame(width: 6, height: 6)
            Text(model.statusText)
        }
        .font(DesignFont.mono(DesignFont.eyebrow)).tracking(0.8).textCase(.uppercase).foregroundStyle(tone.text)
        .fixedSize().accessibilityElement(children: .combine).accessibilityIdentifier("file-status")
    }

    /// The status colours, shared with the list.
    static func tone(_ state: FileTranscriptionModel.State) -> (dot: Color, text: Color) {
        switch state {
        case .finished, .preparing, .downloadingSpeakerModel, .transcribing, .identifyingSpeakers: (DesignPalette.accentMark, DesignPalette.accentText)
        case .failed: (DesignPalette.danger, DesignPalette.danger)
        case .idle, .cancelling, .empty, .cancelled: (DesignPalette.ink3, DesignPalette.ink3)
        }
    }

    // MARK: Transcript

    private var transcriptCard: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(wordsTitle).designEyebrow().accessibilityIdentifier("file-count")
                Spacer(minLength: 8)
                if let rawLabel { Text(rawLabel).designEyebrow().tracking(0.8) }
                if named, let item = queue.shown {
                    Button("Name speakers") { queue.openNaming = queue.speakerNaming(item.id) }.buttonStyle(.designSecondary).fixedSize()
                        .disabled(!item.model.canNameSpeakers).accessibilityIdentifier("file-name-speakers")
                        .padding(.leading, 4)
                }
            }
            // The button is taller than the line, so the header gives up padding rather than the transcript losing height.
            .padding(.leading, 16).padding(.trailing, named ? 8 : 16).padding(.vertical, named ? 4 : 10)
            DesignHairline()
            if offersNotes { notesStatus }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach([queue.unlistedNote, queue.shown?.note].compactMap { $0 }, id: \.self) { note in
                        noticeText(note, failed: false).accessibilityIdentifier("file-note")
                    }
                    if let reason = queue.pauseReason {
                        noticeText(reason, failed: false).accessibilityIdentifier("file-paused-reason")
                    }
                    if let notice {
                        noticeText(notice.text, failed: notice.failed).accessibilityIdentifier("file-notice")
                    }
                    if let model, let notes = model.notes { notesSection(notes) }
                    if let transcriptHeading { Text(transcriptHeading).designEyebrow() }
                    if let model, model.hasResult {
                        Text(model.text).font(DesignFont.sans(DesignFont.body)).lineSpacing(3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("file-result")
                    } else if notice == nil {
                        Text(placeholder)
                            .font(DesignFont.sans(DesignFont.body)).foregroundStyle(DesignPalette.ink3)
                            .accessibilityIdentifier("file-result")
                    }
                }.frame(maxWidth: .infinity, alignment: .topLeading).padding(.horizontal, 16).padding(.vertical, 14)
            }
            // Each file opens at the top of its own transcript.
            .id(queue.shown?.id)
        }
        // The speaker model download makes the file card taller, and there's only the placeholder to show then, so the card
        // gives up height to keep the page inside the minimum window.
        .frame(minHeight: model?.state == .downloadingSpeakerModel ? 78 : 100, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
    }

    // MARK: Meeting notes

    private var offersNotes: Bool { queue.notesModel != nil && queue.shown?.isMeeting == true && hasResult }

    /// Says when the button would replace notes, and ends with an ellipsis when it asks about the download first.
    var notesButtonTitle: String {
        let title = model?.notes == nil ? "Make notes" : "Make notes again"
        guard let notesModel = queue.notesModel, isMissing(notesModel.notesModelStatus) else { return title }
        return title + "\u{2026}"
    }

    private var canAskForNotes: Bool {
        guard let item = queue.shown, queue.canMakeNotes(item) else { return false }
        if case .downloading = queue.notesModel?.notesModelStatus { return false }
        return true
    }

    private func isMissing(_ status: NotesModelStatus) -> Bool {
        if case .missing = status { true } else { false }
    }

    /// What is happening to the notes, or why there are none. It stays put while the transcript scrolls under it.
    @ViewBuilder private var notesStatus: some View {
        if let notesModel = queue.notesModel, let model {
            if let progress = model.notesProgress {
                notesRow(progress.text, identifier: "file-notes-progress") { model.cancelNotes() }
            } else {
                switch notesModel.notesModelStatus {
                case let .downloading(fraction):
                    notesRow("Downloading \(notesModel.notesModelName) \u{00B7} \(Int(fraction * 100))%", identifier: "file-notes-download") {
                        notesModel.cancelNotesModelDownload()
                    }
                case let .missing(failure):
                    let size = ModelDownloadFormat.size(Int64(notesModel.notesModelSizeMB) * 1_000_000)
                    notesRow(
                        failure.map { "The download failed: \($0)" } ?? "Notes need the Thorough model, a \(size) download.",
                        failed: failure != nil, identifier: "file-notes-missing")
                case .downloaded:
                    if let message = model.notesMessage { notesRow(message, identifier: "file-notes-message") }
                }
            }
        }
    }

    private func notesRow(_ text: String, failed: Bool = false, identifier: String, cancel: (() -> Void)? = nil) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                noticeText(text, failed: failed).accessibilityIdentifier(identifier)
                Spacer(minLength: 8)
                if let cancel {
                    Button("Cancel", action: cancel).buttonStyle(.designSecondary).accessibilityIdentifier("\(identifier)-cancel")
                }
            }.padding(.horizontal, 16).padding(.vertical, 6)
            DesignHairline()
        }
    }

    /// The model's words, always as plain text: nothing in them is a link or Markdown.
    private func notesSection(_ notes: MeetingNotes) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Summary").designEyebrow()
            Text(verbatim: notes.summary)
            Text("Action items").designEyebrow().padding(.top, 4)
            if notes.actionItems.isEmpty {
                Text(MeetingNotes.noActionItems)
            } else {
                ForEach(Array(notes.actionItems.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\u{2022}").accessibilityHidden(true)
                        Text(verbatim: item)
                    }
                }
            }
            Text("Made on this Mac from the transcript. Check it before you rely on it.")
                .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2)
            DesignHairline().padding(.vertical, 4)
        }
        .font(DesignFont.sans(DesignFont.body)).lineSpacing(3).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("file-notes")
    }

    /// Says the card's text is as it was heard, which the notes above it are not.
    var rawLabel: String? { hasResult && model?.notes == nil ? "Raw \u{00B7} No cleanup" : nil }

    /// Where the transcript starts under the notes. Without notes it starts the card and needs no heading.
    var transcriptHeading: String? { model?.notes == nil ? nil : "Transcript" }

    /// Whether the shown transcript has speakers to name.
    private var named: Bool { model?.speakerTurns.isEmpty == false }

    /// The card's header. The count is the transcript's, also when notes come first in the card.
    var wordsTitle: String {
        guard let model, model.hasResult else { return "Transcript" }
        let count = "\(model.wordCount.formatted()) \(model.wordCount == 1 ? "word" : "words")"
        return model.notes == nil ? "Transcript \u{00B7} \(count)" : "Notes \u{00B7} Transcript, \(count)"
    }

    private func noticeText(_ text: String, failed: Bool) -> some View {
        Text(text).font(DesignFont.sans(DesignFont.detail)).foregroundStyle(failed ? DesignPalette.danger : DesignPalette.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var placeholder: String {
        guard let model else { return "Your transcript appears here." }
        if model.isBusy { return "Your transcript appears here when it\u{2019}s done. Dictation waits until then." }
        return queue.isPaused ? "This file is waiting. Resume to transcribe it." : "This file is waiting for its turn."
    }

    private var notice: (text: String, failed: Bool)? {
        guard let model else { return nil }
        // Says why there is still text under a run that didn't complete.
        let earlier = model.hasResult ? " The earlier transcript is below." : ""
        switch model.state {
        case .cancelling: return ("Cancelling. Waiting for current work to finish\u{2026}", false)
        case .empty: return ("No speech found in \(model.filename).", false)
        case .cancelled: return ("Cancelled. Your original file is unchanged." + earlier, false)
        case .failed:
            let reason = model.errorMessage ?? "The file could not be transcribed. Your original is unchanged."
            return ("Couldn\u{2019}t transcribe \(model.filename). " + reason + earlier, true)
        case .finished: return model.speakerNotice.map { ($0, false) }
        case .idle, .preparing, .downloadingSpeakerModel, .transcribing, .identifyingSpeakers: return nil
        }
    }
}

/// The shown file's name on one line. A long one loses its middle, and the tooltip has all of it.
struct FileTranscriptionName: View {
    let filename: String?

    var body: some View {
        Text(filename ?? "No file chosen")
            .font(DesignFont.sans(DesignFont.body, .medium)).foregroundStyle(filename == nil ? DesignPalette.ink2 : DesignPalette.ink)
            .lineLimit(1).truncationMode(.middle).help(filename ?? "")
    }
}
