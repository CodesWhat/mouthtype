import AppKit
import AVFoundation
import MouthtypeCore
import SwiftUI

struct SetupView: View {
    @Bindable var model: SetupModel
    var actions: SetupActions
    /// Where the card ended up, for the layout tests.
    var onCardFrame: (CGRect) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let headerHeight: CGFloat = 45
    static let cardWidth: CGFloat = 560
    /// Setup's text sizes, a step up from the app's, as drawn.
    static let bodySize: CGFloat = 14.5
    static let noteSize: CGFloat = 13
    /// The room above the card. It depends only on the window's height, so the card stays in one place from step to step,
    /// and is smaller on a short window so the tallest card, the models, still fits.
    struct TitleArea: Equatable {
        var back: CGFloat
        var top: CGFloat
        var height: CGFloat

        static let regular = TitleArea(back: 51, top: 103, height: 150)
        static let compact = TitleArea(back: 20, top: 52, height: 100)

        /// `height` is what the window has under the header.
        static func fitting(_ height: CGFloat) -> TitleArea { height < 700 ? compact : regular }
    }

    private var step: SetupStep { model.step }

    var body: some View {
        VStack(spacing: 0) {
            header
            if step == .welcome { welcome } else { page }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DesignPalette.bg)
        .ignoresSafeArea()
        .font(DesignFont.sans(Self.bodySize))
        .foregroundStyle(DesignPalette.ink)
        .tint(DesignPalette.accentMark)
        .coordinateSpace(.named("setup"))
        .onChange(of: liveKey, initial: true) { model.settle() }
    }

