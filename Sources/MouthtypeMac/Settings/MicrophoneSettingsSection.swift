import SwiftUI

/// Microphone page: the microphone popup row, then the priority list (`MicrophonePriorityRows`).
struct MicrophoneSettingsSection: View {
    @Bindable var model: MicrophoneSettingsModel

    private var choices: [DesignChoice<MicrophoneChoice>] {
        var list = [DesignChoice("System Default", MicrophoneChoice.systemDefault), DesignChoice("Priority list", .priorityList)]
        list += model.inputs.map { DesignChoice($0.name, MicrophoneChoice.device($0.uid)) }
        if let preferred = model.preferred, !model.inputs.contains(where: { $0.uid == preferred.uid }) {
            list.append(DesignChoice("\(preferred.name) (unavailable)", .device(preferred.uid)))
        }
        if model.choice == .invalidPreference { list.append(DesignChoice("Choose an input", .invalidPreference)) }
        return list
    }

    var body: some View {
        Group {
            DesignRow(title: "Microphone", detail: model.status) {
                DesignPopup(
                    title: "Microphone", selection: Binding(get: { model.choice }, set: { if $0 != model.choice { model.choose($0) } }),
                    choices: choices
                ).accessibilityIdentifier("settings-microphone")
                Button("Refresh inputs", action: model.refresh).buttonStyle(.designSecondary).fixedSize()
                    .accessibilityIdentifier("settings-microphone-refresh")
            }
            if let error = model.error { ModalCardNote(text: error, tone: .red) }
            if model.showsReadyRow {
                DesignRow(
                    title: "Keep Bluetooth mic ready",
                    detail:
                        "After a take, the next one starts sooner. macOS keeps showing the mic indicator, and headphone sound quality can drop until it ends."
                ) {
                    DesignPopup(
                        title: "Keep Bluetooth mic ready", selection: Binding(get: { model.ready }, set: { model.setReady($0) }),
                        choices: BluetoothMicReady.allCases.map { DesignChoice($0.label, $0) }
                    ).accessibilityIdentifier("settings-microphone-ready")
                }
            }
            if let take = model.testTake { MicrophoneTestRows(take: take) }
        }
    }
}

/// Microphone page: records a few seconds with the same test take Setup uses, with a live level bar, then shows what was heard.
/// Nothing is pasted or saved.
struct MicrophoneTestRows: View {
    var take: SetupTestTake

    var body: some View {
        Group {
            DesignRow(title: "Test microphone", detail: "Say something and see what Mouthtype hears. Nothing is pasted or saved.") {
                switch take.state {
                case .recording:
                    SetupProgressBar(fraction: take.level).frame(width: 120).accessibilityHidden(true)
                    Button("Stop", action: take.stop).buttonStyle(.designSecondary).fixedSize()
                        .accessibilityIdentifier("settings-microphone-test-stop")
                case .transcribing:
                    ProgressView().controlSize(.small).accessibilityLabel("Transcribing the test take")
                case .idle:
                    Button("Test microphone") { take.start(owner: .settings) }.buttonStyle(.designSecondary).fixedSize()
                        .accessibilityIdentifier("settings-microphone-test")
                case .finished, .failed:
                    Button("Test again") { take.start(owner: .settings) }.buttonStyle(.designSecondary).fixedSize()
                        .accessibilityIdentifier("settings-microphone-test")
                }
            }
            switch take.state {
            case let .finished(outcome):
                let mic = outcome.micName.flatMap { $0.isEmpty ? nil : $0 } ?? "your microphone"
                if outcome.heardSpeech {
                    ModalCardNote(text: "\u{201C}\(outcome.transcript)\u{201D} (input peak \(Int(outcome.peakDb.rounded())) dB from \(mic))")
                        .textSelection(.enabled).accessibilityIdentifier("settings-microphone-test-result")
                } else {
                    ModalCardNote(
                        text: outcome.kind == .noSignal ? "Nothing came in from \(mic)." : "\(mic) picked up sound but no speech.", tone: .red
                    ).accessibilityIdentifier("settings-microphone-test-result")
                }
            case let .failed(message):
                ModalCardNote(text: message, tone: .red).accessibilityIdentifier("settings-microphone-test-result")
            default:
                EmptyView()
            }
        }
    }
}

/// Microphone page: rank your inputs, the first one connected wins the take. While the list isn't the chosen microphone, one row switches to it.
struct MicrophonePriorityRows: View {
    @Bindable var model: MicrophoneSettingsModel

    var body: some View {
        Group {
            if model.choice == .priorityList, let priority = model.priority {
                DesignRow(title: "Microphone priority list", detail: "Rank your inputs. The first one that's connected wins the take.") {
                    EmptyView()
                }
                ForEach(Array(priority.devices.enumerated()), id: \.element.uid) { index, device in
                    DesignRow(title: device.name + (model.inputs.contains(where: { $0.uid == device.uid }) ? "" : " (unavailable)")) {
                        Button {
                            model.movePriority(uid: device.uid, offset: -1)
                        } label: {
                            Image(systemName: "arrow.up")
                        }
                        .buttonStyle(.designSecondary).fixedSize().disabled(index == 0).accessibilityLabel("Move \(device.name) up")
                        Button {
                            model.movePriority(uid: device.uid, offset: 1)
                        } label: {
                            Image(systemName: "arrow.down")
                        }
                        .buttonStyle(.designSecondary).fixedSize().disabled(index == priority.devices.count - 1).accessibilityLabel("Move \(device.name) down")
                        Button {
                            model.removePriority(uid: device.uid)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.designSecondary).fixedSize().disabled(priority.devices.count == 1 && !priority.fallbackToDefault)
                        .accessibilityLabel("Remove \(device.name)")
                    }
                }
                DesignRow(title: "Add microphone") {
                    Menu("Add microphone") {
                        ForEach(model.inputs.filter { input in !priority.devices.contains(where: { $0.uid == input.uid }) }, id: \.uid) { input in
                            Button(input.name) { model.addPriority(uid: input.uid) }
                        }
                    }.menuStyle(.button).buttonStyle(.designSecondary).fixedSize().disabled(priority.devices.count >= 32)
                        .accessibilityLabel("Add microphone to the priority list")
                }
                ModalToggleRow(
                    title: "Use System Default if no listed microphone is available",
                    isOn: Binding(get: { priority.fallbackToDefault }, set: { model.setPriorityFallback($0) })
                )
                .disabled(priority.devices.isEmpty)
                if priority.devices.isEmpty { ModalCardNote(text: "Add a microphone before turning off System Default fallback.") }
                ModalCardNote(text: "A device change during recording still cancels that take.")
            } else {
                DesignRow(title: "Microphone priority list", detail: "Rank your inputs. The first one that's connected wins the take.") {
                    Button("Use priority list") { model.choose(.priorityList) }.buttonStyle(.designSecondary).fixedSize()
                        .accessibilityIdentifier("settings-microphone-priority")
                }
            }
        }
    }
}
