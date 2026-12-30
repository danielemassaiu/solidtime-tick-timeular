import AppKit
import SwiftUI

/// Idle: a monochrome template icon. Running: a filled pill in the project color with the elapsed time.
struct StatusLabel: View {
    let model: AppModel

    var body: some View {
        if let running = model.timer.running {
            let color = model.project(running.projectId).flatMap { NSColor(hex: $0.color) } ?? .systemRed
            let elapsed = formatDuration(model.now.timeIntervalSince(running.start))
            Image(nsImage: StatusImage.running(color: color, text: elapsed))
                .accessibilityLabel("Timer running, \(elapsed)")
        } else {
            Image(systemName: "stopwatch")
                .accessibilityLabel("No timer running")
        }
    }
}

enum StatusImage {
    static func running(color: NSColor, text: String) -> NSImage {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        let ink: NSColor = luminance > 0.6 ? .black : .white
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: ink,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let size = NSSize(width: ceil(textSize.width) + 24, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let pill = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
            rgb.setFill()
            pill.fill()
            // Keeps pale colors visible on a light menu bar and dark ones on a dark bar.
            ink.withAlphaComponent(0.55).setStroke()
            pill.stroke()
            ink.setFill()
            let play = NSBezierPath()
            play.move(to: NSPoint(x: 7, y: 5))
            play.line(to: NSPoint(x: 14, y: 9))
            play.line(to: NSPoint(x: 7, y: 13))
            play.fill()
            (text as NSString).draw(at: NSPoint(x: 18, y: (rect.height - textSize.height) / 2), withAttributes: attributes)
            return true
        }
        image.isTemplate = false
        return image
    }

    static func dot(_ hex: String) -> NSImage {
        let color = NSColor(hex: hex) ?? .gray
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

extension NSColor {
    convenience init?(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard digits.count == 6, let v = UInt32(digits, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}
