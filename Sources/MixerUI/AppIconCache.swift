import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Resolves each app's icon once, from its bundle on disk, and keeps it.
///
/// Rows hold the resolved `NSImage`, so a body re-evaluation never touches the file system.
@MainActor
enum AppIconCache {
    private static var cache: [String: NSImage] = [:]

    static func icon(for bundleURL: URL?) -> NSImage {
        let key = bundleURL?.path ?? ""
        if let hit = cache[key] { return hit }
        let image: NSImage
        // Resolve symlinks (e.g. /Applications/Safari.app on recent macOS) so the icon has
        // no alias badge.
        if let resolved = bundleURL?.resolvingSymlinksInPath(), FileManager.default.fileExists(atPath: resolved.path) {
            image = NSWorkspace.shared.icon(forFile: resolved.path)
        } else {
            image = NSWorkspace.shared.icon(for: .applicationBundle)
        }
        image.size = NSSize(width: 64, height: 64)
        cache[key] = image
        return image
    }
}
