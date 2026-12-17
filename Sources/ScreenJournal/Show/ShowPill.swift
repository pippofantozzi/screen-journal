import JournalCore
import SwiftUI

/// Recording: a red dot swelling with her voice, the time, how many frames she has marked, then done and delete.
/// Writing: a slow pulse. Something off, or the prompt copied: one line.
struct ShowPill: View {
    let controller: ShowController
    @Environment(\.language) private var language

    var body: some View {
        HStack(spacing: 10) {
            switch controller.phase {
            case .recording:
                Circle().fill(Color(cgColor: ShowInk.color))
                    .frame(width: 10, height: 10)
                    .scaleEffect(1 + CGFloat(controller.level) * 0.8)
                    .animation(.spring(response: 0.18, dampingFraction: 0.7), value: controller.level)
                Text(DictationClock.format(controller.elapsedSeconds))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(controller.isNearLimit ? .orange : .white.opacity(0.75))
                if controller.frameCount > 0 {
                    Label("\(controller.frameCount)", systemImage: "photo")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .labelStyle(.titleAndIcon)
                        .contentTransition(.numericText())
                }
                pillButton("checkmark", language("Done"), action: controller.toggle)
                pillButton("trash", language("Delete"), action: controller.cancel)
            case .working:
                TimelineView(.animation) { context in
                    Image(systemName: "ellipsis")
                        .font(.callout.weight(.semibold))
                        .opacity(0.45 + 0.4 * sin(context.date.timeIntervalSinceReferenceDate * 5))
                }
            case .notice(let message):
                Text(message).font(.callout)
            case .idle:
                EmptyView()
            }
        }
        .pillChrome()
    }
}
