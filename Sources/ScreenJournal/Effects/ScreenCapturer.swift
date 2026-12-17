import CoreGraphics
import JournalCore
import ScreenCaptureKit

struct DisplayShot {
    let index: Int
    let bounds: CGRect
    let image: CGImage
}

/// Thin adapter over ScreenCaptureKit: one still per display, main display first, private apps blanked out.
enum ScreenCapturer {
    /// Pixels per point: enough for OCR of normal UI text at a fraction of full-Retina cost.
    static let scale = 1.5

    /// System UI drawn over her apps: notification banners (message previews), Control Center, password prompts.
    /// The Dock stays, since it also draws the wallpaper.
    static let overlays = SystemApps.ignored.subtracting(["com.apple.dock"])

    static func captureAll(excludingBundleIDs excluded: Set<String>) async throws -> [DisplayShot] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let hidden = hiddenApps(in: content, excluded: excluded)
        var shots: [DisplayShot] = []
        for (offset, display) in sorted(content.displays).enumerated() {
            shots.append(try await shot(of: display, index: offset + 1, hiding: hidden, scale: scale))
        }
        return shots
    }

    /// The display holding `point` (global, origin at the top left), as sharp as the display itself:
    /// a frame she marked is cropped to one window and read closely. nil when no display holds the point.
    static func capture(displayAt point: CGPoint, excludingBundleIDs excluded: Set<String>) async throws -> DisplayShot? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displays = sorted(content.displays)
        guard let offset = displays.firstIndex(where: { $0.frame.contains(point) }) else { return nil }
        return try await shot(of: displays[offset], index: offset + 1, hiding: hiddenApps(in: content, excluded: excluded), scale: 2)
    }

    private static func hiddenApps(in content: SCShareableContent, excluded: Set<String>) -> [SCRunningApplication] {
        content.applications.filter {
            excluded.contains($0.bundleIdentifier) || overlays.contains($0.bundleIdentifier)
                || $0.bundleIdentifier == Bundle.main.bundleIdentifier
        }
    }

    private static func sorted(_ displays: [SCDisplay]) -> [SCDisplay] {
        let main = CGMainDisplayID()
        return displays.sorted {
            ($0.displayID == main ? 0 : 1, $0.frame.minX) < ($1.displayID == main ? 0 : 1, $1.frame.minX)
        }
    }

    private static func shot(of display: SCDisplay, index: Int, hiding hidden: [SCRunningApplication], scale: Double) async throws -> DisplayShot {
        let filter = SCContentFilter(display: display, excludingApplications: hidden, exceptingWindows: [])
        let config = SCStreamConfiguration()
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        config.width = min(mode?.pixelWidth ?? display.width, Int(Double(display.width) * scale))
        config.height = min(mode?.pixelHeight ?? display.height, Int(Double(display.height) * scale))
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return DisplayShot(index: index, bounds: CGDisplayBounds(display.displayID), image: image)
    }
}
