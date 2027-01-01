import SwiftUI

// The Settings panel's own pieces: ruled rows on the panel itself with a 204 x 36 control column. The window pages keep
// the card components in `Design/DesignComponents.swift`.

/// Type and control sizes, larger with Easy Reader on.
extension DesignReading {
    var panelName: CGFloat { enlarged ? 17 : 14.5 }
    var panelDetail: CGFloat { enlarged ? 15 : 13 }
    var panelHeading: CGFloat { enlarged ? 19 : 16 }
    var panelTitle: CGFloat { enlarged ? 32 : 28 }
    static let controlWidth: CGFloat = 204
    static let controlHeight: CGFloat = 36
}

/// Where a test reads which rows a page drew, and where.
@MainActor final class SettingsRowLog {
    var frames: [SettingID: CGRect] = [:]
}

extension EnvironmentValues {
    @Entry var settingsCatalog = SettingsCatalog()
    /// The row search just took the user to.
    @Entry var settingsRevealed: SettingID?
    @Entry var settingsRowLog: SettingsRowLog?
}

extension ContainerValues {
    @Entry var isSettingsNote = false
}

/// A heading over ruled rows. With no title it carries on from the section above.
struct SettingsSection<Content: View>: View {
    @Environment(\.designReading) private var reading
    var title: String?
    var footer: String?
    var continues = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if continues { DesignHairline() }
            if let title {
                Text(title).font(DesignFont.sans(reading.panelHeading, .semibold)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader).padding(.top, 16)
            }
            Group(subviews: content()) { rows in
                ForEach(rows) { row in
                    if let index = rows.firstIndex(where: { $0.id == row.id }), index > 0, !row.containerValues.isSettingsNote,
                        !rows[index - 1].containerValues.isSettingsNote
                    {
                        DesignHairline()
                    }
                    row
                }
            }
            if let footer { ModalCardNote(text: footer) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One setting. Its words come from the catalog, so a row can't exist without being searchable. Nothing is drawn while the
/// catalog has no entry for `id`.
struct SettingsRow<Controls: View>: View {
    @Environment(\.designReading) private var reading
    @Environment(\.settingsCatalog) private var catalog
    let id: SettingID
    /// A key cap drawn ahead of the detail.
    var key: String?
    var info: String?
    var infoIdentifier = ""
    /// Drawn in place of the catalog's detail, for a line that changes while the page is open.
    var liveDetail: String?
    /// A second line under it, never in the failure tone.
    var note: String?
    @ViewBuilder var controls: () -> Controls

    init(
        _ id: SettingID, key: String? = nil, info: String? = nil, infoIdentifier: String = "", detail: String? = nil, note: String? = nil,
        @ViewBuilder controls: @escaping () -> Controls
    ) {
        self.id = id
        self.key = key
        self.info = info
        self.infoIdentifier = infoIdentifier
        liveDetail = detail
        self.note = note
        self.controls = controls
    }

    var body: some View {
        if let entry = catalog[id] {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 24) {
                    label(entry).frame(minWidth: 220, idealWidth: 220, maxWidth: .infinity, alignment: .leading)
                    trailing.layoutPriority(1)
                }
                VStack(alignment: .leading, spacing: 8) {
                    label(entry).frame(maxWidth: .infinity, alignment: .leading)
                    trailing
                }
            }
            .padding(.vertical, reading.enlarged ? 13 : 9)
            .frame(minHeight: 62)
            .modifier(SettingsReveal(id: id))
        }
    }

    private var trailing: some View {
        HStack(spacing: 8) { controls() }.frame(minWidth: DesignReading.controlWidth, alignment: .trailing)
    }

