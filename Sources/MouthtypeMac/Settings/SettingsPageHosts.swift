import SwiftUI

/// What each sidebar page shows. Until a page agent replaces its entry, the page hosts the pre-redesign view so the app stays
/// complete: Stats shows the redesigned page (Records is its High scores card), Dictionary the Saved spellings editor, Transforms the Phrases editor, Style the cleanup
/// level and the Writing groups, Appearance the Appearance groups. Each hosted page gets the redesign header from `DesignPage`.
extension SettingsView {
    /// The Home page as the window builds it, so its Fix button goes to Health.
    var homePage: HomePage {
        HomePage(
            model: model.home, attention: actions.diagnostics?.attentionText, fix: { model.openSettings(.health) },
            resumeHistory: model.historyPaused ? { model.setHistoryPaused(false) } : nil,
            title: HomeTitle(shortcut: model.shortcut, toggles: model.recordingMode == .toggle || model.capsLockShortcut),
            transcribe: { model.open(.transcribeFile) }, stats: model.stats)
    }

    @ViewBuilder var pageContent: some View {
        let page = model.page
        switch page {
        case .home:
            HomeScreen(page: homePage)
        case .stats:
            DesignPage(title: page.headline, titleIdentifier: "stats-title") {
                StatsHostPage(model: model.stats)
            }
        case .dictionary:
            SavedSpellingsPage(model: model)
        case .transforms:
            DesignPage(title: page.headline, summary: page.summary) { PhrasesPage(model: model, cleaner: actions.cleaner) }
        case .style:
            DesignPage(title: page.headline, summary: "A tone for each kind of writing, and the apps that count as each kind.") {
                styleContent
            }
        case .appearance:
            DesignPage(title: page.headline, summary: page.summary) { appearance }
        }
    }
}
