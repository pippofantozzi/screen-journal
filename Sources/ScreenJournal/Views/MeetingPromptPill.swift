import AppKit
import JournalCore
import SwiftUI

/// Silent, screen-share-invisible floating pill asking whether to record a detected meeting or keep a quiet recording going.
struct MeetingPromptPillView: View {
    let controller: MeetingController
    @Environment(\.language) private var language

    var body: some View {
        Group {
            if controller.showStillGoingPrompt {
                stillGoingContent
            } else if let detected = controller.activePrompt {
                detectedContent(detected)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.black.opacity(0.90))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
        .foregroundStyle(.white)
        .fixedSize()
    }

    private func detectedContent(_ detected: DetectedMeeting) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
                Text(language("Looks like you're in a meeting in %@. Record it?", detected.appName))
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
            }
            HStack(spacing: 8) {
                Button(action: controller.acceptDetectedPrompt) {
                    Label(language("Record"), systemImage: "record.circle")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.red))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button(language("Not now"), action: controller.dismissPrompt)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(.white.opacity(0.14)))
                    .buttonStyle(.plain)

                Spacer(minLength: 4)

                Button(language("Don't ask for this app"), action: controller.muteDetectedApp)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.6))
                    .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 380)
    }

    private var stillGoingContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .foregroundStyle(.orange)
            Text(language("Still in a meeting?"))
                .font(.callout.weight(.medium))
            Button(language("Keep Recording"), action: controller.confirmStillGoing)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(.white.opacity(0.16)))
                .buttonStyle(.plain)
            Button(language("Stop & Process")) {
                Task { await controller.stopRecordingAndProcess() }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.red))
            .buttonStyle(.plain)
        }
    }
}

/// Non-activating panel positioned top-right; `sharingType = .none` keeps it invisible during screen shares.
@MainActor
final class MeetingPromptPillPanel {
    private static let size = CGSize(width: 430, height: 100)
    private let panel: NSPanel

    init(controller: MeetingController) {
        panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = MeetingFirstClickHostingView(
            rootView: Localized {
                MeetingPromptPillView(controller: controller)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        )
    }

    func show() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: frame.maxX - Self.size.width - 16, y: frame.maxY - Self.size.height - 12))
        }
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}

private final class MeetingFirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