    private var liveKey: String {
        let readiness = model.readiness
        return "\(step.rawValue) \(readiness.isMet(.microphone)) \(readiness.isMet(.accessibility)) \(model.diagnostics.accessibilityGranted) \(model.resultLine ?? "")"
    }

    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            WindowDragStrip()
            HStack(spacing: 22) {
                ForEach(SetupStep.groups, id: \.self) { group in
                    if group != SetupStep.groups.first {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                            .foregroundStyle(DesignPalette.ink2).accessibilityHidden(true)
                    }
                    Text(group).font(DesignFont.sans(14, group == step.group ? .semibold : .regular))
                        .foregroundStyle(group == step.group ? DesignPalette.ink : DesignPalette.ink2)
                        .anchorPreference(key: SetupProgressAnchor.self, value: .bounds) { group == step.group ? $0 : nil }
                }
            }
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(step.group), step \(step.rawValue + 1) of \(SetupStep.allCases.count)")
            .accessibilityIdentifier("setup-progress")
            DesignHairline()
        }
        .frame(height: Self.headerHeight)
        .overlayPreferenceValue(SetupProgressAnchor.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    Rectangle().fill(DesignPalette.accent)
                        .overlay(alignment: .bottom) { Rectangle().fill(DesignPalette.accentMark).frame(height: 1) }
                        .frame(width: proxy[anchor].midX, height: 3)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .background(DesignPalette.surface)
    }

    // MARK: Welcome

    private var welcome: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                VStack(spacing: 14) {
                    SetupLips()
                    Text(model.title).font(DesignFont.serif(34)).accessibilityAddTraits(.isHeader)
                    Text(model.detail).font(DesignFont.sans(15)).foregroundStyle(DesignPalette.ink2)
                    Button(action: model.advance) { Text("Set up Mouthtype").frame(maxWidth: 329) }
                        .buttonStyle(SetupButtonStyle(kind: .primary, height: 40))
                        .keyboardShortcut(.defaultAction)
                        .padding(.top, 14)
                        .accessibilityIdentifier("setup-welcome")
                    later
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .frame(width: proxy.size.width * 0.43)
                .frame(maxHeight: .infinity)
                .background(DesignPalette.surface)
                welcomePicture.frame(maxWidth: .infinity, maxHeight: .infinity).background(DesignPalette.c0)
            }
        }
    }

    /// A still picture of dictating into a note.
    private var welcomePicture: some View {
        VStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { _ in Circle().fill(DesignPalette.track).frame(width: 10, height: 10) }
                    Text("Untitled").foregroundStyle(DesignPalette.ink2).padding(.leading, 8)
                }
                .frame(height: 40)
                // The bar after the last word is the text cursor.
                Text(
                    "Notes for Thursday. We ship the new setup flow first, then look at the history search.\(Text("\u{2009}\u{258F}").foregroundStyle(DesignPalette.accentMark))"
                )
                .font(DesignFont.sans(17)).lineSpacing(6).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.top, 3)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 14).padding(.bottom, 30)
            .frame(maxWidth: 500, minHeight: 270, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12).fill(DesignPalette.surface).shadow(color: .black.opacity(0.1), radius: 17, y: 12))
            .accessibilityHidden(true)
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    HStack(spacing: 3) {
                        ForEach(Array([8.0, 10, 14, 18, 22, 20, 16, 14, 16, 8].enumerated()), id: \.offset) { _, height in
                            Capsule().fill(Color.white).frame(width: 4, height: height)
                        }
                    }
                    .frame(width: 86, height: 42)
                    .background(Capsule().fill(Color(white: 0.11)).shadow(color: .black.opacity(0.3), radius: 6, y: 4))
                    Image(systemName: "pause.fill").font(.system(size: 16, weight: .bold)).foregroundStyle(Color.white)
                        .frame(width: 42, height: 42)
                        .background(Circle().fill(Color(white: 0.11)))
                }
                .padding(.vertical, 23)
                .accessibilityHidden(true)
                welcomeSentence
            }
        }
        .padding(24)
    }

    @ViewBuilder private var welcomeSentence: some View {
        let before = model.holdsToTalk ? "Hold" : "Press"
        let sentence = shortcutSentence(before: before, after: model.welcomeEnding, size: 14)
        if model.diagnostics.copyOnly {
            // The longer ending and a long shortcut don't fit one line, so it wraps as plain text.
            ViewThatFits(in: .horizontal) {
                sentence
                Text("\(before) \(model.shortcutName) \(model.welcomeEnding)").font(DesignFont.sans(14))
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            sentence
        }
    }

    private func shortcutSentence(before: String, after: String, size: CGFloat) -> some View {
        HStack(spacing: 4) {
            Text(before)
            DesignKbd(model.shortcutName)
            Text(after)
        }
        .font(DesignFont.sans(size))
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    // MARK: Card steps

    private var page: some View {
        GeometryReader { proxy in
            let area = TitleArea.fitting(proxy.size.height)
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    Text(model.title).font(DesignFont.serif(DesignFont.headline)).accessibilityAddTraits(.isHeader)
                    Text(model.detail).font(DesignFont.sans(15)).foregroundStyle(DesignPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 600)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.top, area.top)
                .frame(height: area.top + area.height, alignment: .top)
                card
                    .frame(maxHeight: max(proxy.size.height - area.top - area.height - 16, 0), alignment: .top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .topLeading) {
                if step != .done {
                    Button(action: model.back) { Label("Back", systemImage: "arrow.left") }
                        .buttonStyle(.plain).font(DesignFont.sans(Self.bodySize, .medium)).foregroundStyle(DesignPalette.ink2)
                        .padding(.leading, proxy.size.width <= 1000 ? 40 : 115)
                        .padding(.top, area.back)
                        .accessibilityIdentifier("setup-back")
                }
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.question).font(DesignFont.sans(17, .semibold)).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            // Scrolls only when a short window can't hold it, so the buttons are never cut off.
            ViewThatFits(in: .vertical) {
                live
                SetupFadingScroll { live }
            }
            HStack(spacing: 8) { buttons }.padding(.top, 8)
        }
        .padding(24)
        .frame(width: Self.cardWidth)
        .background(RoundedRectangle(cornerRadius: 14).fill(DesignPalette.surface).shadow(color: .black.opacity(0.1), radius: 15, y: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("setup-card")
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named("setup"))
        } action: {
            onCardFrame($0)
        }
    }

    private var live: some View {
        VStack(spacing: 8) { liveContent }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 96)
    }

    @ViewBuilder private var liveContent: some View {
        switch step {
        case .welcome: EmptyView()
        case .microphone: microphoneContent
        case .accessibility:
            if model.diagnostics.accessibilityGranted {
                // The card's heading says it; this is only the mark.
                Image(systemName: "checkmark").font(.system(size: 34, weight: .light)).foregroundStyle(DesignPalette.success)
                    .accessibilityHidden(true)
            } else {
                Text("In Privacy & Security, open Accessibility and switch Mouthtype on.").font(DesignFont.sans(15))
                    .fixedSize(horizontal: false, vertical: true)
                note("Checking every few seconds")
                note(
                    "Without it, Mouthtype copies your words and you press ⌘V. Voice editing, learned corrections and nearby-text hints stay off, and password fields are only noticed when the app turns on Secure Input."
                )
                .padding(.top, 10)
            }
        case .microphoneCheck: meterContent
        case .speech: speechContent
        case .shortcut: shortcutContent
        case .testTake:
            if let testTake = model.testTake {
                SetupTestTakeView(take: testTake)
                ForEach(model.activeModelDownloads) { note("Downloading \($0.title) in the background.") }
            }
        case .speed:
            if let speed = model.speed { speedContent(speed) }
        case .models:
            SetupModelsList(
                entries: model.modelEntries, retrySpeech: actions.retrySpeech, downloadNames: model.turnOnNames,
                downloadCleanup: model.downloadCleanupModel, cancelCleanup: model.cancelCleanupDownload)
        case .done:
            if model.holdsToTalk {
                ViewThatFits(in: .horizontal) {
                    shortcutSentence(
                        before: "Click a text field, hold",
                        after: model.diagnostics.copyOnly ? "and speak, release, then press ⌘V to paste." : "and speak, then release to paste.",
                        size: 16)
                    Text(model.instructions).font(DesignFont.sans(16)).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(model.instructions).font(DesignFont.sans(16)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var microphoneContent: some View {
        if model.capturePreparing, !model.readiness.isMet(.microphone) {
            ProgressView().controlSize(.small)
            Text("Preparing your microphone…")
        } else {
            Image(systemName: "mic").font(.system(size: 34, weight: .light)).accessibilityHidden(true)
            Text(MicrophoneAccess.statusText(for: model.diagnostics.microphoneStatus))
            switch model.diagnostics.microphoneStatus {
            case .denied, .restricted: note("Turn Mouthtype on in System Settings, then return here.", color: DesignPalette.danger)
            case .authorized:
                if let error = model.captureError { note(error, color: DesignPalette.danger) }
            default: EmptyView()
            }
        }
    }

    @ViewBuilder private var meterContent: some View {
        let level = model.micCheck?.level ?? 0
        let lit = Int((level * 13).rounded())
        HStack(spacing: 11) {
            ForEach(0..<13, id: \.self) { index in
                Capsule().fill(index < lit ? DesignPalette.accentMark : DesignPalette.track).frame(width: 21, height: 64)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int((level * 100).rounded())) percent")
        .accessibilityIdentifier("setup-meter")
        if let error = model.micCheck?.error {
            Text(error).foregroundStyle(DesignPalette.danger).fixedSize(horizontal: false, vertical: true)
        } else if let line = model.micCheck?.inputLine, !line.isEmpty {
            note(line).padding(.top, 6)
        }
    }

    @ViewBuilder private var speechContent: some View {
        switch model.engine.downloadStatus {
        case let .failed(message):
            // The heading already says the model didn't load, so only the reason goes under it.
            Text(message).foregroundStyle(DesignPalette.danger).fixedSize(horizontal: false, vertical: true)
        case let .downloading(progress):
            SetupDownloadMeter(fraction: progress.fraction, caption: ModelDownloadFormat.caption(progress), label: "Speech model download")
                .accessibilityIdentifier("setup-speech-progress")
        case .done:
            SetupDownloadMeter(fraction: 1, caption: "Downloaded", label: "Speech model download")
                .accessibilityIdentifier("setup-speech-progress")
        case .preparing, .available:
            if model.readiness.isMet(.speech) {
                done("Ready")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Preparing speech model")
                note(model.engine.statusText)
            }
        }
    }

    @ViewBuilder private var shortcutContent: some View {
        let lit = model.shortcutPressed
        let shape = RoundedRectangle(cornerRadius: 10)
        Text(model.diagnostics.shortcut == nil ? "fn" : model.shortcutName)
            .font(DesignFont.mono(24)).foregroundStyle(lit ? DesignPalette.onAccent : DesignPalette.ink)
            .padding(.horizontal, 31).frame(minHeight: 62)
            .background(shape.fill(lit ? DesignPalette.accent : DesignPalette.key))
            .overlay(shape.strokeBorder(lit ? DesignPalette.accentMark : DesignPalette.hair, lineWidth: lit ? 2 : 1))
            .background(RoundedRectangle(cornerRadius: 16).fill(lit ? DesignPalette.c0 : .clear).padding(-6))
            .padding(6)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: lit)
            .accessibilityLabel("\(model.shortcutName) key")
            .accessibilityIdentifier("setup-shortcut-key")
        if !model.readiness.isMet(.shortcut) {
            Text(model.inputDetail).foregroundStyle(DesignPalette.danger).fixedSize(horizontal: false, vertical: true)
        } else if lit {
            // The heading says it works. This holds the line's room, so the card keeps its height.
            Text(" ").font(DesignFont.sans(Self.bodySize, .medium)).padding(.top, 6).accessibilityHidden(true)
        } else {
            note("Nothing starts while you check it.")
        }
    }

    @ViewBuilder private func speedContent(_ speed: SetupSpeed) -> some View {
        if case .faster = speed.verdict {
            VStack(spacing: 14) {
                speedBar(
                    speed.typingLabel, rate: speed.typingRate, fraction: speed.typingWPM / Double(speed.spokenWPM),
                    fill: DesignPalette.barMuted)
                speedBar("Your voice", rate: speed.spokenRate, fraction: 1, fill: DesignPalette.accent, edge: DesignPalette.accentMark)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(speed.typingLabel), \(speed.typingRate). Your voice, \(speed.spokenRate).")
            .accessibilityIdentifier("setup-speed-bars")
        } else {
            Text("\u{201C}\(speed.transcript)\u{201D}").font(DesignFont.sans(16))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .accessibilityIdentifier("setup-speed-transcript")
        }
    }

    private func speedBar(_ label: String, rate: String, fraction: Double, fill: Color, edge: Color = .clear) -> some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.ink2)
                Spacer()
                Text(rate).font(DesignFont.sans(15, .semibold))
            }
            .frame(minHeight: 22)
            GeometryReader { proxy in
                RoundedRectangle(cornerRadius: 5).fill(fill)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(edge, lineWidth: 1))
                    .frame(width: proxy.size.width * min(max(fraction, 0), 1))
            }
            .frame(height: 36)
        }
    }

    private func note(_ text: String, color: Color = DesignPalette.ink2) -> some View {
        Text(text).font(DesignFont.sans(Self.noteSize)).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func done(_ text: String) -> some View {
        Label(text, systemImage: "checkmark").font(DesignFont.sans(15, .medium)).foregroundStyle(DesignPalette.success)
    }

    // MARK: Buttons

    private var later: some View {
        Button("Set up later", action: actions.done).buttonStyle(SetupButtonStyle(kind: .quiet))
            .accessibilityIdentifier("setup-done")
    }

    @ViewBuilder private var buttons: some View {
        if step == .done {
            if model.testTake != nil {
                Button("Try a test take", action: model.revisitTestTake).buttonStyle(SetupButtonStyle(kind: .quiet))
                    .padding(.leading, -10)
                    .accessibilityIdentifier("setup-test-take-again")
            }
            Spacer()
            primary("Done", identifier: "setup-done", perform: actions.done)
        } else {
            later.padding(.leading, -10)
            Spacer()
            stepButtons
        }
    }

    @ViewBuilder private var stepButtons: some View {
        switch step {
        case .welcome, .done: EmptyView()
        case .microphone:
            if model.readiness.isMet(.microphone) {
                continueButton()
            } else {
                primary(microphoneAction, identifier: "setup-microphone", perform: actions.microphone)
                    .disabled(model.capturePreparing)
            }
        case .accessibility:
            if model.diagnostics.accessibilityGranted {
                continueButton()
            } else {
                Button("Continue without it", action: model.continueWithoutAccessibility)
                    .buttonStyle(SetupButtonStyle(kind: .quiet))
                    .accessibilityIdentifier("setup-without-accessibility")
                primary("Open System Settings…", identifier: "setup-accessibility", perform: actions.accessibility)
            }
        case .microphoneCheck:
            Button("Microphone settings…", action: actions.microphoneSettings).buttonStyle(SetupButtonStyle(kind: .bordered))
                .accessibilityIdentifier("setup-microphone-settings")
            if model.micCheck?.error == nil {
                continueButton("Yes, continue")
            } else {
                if model.canContinue {
                    Button("Continue", action: model.advance).buttonStyle(SetupButtonStyle(kind: .quiet))
                        .accessibilityIdentifier("setup-continue")
                }
                primary("Try again", identifier: "setup-microphone-retry", perform: model.retryMicCheck)
            }
        case .speech:
            if case .failed = model.engine.downloadStatus {
                primary("Retry", identifier: "setup-retry-model", perform: actions.retrySpeech)
            } else {
                continueButton()
            }
        case .shortcut:
            if model.needsAnotherShortcut {
                Button("Continue", action: model.advance).buttonStyle(SetupButtonStyle(kind: .quiet)).disabled(true)
                    .accessibilityIdentifier("setup-continue")
                primary("Change shortcut…", identifier: "setup-input-settings", perform: actions.inputSettings)
            } else {
                Button("Change shortcut…", action: actions.inputSettings).buttonStyle(SetupButtonStyle(kind: .quiet))
                    .accessibilityIdentifier("setup-input-settings")
                continueButton()
            }
        case .testTake: testTakeButtons
        case .speed:
            Button("Try again", action: model.revisitTestTake).buttonStyle(SetupButtonStyle(kind: .quiet))
                .accessibilityIdentifier("setup-speed-again")
            continueButton(identifier: "setup-speed-continue")
        case .models: continueButton(identifier: "setup-models-continue")
        }
    }

    @ViewBuilder private var testTakeButtons: some View {
        if let take = model.testTake {
            switch take.owner == .settings ? .idle : take.state {
            case .idle:
                skip
                primary("Try a test take", identifier: "setup-test-take", perform: model.startTestTake)
                    .disabled(take.isBusy)
            case .recording:
                primary("Stop", identifier: "setup-test-take-stop", perform: take.stop)
            case .transcribing:
                continueButton()
            case .finished where model.testTakeSucceeded:
                Button("Try again", action: model.resetTestTake).buttonStyle(SetupButtonStyle(kind: .quiet))
                    .accessibilityIdentifier("setup-test-take-again")
                continueButton(identifier: "setup-test-take-continue")
            case .finished, .failed:
                skip
                primary("Try again", identifier: "setup-test-take-again", perform: model.resetTestTake)
            }
        }
    }

    private var skip: some View {
        Button("Skip test take", action: model.advance).buttonStyle(SetupButtonStyle(kind: .quiet))
            .disabled(!model.canContinue)
            .accessibilityIdentifier("setup-test-take-skip")
    }

    var microphoneAction: String {
        switch model.diagnostics.microphoneStatus {
        case .notDetermined: "Allow microphone…"
        case .authorized: model.captureError == nil ? "Prepare microphone" : "Try again"
        default: "Microphone settings…"
        }
    }

    private func primary(_ title: String, identifier: String, perform: @escaping () -> Void) -> some View {
        Button(title, action: perform).buttonStyle(SetupButtonStyle(kind: .primary))
            .keyboardShortcut(.defaultAction).accessibilityIdentifier(identifier)
    }

    private func continueButton(_ title: String = "Continue", identifier: String = "setup-continue") -> some View {
        primary(title, identifier: identifier, perform: model.advance).disabled(!model.canContinue)
    }
}

/// A scroll view whose bottom edge fades while there is more below, so a cut-off list doesn't look like it has ended.
private struct SetupFadingScroll<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @State private var moreBelow = false

    var body: some View {
        ScrollView { content() }
            .onScrollGeometryChange(for: Bool.self) {
                $0.contentOffset.y + $0.containerSize.height < $0.contentSize.height - 1
            } action: { _, more in
                moreBelow = more
            }
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, moreBelow ? .clear : .black], startPoint: .top, endPoint: .bottom).frame(height: 32)
                }
            }
    }
}

