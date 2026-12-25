import SwiftUI

/// The sidebar outlines that SF Symbols doesn't draw as designed, on the drawing's 24-unit grid.
enum SidebarGlyph: CaseIterable {
    case home, stats, style, appearance

    static func forPage(_ page: SettingsPage) -> SidebarGlyph? {
        switch page {
        case .home: .home
        case .stats: .stats
        case .style: .style
        case .appearance: .appearance
        case .dictionary, .transforms: nil
        }
    }
}

struct SidebarGlyphShape: Shape {
    let glyph: SidebarGlyph

    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * unit, y: rect.minY + y * unit) }
        var path = Path()
        func line(_ points: [(CGFloat, CGFloat)]) {
            guard let first = points.first else { return }
            path.move(to: p(first.0, first.1))
            for point in points.dropFirst() { path.addLine(to: p(point.0, point.1)) }
        }
        switch glyph {
        case .home:
            line([(3, 11), (12, 4), (21, 11)])
            line([(5, 10), (5, 20), (10, 20), (10, 14), (14, 14), (14, 20), (19, 20), (19, 10)])
        case .stats:
            line([(4, 20), (4, 11), (8, 11), (8, 20)])
            line([(10, 20), (10, 5), (14, 5), (14, 20)])
            line([(16, 20), (16, 13), (20, 13), (20, 20)])
            line([(2, 20), (22, 20)])
        case .style:
            line([(3, 19), (9, 5), (15, 19)])
            line([(5, 15), (13, 15)])
            line([(17, 11), (22, 11)])
            line([(19.5, 11), (19.5, 19)])
        case .appearance:
            path.addRoundedRect(
                in: CGRect(origin: p(2, 7), size: CGSize(width: 20 * unit, height: 10 * unit)), cornerSize: CGSize(width: 5 * unit, height: 5 * unit))
        }
        return path
    }
}