    private func label(_ entry: SettingEntry) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Text(entry.title).font(DesignFont.sans(reading.panelName, .medium)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let info {
                    DesignInfoButton(title: entry.title, text: info).accessibilityIdentifier(infoIdentifier)
                }
            }
            if let key {
                HStack(spacing: 9) {
                    DesignKbd(key)
                    detail(entry)
                }
                .padding(.top, 7).padding(.bottom, 3)
            } else if !(liveDetail ?? entry.detail).isEmpty {
                detail(entry)
            }
            if let note {
                Text(note).font(DesignFont.sans(reading.panelDetail)).foregroundStyle(reading.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func detail(_ entry: SettingEntry) -> some View {
        Text(liveDetail ?? entry.detail).font(DesignFont.sans(reading.panelDetail)).foregroundStyle(entry.failed ? DesignPalette.danger : reading.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Makes a row a target for search: scrollable to, tinted while it's the one asked for, and read by VoiceOver.
struct SettingsReveal: ViewModifier {
    @Environment(\.settingsRevealed) private var revealed
    @Environment(\.settingsRowLog) private var log
    @AccessibilityFocusState private var spoken: Bool
    let id: SettingID

    func body(content: Content) -> some View {
        content
            .background {
                if revealed == id { RoundedRectangle(cornerRadius: 8).fill(DesignPalette.sel).padding(.horizontal, -10) }
            }
            .accessibilityElement(children: .contain).accessibilityFocused($spoken)
            .onAppear { spoken = revealed == id }
            .onChange(of: revealed) { _, new in spoken = new == id }
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .global)
            } action: {
                log?.frames[id] = $0
            }
            .id(id)
    }
}

/// An entry in a setting's own list (an added app, a ranked microphone). It isn't a setting, so search doesn't list it.
struct SettingsItemRow<Controls: View>: View {
    @Environment(\.designReading) private var reading
    let title: String
    @ViewBuilder var controls: () -> Controls

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(DesignFont.sans(reading.panelName)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            controls()
        }
        .padding(.vertical, 6).frame(minHeight: 48)
    }
}

/// A row with one switch on the right. The switch carries the title as its accessibility label.
struct SettingsToggleRow: View {
    @Environment(\.settingsCatalog) private var catalog
    let id: SettingID
    @Binding var isOn: Bool
    var identifier: String?
    var inactive = false

    init(_ id: SettingID, isOn: Binding<Bool>, identifier: String? = nil, inactive: Bool = false) {
        self.id = id
        _isOn = isOn
        self.identifier = identifier
        self.inactive = inactive
    }

    var body: some View {
        SettingsRow(id) {
            if inactive && isOn {
                Text("Inactive").designEyebrow().fixedSize().accessibilityHidden(true)
            }
            Toggle(catalog[id]?.title ?? "", isOn: $isOn).labelsHidden().toggleStyle(.designSwitch)
                .accessibilityIdentifier(identifier ?? "")
                .accessibilityHint(inactive ? (catalog[id]?.detail ?? "") : "")
        }
    }
}

/// The 204 x 36 box a popup or menu sits in. One line: a long name, such as a device's, is cut in the middle.
private struct SettingsMenuLabel: View {
    @Environment(\.designReading) private var reading
    let text: String

    var body: some View {
        HStack(spacing: 0) {
            // The slight scale keeps the longest built-in choice whole with Easy Reader on.
            Text(text).font(DesignFont.sans(reading.panelName - 1)).foregroundStyle(DesignPalette.ink)
                .lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.9)
            Spacer(minLength: 6)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(reading.secondary)
        }
        .padding(.leading, 11).padding(.trailing, 9).padding(.vertical, 4)
        .frame(width: DesignReading.controlWidth)
        .frame(minHeight: DesignReading.controlHeight)
        .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// A menu of actions or checkmarks, drawn like a popup.
struct SettingsMenu<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        Menu(content: content) { SettingsMenuLabel(text: title) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help(title)
    }
}

/// `title` is the accessibility label; the current choice is its value.
struct SettingsPopup<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [DesignChoice<Value>]

    private var current: String { choices.first { $0.value == selection }?.label ?? "" }

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(choices) { Text($0.label).tag($0.value) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            SettingsMenuLabel(text: current)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(current)
        .accessibilityLabel(title).accessibilityValue(current)
    }
}

/// A button filling the control column, growing only for a label that needs more. Two that share a row each start at half of it.
struct SettingsButtonStyle: ButtonStyle {
    @Environment(\.designReading) private var reading
    @Environment(\.isEnabled) private var isEnabled
    private let paired: Bool

    init(paired: Bool = false) { self.paired = paired }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DesignFont.sans(reading.panelName - 1, .medium))
            .foregroundStyle(configuration.role == .destructive ? DesignPalette.danger : DesignPalette.ink)
            .padding(.horizontal, 13)
            .frame(minWidth: paired ? (DesignReading.controlWidth - 8) / 2 : DesignReading.controlWidth, minHeight: DesignReading.controlHeight)
            .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? DesignPalette.sel : DesignPalette.surface))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

extension ButtonStyle where Self == SettingsButtonStyle {
    static var settings: SettingsButtonStyle { SettingsButtonStyle() }
    static var settingsPair: SettingsButtonStyle { SettingsButtonStyle(paired: true) }
}