/// A determinate bar over a caption, in the sheet's own colours. The caption wraps rather than truncating.
struct SetupDownloadMeter: View {
    var fraction: Double
    var caption: String
    var label: String

    var body: some View {
        VStack(spacing: 6) {
            SetupProgressBar(fraction: fraction, height: 8)
            Text(caption).font(DesignFont.sans(SetupView.noteSize)).foregroundStyle(DesignPalette.sideInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("\(Int((min(max(fraction, 0), 1) * 100).rounded())) percent, \(caption)")
    }
}

struct SetupProgressBar: View {
    var fraction: Double
    var height: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(DesignPalette.track)
                    .overlay(Capsule().strokeBorder(DesignPalette.hair, lineWidth: 1))
                Capsule().fill(DesignPalette.accent)
                    .overlay(Capsule().strokeBorder(DesignPalette.accentMark, lineWidth: 1))
                    .frame(width: max(proxy.size.width * min(max(fraction, 0), 1), fraction > 0 ? 6 : 0))
            }
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .linear(duration: 0.25), value: fraction)
        .accessibilityHidden(true)
    }
}

/// Every model download on one page: the required speech model first, then the optional ones. Optional rows can be left
/// alone, and their downloads keep going in the background if setup closes.
struct SetupModelsList: View {
    var entries: [SetupModelEntry]
    var retrySpeech: () -> Void
    var downloadNames: () -> Void
    var downloadCleanup: (CleanupLevel) -> Void
    var cancelCleanup: (CleanupLevel) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(entries) { entry in
                if entry.id != entries.first?.id { DesignHairline() }
                SetupModelRow(entry: entry, start: { start(entry) }, cancel: { cancel(entry) })
            }
        }
        .multilineTextAlignment(.leading)
        .accessibilityIdentifier("setup-models")
    }

    private func start(_ entry: SetupModelEntry) {
        switch entry.id {
        case .speech: retrySpeech()
        case .names: downloadNames()
        case let .cleanup(level): downloadCleanup(level)
        }
    }

    private func cancel(_ entry: SetupModelEntry) {
        if case let .cleanup(level) = entry.id { cancelCleanup(level) }
    }
}

