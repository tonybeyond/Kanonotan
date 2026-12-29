import AppKit

/// The sign of the app icon (AppIcon.icon/Assets/mind.svg), drawn for the menu bar, which gives it its color.
enum MenuMark: CaseIterable {
    /// Whole while a model serves; faint without one; the center comes last at a start; an exclamation mark after a failure.
    case ready, stopped, busy, failed

    static let images = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.draw()) })

    private func draw() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            let center = NSPoint(x: 9, y: 9), faint = 0.4
            func arc(_ radius: Double, _ alpha: Double) {
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: radius, startAngle: -90, endAngle: 180)
                (path.lineWidth, path.lineCapStyle) = (1.7, .round)
                NSColor.black.withAlphaComponent(alpha).setStroke()
                path.stroke()
            }
            func dot(_ x: Double, _ y: Double, _ radius: Double, _ alpha: Double) {
                NSColor.black.withAlphaComponent(alpha).setFill()
                NSBezierPath(ovalIn: NSRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)).fill()
            }
            let rest = self == .stopped ? 0.5 : 1
            arc(7.7, rest)
            dot(2.9, 2.9, 1.35, rest)
            if self == .failed {
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(x: 8.05, y: 4.6, width: 1.9, height: 5.4), xRadius: 0.95, yRadius: 0.95).fill()
                dot(9, 12.3, 1.15, 1)
            } else {
                arc(3.9, self == .busy ? faint : rest)
                dot(9, 9, 1.4, self == .busy ? faint : rest)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
