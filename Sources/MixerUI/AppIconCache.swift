import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Resolves each app's icon once, from its bundle on disk, and keeps it.
///
/// Rows hold the resolved `NSImage`, so a body re-evaluation never touches the file system.
@MainActor
enum AppIconCache {
    private static var cache: [String: NSImage] = [:]
    private static let systemSoundsID = "com.apple.audio.SystemSoundServer"

    static func icon(for bundleURL: URL?, sourceID: String? = nil) -> NSImage {
        let key = bundleURL?.path ?? (sourceID == systemSoundsID ? "system:\(systemSoundsID)" : "")
        if let hit = cache[key] { return hit }
        let image: NSImage
        // Resolve symlinks (e.g. /Applications/Safari.app on recent macOS) so the icon has
        // no alias badge.
        if let resolved = bundleURL?.resolvingSymlinksInPath(), FileManager.default.fileExists(atPath: resolved.path) {
            image = NSWorkspace.shared.icon(forFile: resolved.path)
        } else if sourceID == systemSoundsID {
            image = makeSystemSoundsIcon()
        } else {
            image = NSWorkspace.shared.icon(for: .applicationBundle)
        }
        image.size = NSSize(width: 64, height: 64)
        cache[key] = image
        return image
    }

    private static func makeSystemSoundsIcon() -> NSImage {
        let size = NSSize(width: 64, height: 64)
        let image = NSImage(size: size, flipped: false) { rect in
            let inset = rect.insetBy(dx: 5, dy: 5)
            let radius = inset.width * 0.225
            let path = NSBezierPath(roundedRect: inset, xRadius: radius, yRadius: radius)
            let gradient = NSGradient(
                starting: NSColor(calibratedRed: 0.48, green: 0.50, blue: 0.56, alpha: 1),
                ending: NSColor(calibratedRed: 0.32, green: 0.34, blue: 0.40, alpha: 1)
            )
            gradient?.draw(in: path, angle: -90)
            NSColor.white.withAlphaComponent(0.18).setStroke()
            path.lineWidth = 1.5
            path.stroke()

            let config = NSImage.SymbolConfiguration(pointSize: 24, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let symbol = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "System Sounds")?
                .withSymbolConfiguration(config) {
                let symSize = symbol.size
                let origin = NSPoint(x: rect.midX - symSize.width / 2, y: rect.midY - symSize.height / 2)
                symbol.draw(in: NSRect(origin: origin, size: symSize))
            }
            return true
        }
        return image
    }
}