/// The one row layout for every model: name and size, one line on why, and its state on the right. A download draws its
/// bar and caption under the row; a failure draws its message there.
struct SetupModelRow: View {
    var entry: SetupModelEntry
    var start: () -> Void
    var cancel: () -> Void

    private var slug: String {
        switch entry.id {
        case .speech: "speech"
        case .names: "names"
        case let .cleanup(level): "cleanup-\(level.rawValue)"
        }
    }

    /// The line under the name: why you'd want it, or while it downloads the progress, or after a failure what went wrong.
    @ViewBuilder private var subline: some View {
        switch entry.state {
        case let .downloading(_, caption):
            Text(caption).foregroundStyle(DesignPalette.ink2)
        case let .failed(message):
            Text(message).foregroundStyle(DesignPalette.danger)
        default:
            Text(entry.detail).foregroundStyle(DesignPalette.ink2)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(entry.title).font(DesignFont.sans(SetupView.bodySize, .medium)).foregroundStyle(DesignPalette.ink)
                        Text(entry.size).font(DesignFont.sans(SetupView.noteSize)).foregroundStyle(DesignPalette.ink2)
                        if entry.selected {
                            Text("Selected").designEyebrow().foregroundStyle(DesignPalette.accentText)
                        }
                    }
                    subline.font(DesignFont.sans(SetupView.noteSize)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                trailing
            }
            if case let .downloading(fraction, caption) = entry.state {
                SetupProgressBar(fraction: fraction)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(entry.title) download")
                    .accessibilityValue("\(Int((min(max(fraction, 0), 1) * 100).rounded())) percent, \(caption)")
                    .accessibilityIdentifier("setup-\(slug)-progress")
            }
        }
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
        .accessibilityIdentifier("setup-model-\(slug)")
    }

    @ViewBuilder private var trailing: some View {
        switch entry.state {
        case .available:
            Button("Download", action: start).buttonStyle(SetupButtonStyle(kind: .bordered))
                .accessibilityLabel("Download \(entry.title), \(entry.size)")
                .accessibilityIdentifier("setup-\(slug)-download")
        case .downloading:
            if case .cleanup = entry.id {
                Button("Cancel", action: cancel).buttonStyle(SetupButtonStyle(kind: .bordered))
                    .accessibilityLabel("Cancel \(entry.title) download")
                    .accessibilityIdentifier("setup-\(slug)-cancel")
            } else {
                Text("Downloading").font(DesignFont.sans(SetupView.noteSize)).foregroundStyle(DesignPalette.ink2)
            }
        case .preparing:
            Text("Preparing").font(DesignFont.sans(SetupView.noteSize)).foregroundStyle(DesignPalette.ink2)
        case .ready:
            Label("Ready", systemImage: "checkmark").font(DesignFont.sans(SetupView.bodySize, .medium))
                .foregroundStyle(DesignPalette.success)
        case .failed:
            Button("Retry", action: start).buttonStyle(SetupButtonStyle(kind: .bordered))
                .accessibilityLabel("Retry \(entry.title) download")
                .accessibilityIdentifier("setup-\(slug)-retry")
        }
    }
}

