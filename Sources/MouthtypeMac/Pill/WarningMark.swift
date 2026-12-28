import AppKit
import QuartzCore

/// The warning sign an error carries, so it reads without its colour: a triangle `size` tall with an exclamation mark
/// cut into it in the colour behind it.
enum WarningMark {
    /// The stroke that rounds the triangle's corners.
    static let stroke: CGFloat = 1.5

    /// The triangle and its mark centred on `centre`, apex up: up the y axis, or down it in a flipped view.
    static func paths(centre: CGPoint, size s: CGFloat, flipped: Bool = false) -> (triangle: CGPath, mark: CGPath) {
        let up: CGFloat = flipped ? -1 : 1
        let triangle = CGMutablePath()
        triangle.move(to: CGPoint(x: centre.x, y: centre.y + up * s / 2))
        triangle.addLine(to: CGPoint(x: centre.x + s / 2 + 1, y: centre.y - up * s / 2))
        triangle.addLine(to: CGPoint(x: centre.x - s / 2 - 1, y: centre.y - up * s / 2))
        triangle.closeSubpath()
        let width = max(2, s * 0.14)
        let mark = CGMutablePath()
        for (from, to) in [(s / 2 - 0.66 * s, s / 2 - 0.32 * s), (-s / 2 + 0.05 * s, -s / 2 + 0.22 * s)] {
            let rect = CGRect(x: centre.x - width / 2, y: min(centre.y + up * from, centre.y + up * to), width: width, height: to - from)
            mark.addRoundedRect(in: rect, cornerWidth: 1, cornerHeight: min(1, rect.height / 2))
        }
        return (triangle, mark)
    }
}

/// The warning sign as layers: position it by its centre.
@MainActor
struct WarningMarkLayer {
    let layer = CALayer()
    private let triangle = CAShapeLayer()
    private let mark = CAShapeLayer()

    init() {
        layer.addSublayer(triangle)
        layer.addSublayer(mark)
        triangle.lineWidth = WarningMark.stroke
        triangle.lineJoin = .round
    }

    var all: [CALayer] { [layer, triangle, mark] }

    func set(size: CGFloat, color: NSColor, behind: NSColor) {
        let paths = WarningMark.paths(centre: .zero, size: size)
        triangle.path = paths.triangle
        mark.path = paths.mark
        triangle.fillColor = color.cgColor
        triangle.strokeColor = color.cgColor
        mark.fillColor = behind.cgColor
    }
}
