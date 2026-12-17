import SwiftUI

/// A shortcut as she'd do it: keys as keycaps, what she does between them in words.
struct Recipe: View {
    enum Step: Hashable {
        case cap(String)
        case action(String)
    }

    private let steps: [Step]

    init(_ steps: Step...) {
        self.steps = steps
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                if index > 0 { Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary) }
                switch step {
                case .cap(let name):
                    Text(name)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary.opacity(0.5)))
                case .action(let words):
                    Text(words).foregroundStyle(.secondary)
                }
            }
        }
    }
}
