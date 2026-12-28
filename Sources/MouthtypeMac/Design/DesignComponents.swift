import AppKit
import SwiftUI

// Shared redesign components ("Components as drawn" in the handoff). Page code reuses these instead of inventing its own:
//
//   DesignPage            scrolling page body: serif headline + summary over stacked sections, centred up to a maximum width
//   DesignList            bordered list with a hairline between rows; `.designListRow()` spaces a row, DesignListHeading names a group
//   DesignPageHeader      the serif headline (28, or 24 in the Settings modal) and one summary line
//   DesignSection         eyebrow label over a card, with an optional footer note
//   DesignEyebrow         JetBrains Mono 10 uppercase label, .12em tracking
//   DesignCard            surface, 1 pt hair2 border, radius 12; puts a hairline between its rows automatically
//   DesignRow             48 pt minimum row: title and detail left, controls right, wraps instead of truncating
//   DesignSwitchStyle     42x24 switch (36x20 compact): `.toggleStyle(.designSwitch)`
//   DesignPopup           28 pt popup, radius 7, with checkmarked menu
//   DesignSegmented       segmented control on c0 with a surface selected pill, optional colour dots
//   DesignKbd             key cap in JetBrains Mono on the key colour
//   DesignButtonStyle     primary (accent) and secondary (surface + hair border): `.buttonStyle(.designPrimary)`
//   DesignNavRow          34 pt sidebar / modal-nav row, radius 8, selected on the sel tint
//   DesignCloseButton     the 28 pt round close control for modals
//
// Colours come from DesignPalette, type from DesignFont, navigation icons as SF Symbols. Text wraps or grows the container, never
// truncates. Every control takes an explicit accessibility title.

// MARK: Layout

/// Hairline between card rows.
struct DesignHairline: View {
    var body: some View { Rectangle().fill(DesignPalette.hair2).frame(height: 1) }
}

struct DesignCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group(subviews: content()) { rows in
            VStack(spacing: 0) {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { DesignHairline() }
                    rows[index]
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Row hover and selection fills are square, so the card shape clips them at the corners.
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
        .shadow(color: DesignPalette.shadowColor(dark: scheme == .dark), radius: 0.5, y: 1)
    }
}

struct DesignEyebrow: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).designEyebrow().fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
}

/// An eyebrow over a card of rows, with an optional footer note.
struct DesignSection<Content: View>: View {
    @Environment(\.designReading) private var reading
    let eyebrow: String
    var footer: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Lines the label up with the footer note; on its own an eyebrow starts where the text around it does.
            DesignEyebrow(eyebrow).padding(.leading, 4)
            DesignCard(content: content)
            if let footer {
                Text(footer).font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            }
        }
    }
}

/// One row of a card. Controls sit on the right; when they don't fit beside the label they wrap below it.
struct DesignRow<Controls: View>: View {
    @Environment(\.designReading) private var reading
    let title: String
    var detail: String?
    @ViewBuilder var controls: () -> Controls

    private var label: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(DesignFont.sans(reading.body, .medium)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let detail, !detail.isEmpty {
                Text(detail).font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var trailing: some View { HStack(spacing: 8) { controls() } }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 16) {
                label.frame(minWidth: reading.enlarged ? 220 : 180, idealWidth: reading.enlarged ? 220 : 180, maxWidth: .infinity, alignment: .leading)
                trailing.layoutPriority(1)
            }
            VStack(alignment: .leading, spacing: 8) {
                label.frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
        }
        .padding(.horizontal, 14).padding(.vertical, reading.enlarged ? 13 : 9)
        .frame(minHeight: 48)
    }
}

/// A small info button that opens a popover with detail too long for a row description.
struct DesignInfoButton: View {
    @Environment(\.designReading) private var reading
    let title: String
    let text: String
    @State private var shown = false

    var body: some View {
        Button {
            shown.toggle()
        } label: {
            Image(systemName: "info.circle")
        }
        .buttonStyle(.plain).foregroundStyle(reading.secondary)
        .accessibilityLabel("About \(title)")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(text).font(DesignFont.sans(reading.caption)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 280, alignment: .leading).padding(12)
        }
    }
}

