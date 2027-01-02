import MouthtypeCore
import SwiftUI

struct TakeRerunSheet: View {
    let id: String
    let home: HomeLogModel
    @Environment(\.dismiss) private var dismiss
    @State private var tone: StylePreset = .casual
    @State private var level: CleanupLevel = .basic
    @State private var language: DictationLanguage
    @State private var modelID: String
    @State private var task: Task<Void, Never>?
    @State private var failure: String?
    @State private var copied: String?

    init(id: String, home: HomeLogModel) {
        self.id = id
        self.home = home
        let recording = home.takes.first { $0.id == id }?.recoverable
        let initial = recording?.language.flatMap { DictationLanguage(code: $0) } ?? DictationLanguageSetting.load().request().resolved ?? .english
        _language = State(initialValue: initial)
        _modelID = State(initialValue: DictationLanguageRequest.explicit(initial).speechEngineID)
    }

    private var options: TakeRerunOptions {
        TakeRerunOptions(tone: tone, level: level, language: .explicit(language), modelID: modelID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Run this take again").font(DesignFont.serif(DesignFont.headline))
            if let take = home.takes.first(where: { $0.id == id }), let original = take.text {
                if take.recoverable?.isCompleted == true {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                        GridRow {
                            Picker("Tone", selection: $tone) {
                                ForEach(StylePreset.allCases, id: \.self) { Text($0.title) }
                            }.disabled(level == .off)
                            Picker("Cleanup", selection: $level) {
                                ForEach(CleanupLevel.allCases, id: \.self) { Text($0.title) }
                            }
                        }
                        GridRow {
                            Picker("Language", selection: $language) {
                                ForEach(DictationLanguage.allCases, id: \.self) { Text($0.englishName) }
                            }
                            Picker("Model", selection: $modelID) {
                                ForEach(EngineCatalog.entries, id: \.id) { entry in
                                    Text(entry.displayName.replacingOccurrences(of: " TDT 0.6B", with: "").components(separatedBy: " (")[0]).tag(entry.id)
                                }
                            }
                        }
                    }.disabled(task != nil)
                        .onChange(of: language) { _, value in
                            if !options.supportsSelectedModel { modelID = DictationLanguageRequest.explicit(value).speechEngineID }
                            failure = nil
                        }
                    Text("Settings apply to this take only. New models download on first use.")
                        .foregroundStyle(DesignPalette.ink2).font(DesignFont.sans(12))
                } else {
                    Text("There’s no saved audio for this take.")
                }
                VStack(spacing: 0) {
                    version("Original", text: original) { home.copy(take) }
                    if let rerun = take.rerunText {
                        DesignHairline()
                        version("Latest rerun", text: rerun) { home.copyRerun(take) }
                    }
                }.background(DesignPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                if let error = failure ?? (options.supportsSelectedModel ? nil : TakeRerunError.unsupportedModel.errorDescription) {
                    Text(error).foregroundStyle(DesignPalette.danger)
                }
                HStack {
                    if take.rerunText != nil && take.recoverable?.isCompleted == true {
                        Text("Running again replaces only the latest rerun.").font(DesignFont.sans(12)).foregroundStyle(DesignPalette.ink2)
                    }
                    Spacer()
                    Button(task == nil ? "Done" : "Cancel") {
                        task?.cancel(); dismiss()
                    }.buttonStyle(.designSecondary)
                    if take.recoverable?.isCompleted == true {
                        Button(task == nil ? "Run again" : "Running…") {
                            failure = nil
                            copied = nil
                            task = Task {
                                defer { task = nil }
                                do { try await home.rerun(id, options: options) } catch { if !Task.isCancelled { failure = error.localizedDescription } }
                            }
                        }.buttonStyle(.designPrimary).disabled(task != nil || !home.recoverEnabled || !options.supportsSelectedModel)
                    }
                }
            } else {
                Text("This take is no longer available.")
                Button("Done") { dismiss() }
            }
        }
        .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.ink)
        .padding(22).frame(width: 552).background(DesignPalette.bg)
        .onDisappear { task?.cancel() }
    }

    private func version(_ title: String, text: String, copy: @escaping () -> Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(DesignFont.sans(13, .semibold))
                Spacer()
                Button {
                    copied = copy() ? title : nil
                } label: {
                    Image(systemName: copied == title ? "checkmark" : "square.on.square").frame(width: 12)
                }.buttonStyle(.designSecondary).accessibilityLabel("Copy " + title)
                    .accessibilityIdentifier("home-rerun-copy-" + (title == "Original" ? "original" : "latest"))
            }
            ScrollView {
                Text(text).textSelection(.enabled).lineSpacing(2).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 54)
        }.padding(14)
    }
}
