import AppKit
import SwiftUI

/// A dark capsule's home: floats at the bottom of the screen she's on, over every app, without taking focus.
@MainActor
final class PillPanel {
    /// Room around the capsule for its glow, timer, and longer notices.
    private static let size = CGSize(width: 380, height: 80)
    private let panel: NSPanel
    private let takesClicks: () -> Bool

    /// `takesClicks` is asked each time the pill shows: true while it has buttons to press.
    init<Content: View>(takesClicks: @escaping () -> Bool, content: Content) {
        panel = NSPanel(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        self.takesClicks = takesClicks
        // Above full-screen browsers and video players, which can raise their own windows past the status bar.
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = FirstClickHostingView(rootView: Localized { content })
    }

    /// On the screen she's working on, just above the Dock.
    func show() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: frame.midX - Self.size.width / 2, y: frame.minY + 8))
        }
        panel.ignoresMouseEvents = !takesClicks()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}

/// A click on a button in the pill acts at once, though the pill's panel never becomes key.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

extension View {
    /// The capsule every pill is drawn in, glowing as loud as `glow` (0–1).
    func pillChrome(glow: Float = 0) -> some View {
        padding(.horizontal, 14)
            .frame(height: 40)
            .background(Capsule().fill(.black.opacity(0.88)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
            .shadow(color: .accentColor.opacity(Double(glow)), radius: 6 + CGFloat(glow) * 14)
            .foregroundStyle(.white)
            .fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A small symbol button inside a pill.
    func pillButton(_ symbol: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.weight(.semibold)).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }
}