/// The titles of the page headers on screen, so a test can read what a page calls itself.
struct DesignPageTitles: PreferenceKey {
    static let defaultValue: [String] = []
    static func reduce(value: inout [String], nextValue: () -> [String]) { value += nextValue() }
}

struct DesignPageHeader<Trailing: View>: View {
    @Environment(\.designReading) private var reading
    let title: String
    var summary: String?
    var titleSize: CGFloat = DesignFont.headline
    /// When set, the actions centre on a title row at least this tall and the summary runs under both.
    var titleRowHeight: CGFloat?
    var titleIdentifier: String?
    @ViewBuilder var trailing: () -> Trailing

    private var heading: some View {
        Text(title).font(DesignFont.serif(titleSize)).foregroundStyle(DesignPalette.ink)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(titleIdentifier ?? "")
            .preference(key: DesignPageTitles.self, value: [title])
    }

    @ViewBuilder private var subheading: some View {
        if let summary {
            Text(summary).font(DesignFont.sans(reading.body)).foregroundStyle(reading.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        if let titleRowHeight {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    heading.frame(maxWidth: .infinity, alignment: .leading)
                    trailing()
                }
                .frame(minHeight: titleRowHeight)
                subheading
            }
        } else {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    heading
                    subheading
                }
                Spacer(minLength: 0)
                trailing()
            }
        }
    }
}

extension DesignPageHeader where Trailing == EmptyView {
    init(title: String, summary: String? = nil, titleSize: CGFloat = DesignFont.headline) {
        self.init(title: title, summary: summary, titleSize: titleSize) { EmptyView() }
    }
}

/// The main window page measurements.
enum DesignFrame {
    /// Widest a single-column page gets, and Home with its side column.
    static let columnWidth: CGFloat = 800
    static let homeWidth: CGFloat = 1044
    /// The least side margin, reached as the window narrows.
    static let margin: CGFloat = 32
    static let top: CGFloat = 36
    static let bottom: CGFloat = 32
    static let titleRow: CGFloat = 36
    static let headerGap: CGFloat = 22
    static let sectionGap: CGFloat = 18
}

/// A scrolling page: header, then sections 18 pt apart.
struct DesignPage<Trailing: View, Content: View>: View {
    let title: String
    var summary: String?
    var maxWidth: CGFloat = DesignFrame.columnWidth
    var titleIdentifier: String?
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignFrame.headerGap) {
                DesignPageHeader(
                    title: title, summary: summary, titleRowHeight: DesignFrame.titleRow, titleIdentifier: titleIdentifier, trailing: trailing)
                VStack(alignment: .leading, spacing: DesignFrame.sectionGap) { content() }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
            .padding(.horizontal, DesignFrame.margin).padding(.top, DesignFrame.top).padding(.bottom, DesignFrame.bottom)
            .frame(maxWidth: .infinity)
        }
        .background(DesignPalette.panel)
    }
}

extension DesignPage where Trailing == EmptyView {
    init(title: String, summary: String? = nil, titleIdentifier: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, summary: summary, titleIdentifier: titleIdentifier, trailing: { EmptyView() }, content: content)
    }
}

/// A hairline-bordered list with a hairline between rows. Unlike `DesignCard` it has no fill or shadow of its own.
struct DesignList<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group(subviews: content()) { rows in
            VStack(spacing: 0) {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { DesignHairline() }
                    rows[index]
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
    }
}

/// A group name inside a `DesignList`, such as a day.
struct DesignListHeading: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(DesignFont.sans(DesignFont.body, .semibold)).foregroundStyle(DesignPalette.ink2)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            .padding(.init(top: 14, leading: 16, bottom: 6, trailing: 16))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// The spacing of one `DesignList` row: 53 pt at least, 14 pt sides.
    func designListRow() -> some View {
        padding(.horizontal, 14).padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 53, alignment: .leading)
    }
}

// MARK: Controls

