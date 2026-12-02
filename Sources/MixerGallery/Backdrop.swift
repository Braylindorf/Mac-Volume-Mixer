import AppKit
import SwiftUI

/// What the panel floats over. Glass must stay legible on all of these.
/// - photo: a bright, colorful system wallpaper.
/// - dark: a dark wallpaper.
/// - busy: hard edges, a spectrum band, big type and fine lines. A smooth gradient hides
///   weak glass; this does not.
/// - white / black: worst cases for contrast in each direction.
enum BackdropKind: String, CaseIterable {
    case photo, dark, busy, white, black
}

struct Backdrop: View {
    let kind: BackdropKind

    var body: some View {
        switch kind {
        case .photo: wallpaper(Self.photoPath, fallback: .orange)
        case .dark: wallpaper(Self.darkPath, fallback: .indigo)
        case .busy: BusyBackdrop()
        case .white: Color.white
        case .black: Color.black
        }
    }

    static let photoPath = "/System/Library/Desktop Pictures/Sonoma.heic"
    static let darkPath = firstExisting([
        NSHomeDirectory() + "/Library/Application Support/com.apple.mobileAssetDesktop/Big Sur Night Grasses.heic",
        NSHomeDirectory() + "/Library/Application Support/com.apple.mobileAssetDesktop/Big Sur Dark.heic",
        "/System/Library/Desktop Pictures/.thumbnails/Motion Blue Dark.heic",
    ])

    private static func firstExisting(_ paths: [String]) -> String {
        paths.first { FileManager.default.fileExists(atPath: $0) } ?? paths[0]
    }

    @ViewBuilder
    private func wallpaper(_ path: String, fallback: Color) -> some View {
        if let image = NSImage(contentsOfFile: path) {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
        } else {
            fallback
        }
    }
}

private struct BusyBackdrop: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 36
            for row in 0...Int(size.height / cell) {
                for col in 0...Int(size.width / cell) {
                    let r = CGRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                    ctx.fill(Path(r), with: .color((row + col).isMultiple(of: 2) ? Color(white: 0.97) : Color(white: 0.12)))
                }
            }
            // Diagonal spectrum band.
            for i in 0..<28 {
                let hue = Double(i) / 28
                var p = Path()
                let x = CGFloat(i) * 34 - 120
                p.move(to: CGPoint(x: x, y: size.height * 0.15))
                p.addLine(to: CGPoint(x: x + 34, y: size.height * 0.15))
                p.addLine(to: CGPoint(x: x + 34 + 260, y: size.height * 0.85))
                p.addLine(to: CGPoint(x: x + 260, y: size.height * 0.85))
                p.closeSubpath()
                ctx.fill(p, with: .color(Color(hue: hue, saturation: 0.85, brightness: 0.95)))
            }
            // Big type.
            let words = ["Volume", "Mixer", "Glass", "Legible"]
            for (i, w) in words.enumerated() {
                ctx.draw(Text(w).font(.system(size: 92, weight: .black)).foregroundStyle(i.isMultiple(of: 2) ? .black : .white),
                         at: CGPoint(x: size.width * (i.isMultiple(of: 2) ? 0.3 : 0.7), y: size.height * (0.15 + 0.23 * CGFloat(i))))
            }
            // Bullseye.
            let c = CGPoint(x: size.width * 0.78, y: size.height * 0.7)
            for k in stride(from: 160, to: 0, by: -16) {
                let r = CGFloat(k)
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                         with: .color(k / 16 % 2 == 0 ? .black : .yellow))
            }
        }
    }
}
