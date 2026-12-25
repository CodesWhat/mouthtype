import SwiftUI

/// The pill styles as picture tiles: a wallpaper swatch with the real pill drawn on it, the name
/// under it, and an accent ring on the selected one. Each tile is a button so Space picks it, and Left and Right step through them.
struct AppearanceStylePicker: View {
    /// The skin in use. Glass shows as Classic with its switch on.
    let selection: PillSkinKind
    var readout: PillReadoutColour = .default
    var wallpaper: PreviewWallpaper = .dark
    /// The pill size the thumbnails are drawn at.
    var size: PillSize = .standard
    let onSelect: (PillSkinKind) -> Void

    var body: some View {
        HStack(spacing: 12) {
            ForEach(PillSkinKind.pickerKinds, id: \.rawValue) { skin in
                // The Classic tile draws whichever of Classic or Glass is in use.
                let drawn = skin == .classic && selection == .glass ? PillSkinKind.glass : skin
                AppearanceStyleTile(
                    skin: skin, drawn: drawn, readout: readout, wallpaper: wallpaper, size: size, selected: skin == selection.pickerKind
                ) { onSelect(skin) }
            }
        }
        // Room for the ring round the picked tile.
        .padding(.top, 4)
        .onKeyPress(.leftArrow) { step(-1) }
        .onKeyPress(.rightArrow) { step(1) }
        .accessibilityElement(children: .contain).accessibilityLabel("Pill style")
        .accessibilityIdentifier("settings-pill-style")
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        let all = PillSkinKind.pickerKinds
        guard let index = all.firstIndex(of: selection.pickerKind) else { return .ignored }
        let next = min(max(index + offset, 0), all.count - 1)
        if next != index { onSelect(all[next]) }
        return .handled
    }
}

private struct AppearanceStyleTile: View {
    let skin: PillSkinKind
    let drawn: PillSkinKind
    let readout: PillReadoutColour
    let wallpaper: PreviewWallpaper
    let size: PillSize
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                AppearanceStyleArt(skin: drawn, readout: readout, wallpaper: wallpaper, size: size)
                    .frame(maxWidth: .infinity).frame(height: AppearanceStyleArt.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesignPalette.hair2, lineWidth: 1))
                    .overlay {
                        if selected { RoundedRectangle(cornerRadius: 13).strokeBorder(DesignPalette.ink, lineWidth: 2).padding(-4) }
                    }
                    .accessibilityHidden(true)
                Text(skin.title).font(DesignFont.sans(14, .medium)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(skin.title) pill style")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings-pill-style-" + skin.rawValue)
    }
}

/// The real pill for a tile: the same still `SettingsPillImage` draws for the preview, in the recording state with a level, trimmed
/// to the pill itself so it can be scaled to fit the tile. Static, never animated. A Glass pill shows the tint the offscreen
/// renderer draws in the material's place; the live preview above it has the real material.
@MainActor enum PillTileImage {
    private static var cache: [String: NSImage] = [:]

    static func image(skin: PillSkinKind, readout: PillReadoutColour, wallpaper: PreviewWallpaper, size: PillSize = .standard) -> NSImage? {
        let key = "\(skin.rawValue)-\(readout.rawValue)-\(wallpaper.rawValue)-\(size.rawValue)"
        if let cached = cache[key] { return cached }
        guard let full = SettingsPillImage.make(skin: skin, size: size, readout: readout, wallpaper: wallpaper),
            let cg = full.cgImage(forProposedRect: nil, context: nil, hints: nil), let box = opaqueBounds(cg),
            let part = cg.cropping(to: box)
        else { return nil }
        let image = NSImage(cgImage: part, size: NSSize(width: CGFloat(part.width) / 2, height: CGFloat(part.height) / 2))
        cache[key] = image
        return image
    }

    /// The pixels holding anything drawn, with a pixel of margin.
    static func opaqueBounds(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let data = context.data
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where bytes[(y * width + x) * 4 + 3] > 8 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // The context's rows are stored top first, as CGImage cropping counts them.
        return CGRect(
            x: max(0, minX - 1), y: max(0, minY - 1), width: min(width, maxX + 2) - max(0, minX - 1),
            height: min(height, maxY + 2) - max(0, minY - 1))
    }
}

/// The pill for each style on the swatch the preview is showing, so the tile follows Light and Dark.
private struct AppearanceStyleArt: View {
    let skin: PillSkinKind
    let readout: PillReadoutColour
    let wallpaper: PreviewWallpaper
    let size: PillSize

    static let height: CGFloat = 62

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: skin == .notch ? .top : .center) {
                if let swatch = PreviewSwatch.image(wallpaper, size: proxy.size) {
                    Image(decorative: swatch, scale: 2).resizable().frame(width: proxy.size.width, height: proxy.size.height)
                }
                if let image = PillTileImage.image(skin: skin, readout: readout, wallpaper: wallpaper, size: size) {
                    pill(image, in: proxy.size)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    /// Fitted inside the tile, never larger than drawn. Hi-Fi is pixel art, so it is shown at exactly half size (one device pixel
    /// an art pixel on a Retina display) whenever that fits.
    @ViewBuilder private func pill(_ image: NSImage, in tile: CGSize) -> some View {
        let room = CGSize(width: tile.width - (skin == .notch ? 6 : 12), height: tile.height - 10)
        let half = CGSize(width: image.size.width / 2, height: image.size.height / 2)
        if skin == .hifi, half.width <= room.width, half.height <= room.height {
            Image(nsImage: image).resizable().interpolation(.none).frame(width: half.width, height: half.height)
        } else {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                .frame(maxWidth: min(image.size.width, room.width), maxHeight: min(image.size.height, room.height))
        }
    }
}