/// 42x24 switch, or 36x20 compact. A button underneath, so Space toggles it under Full Keyboard Access; VoiceOver sees a native toggle.
struct DesignSwitchStyle: ToggleStyle {
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let width: CGFloat = compact ? 36 : 42, height: CGFloat = compact ? 20 : 24, knob = height - 4
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                if configuration.isOn {
                    Capsule().fill(DesignPalette.accentMark)
                    Capsule().fill(DesignPalette.accent).padding(1)
                } else {
                    Capsule().fill(DesignPalette.switchOff)
                }
                Circle().fill(Color.white).frame(width: knob, height: knob).shadow(color: .black.opacity(0.25), radius: 0.5, y: 1).padding(2)
            }
            .frame(width: width, height: height)
            .opacity(isEnabled ? 1 : 0.45)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

extension ToggleStyle where Self == DesignSwitchStyle {
    static var designSwitch: DesignSwitchStyle { DesignSwitchStyle() }
    static var designSwitchCompact: DesignSwitchStyle { DesignSwitchStyle(compact: true) }
}

/// One choice for `DesignPopup` and `DesignSegmented`.
struct DesignChoice<Value: Hashable>: Identifiable {
    let label: String
    let value: Value
    var dot: Color?
    var id: String { label }
    init(_ label: String, _ value: Value, dot: Color? = nil) { self.label = label; self.value = value; self.dot = dot }
}

/// 28 pt popup, radius 7. `title` is the accessibility label; the current choice is its value.
struct DesignPopup<Value: Hashable>: View {
    @Environment(\.designReading) private var reading
    let title: String
    @Binding var selection: Value
    let choices: [DesignChoice<Value>]
    /// A fixed width for the drawn control, with the value on the left and the chevron on the right.
    var width: CGFloat?
    /// When set, `width` is the smallest the control gets and it grows with a long value up to this.
    var maxWidth: CGFloat?
    /// The 32 pt popups on the Style and Appearance pages.
    var large = false

    private var current: String { choices.first { $0.value == selection }?.label ?? "" }

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(choices) { Text($0.label).tag($0.value) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 8) {
                Text(current).font(DesignFont.sans(large ? 13.5 : reading.detail)).foregroundStyle(DesignPalette.ink).lineLimit(1)
                    .minimumScaleFactor(0.85)
                if width != nil { Spacer(minLength: 0) }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(reading.secondary)
            }
            .padding(.leading, 10).padding(.trailing, 8).frame(minWidth: width, maxWidth: maxWidth ?? width)
            .fixedSize(horizontal: maxWidth != nil, vertical: false).frame(minHeight: reading.enlarged || large ? 32 : 28)
            .background(RoundedRectangle(cornerRadius: large ? 8 : 7).fill(DesignPalette.surface))
            .overlay(RoundedRectangle(cornerRadius: large ? 8 : 7).strokeBorder(DesignPalette.hair, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(title).accessibilityValue(current)
    }
}

/// Segmented control on c0 with a surface selected pill. Left and right arrows move the selection when a segment has focus.
struct DesignSegmented<Value: Hashable>: View {
    @Environment(\.designReading) private var reading
    let title: String
    @Binding var selection: Value
    let choices: [DesignChoice<Value>]
    /// 13.5 pt labels, as on the Appearance page.
    var large = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(choices) { choice in
                let selected = choice.value == selection
                Button {
                    selection = choice.value
                } label: {
                    HStack(spacing: 6) {
                        // The ring keeps a pale dot, such as cool white, visible on a light ground.
                        if let dot = choice.dot {
                            Circle().fill(dot).overlay { Circle().strokeBorder(DesignPalette.ink3, lineWidth: 1) }.frame(width: 9, height: 9)
                        }
                        Text(choice.label).font(DesignFont.sans(large ? 13.5 : reading.detail, selected ? .medium : .regular))
                            .foregroundStyle(selected ? DesignPalette.ink : reading.secondary).fixedSize()
                    }
                    .padding(.horizontal, 12).frame(minHeight: 24)
                    .background { if selected { RoundedRectangle(cornerRadius: 6).fill(DesignPalette.segment).shadow(color: .black.opacity(0.12), radius: 0.5, y: 1) } }
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice.label).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.sel))
        .onKeyPress(.leftArrow) { step(-1) }
        .onKeyPress(.rightArrow) { step(1) }
        .accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        guard let index = choices.firstIndex(where: { $0.value == selection }) else { return .ignored }
        let next = min(max(index + offset, 0), choices.count - 1)
        selection = choices[next].value
        return .handled
    }
}

