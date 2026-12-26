import SwiftUI
import MouthtypeCore

/// Advanced > History and storage: how long text and finished recordings are kept, and how much space the recordings may take.
struct AudioRetentionSection: View {
    let model: SettingsModel

    static let footnote =
        "The oldest completed recordings are removed when either limit is reached. Text older than its limit is cleared, and the take still counts in Stats. Changes apply the next time Mouthtype launches."

    var body: some View {
        SettingsRow(.keepText) {
            SettingsPopup(
                title: "Keep text for", selection: Binding(get: { model.textRetention }, set: { model.setTextRetention($0) }),
                choices: [
                    DesignChoice("Forever", TextRetentionAge.forever), DesignChoice("1 year", .days365),
                    DesignChoice("90 days", .days90), DesignChoice("30 days", .days30),
                    DesignChoice("7 days", .days7), DesignChoice("1 day", .day1),
                ]
            )
            .accessibilityIdentifier("settings-text-age")
        }
        SettingsRow(.keepAudio) {
            SettingsPopup(
                title: "Keep completed recordings", selection: Binding(get: { model.audioRetention.age }, set: { model.setAudioRetentionAge($0) }),
                choices: [
                    DesignChoice("1 day", AudioRetentionAge.day1), DesignChoice("7 days", .days7),
                    DesignChoice("14 days", .days14), DesignChoice("30 days", .days30),
                    DesignChoice("90 days", .days90), DesignChoice("No age limit", .noAgeLimit),
                ]
            )
            .accessibilityIdentifier("settings-audio-age")
        }
        SettingsRow(.audioSize) {
            SettingsPopup(
                title: "Completed audio size limit", selection: Binding(get: { model.audioRetention.size }, set: { model.setAudioRetentionSize($0) }),
                choices: [DesignChoice("up to 2 GB", AudioRetentionSize.gb2), DesignChoice("up to 10 GB", .gb10)]
            )
            .accessibilityIdentifier("settings-audio-size")
        }
    }
}