struct SetupLips: View {
    static let size = CGSize(width: 66, height: 40)

    var body: some View {
        if let url = Bundle.module.url(forResource: "lips-36x22", withExtension: "png", subdirectory: "Settings"),
            let sprite = NSImage(contentsOf: url)
        {
            Image(nsImage: sprite).resizable().interpolation(.none).antialiased(false)
                .frame(width: Self.size.width, height: Self.size.height)
                .accessibilityHidden(true)
        }
    }
}

/// Setup's buttons, taller than the rest of the app's: the accent action, a bordered one and a quiet text one.
private struct SetupButtonStyle: ButtonStyle {
    enum Kind { case primary, bordered, quiet }
    var kind: Kind
    var height: CGFloat = 32
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let off = kind == .primary && !isEnabled
        configuration.label
            .font(DesignFont.sans(13.5, .medium))
            .foregroundStyle(off || kind == .quiet ? DesignPalette.ink2 : kind == .primary ? DesignPalette.onAccent : DesignPalette.ink)
            .padding(.horizontal, kind == .quiet ? 10 : 14).frame(minHeight: height)
            .background(shape.fill(off ? DesignPalette.sel : kind == .primary ? DesignPalette.accent : Color.clear))
            .overlay {
                if kind != .quiet && !off { shape.strokeBorder(kind == .primary ? DesignPalette.accentMark : DesignPalette.hair, lineWidth: 1) }
            }
            .overlay { if configuration.isPressed { shape.fill(Color.black.opacity(0.1)) } }
            .contentShape(shape)
            .opacity(isEnabled || kind == .primary ? 1 : 0.45)
    }
}

private struct SetupProgressAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}