struct DesignKbd: View {
    @Environment(\.designReading) private var reading
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(DesignFont.mono(reading.detail)).foregroundStyle(DesignPalette.ink).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(DesignPalette.hair).offset(y: 1)
                    RoundedRectangle(cornerRadius: 6).fill(DesignPalette.key)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DesignPalette.hair, lineWidth: 1))
            .accessibilityLabel(text)
    }
}

/// Primary (accent fill) and secondary (surface with a hair border) buttons, 28 pt high, radius 7.
struct DesignButtonStyle: ButtonStyle {
    @Environment(\.designReading) private var reading
    enum Kind { case primary, secondary }
    var kind: Kind = .secondary
    /// The 32 pt buttons in a page's title row and a sheet's footer.
    var large = false
    @Environment(\.isEnabled) private var isEnabled

    private func labelColour(_ role: ButtonRole?) -> Color {
        if kind == .primary { return DesignPalette.onAccent }
        return role == .destructive ? DesignPalette.danger : DesignPalette.ink
    }

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: large ? 8 : 7)
        configuration.label
            .font(DesignFont.sans(large ? 13.5 : reading.detail, .medium))
            .foregroundStyle(labelColour(configuration.role))
            .padding(.horizontal, large ? 13 : 10).frame(minHeight: reading.enlarged || large ? 32 : 28)
            .background(shape.fill(kind == .primary ? DesignPalette.accent : DesignPalette.surface))
            .overlay { shape.strokeBorder(kind == .secondary ? DesignPalette.hair : DesignPalette.accentMark, lineWidth: 1) }
            .overlay { if configuration.isPressed { shape.fill(Color.black.opacity(0.1)) } }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
    }
}

extension ButtonStyle where Self == DesignButtonStyle {
    static var designPrimary: DesignButtonStyle { DesignButtonStyle(kind: .primary) }
    static var designSecondary: DesignButtonStyle { DesignButtonStyle(kind: .secondary) }
    static var designPrimaryLarge: DesignButtonStyle { DesignButtonStyle(kind: .primary, large: true) }
    static var designSecondaryLarge: DesignButtonStyle { DesignButtonStyle(kind: .secondary, large: true) }
}

// MARK: Navigation

/// A navigation row: SF Symbol, title, selected on the sel tint. Sidebar and modal-nav rows share the native sidebar sizing, a 16 pt regular monochrome symbol in a 34 pt row.
struct DesignNavRow: View {
    @Environment(\.designReading) private var reading
    let title: String
    let symbol: String
    /// Drawn in place of `symbol` where SF Symbols has no match for the design.
    var glyph: SidebarGlyph?
    var selected = false
    var height: CGFloat = 34
    /// A small accent dot at the trailing edge: something new is waiting on this page.
    var badge: String?
    /// The main window draws larger rows than the Settings modal.
    var titleSize: CGFloat?
    var symbolSize: CGFloat = 16
    var symbolColour: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                icon.foregroundStyle(selected ? DesignPalette.ink : symbolColour ?? reading.secondary).frame(width: 20).accessibilityHidden(true)
                Text(title).font(DesignFont.sans(titleSize ?? reading.body, .medium)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if badge != nil { Circle().fill(DesignPalette.accentMark).frame(width: 8, height: 8).accessibilityHidden(true) }
            }
            .padding(.horizontal, 10).frame(minHeight: height)
            .background { if selected { RoundedRectangle(cornerRadius: 8).fill(DesignPalette.sel) } }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge.map { "\(title), \($0)" } ?? title).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var icon: some View {
        if let glyph {
            SidebarGlyphShape(glyph: glyph).stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                .frame(width: symbolSize + 3, height: symbolSize + 3)
        } else {
            Image(systemName: symbol).symbolRenderingMode(.monochrome).font(.system(size: symbolSize, weight: .regular))
        }
    }
}

/// The round close control in a modal's corner.
struct DesignCloseButton: View {
    var label = "Close"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(DesignPalette.ink2)
                .frame(width: 28, height: 28).background(Circle().fill(DesignPalette.sel)).contentShape(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }
}
