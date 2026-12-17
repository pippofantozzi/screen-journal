import AppKit
import JournalCore
import SwiftUI

/// A removable capsule: an excluded app, a word, a keyword.
struct Chip: View {
    let text: String
    var help = ""
    let remove: () -> Void
    @Environment(\.language) private var language

    var body: some View {
        HStack(spacing: 4) {
            Text(text)
            Button(action: remove) {
                Image(systemName: "xmark").font(.caption2.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(language("Delete %@", text))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(.quaternary))
        .help(help)
    }
}

/// Her own short list of words: chips over the line that adds one on Return.
struct ChipField: View {
    @Binding var items: [String]
    let prompt: String
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !items.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(items, id: \.self) { item in
                        Chip(text: item) { withAnimation { items.removeAll { $0 == item } } }
                    }
                }
            }
            TextField("", text: $draft, prompt: Text(prompt))
                .labelsHidden()
                .onSubmit {
                    withAnimation { items = DictationWords.adding(draft, to: items) }
                    draft = ""
                }
        }
    }
}

/// A titled list of apps as chips, with a button to add more from Applications.
struct AppChips: View {
    let title: String
    @Binding var apps: [String]
    @Environment(\.language) private var language

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Button(language("Add App…"), action: pickApp)
            }
            if !apps.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(apps, id: \.self) { bundleID in
                        Chip(text: Self.name(of: bundleID), help: bundleID) {
                            withAnimation { apps.removeAll { $0 == bundleID } }
                        }
                    }
                }
            }
        }
    }

    static func name(of bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path)
        }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }

    private func pickApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(filePath: "/Applications")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let bundleID = Bundle(url: url)?.bundleIdentifier, !apps.contains(bundleID) else { continue }
            withAnimation { apps.append(bundleID) }
        }
    }
}

/// Copies what `text` returns and says so for a moment.
struct CopyButton: View {
    let title: String
    let text: () async -> String
    @State private var copied = false
    @Environment(\.language) private var language

    var body: some View {
        Button {
            Task {
                Clipboard.write(await text())
                withAnimation(.spring(duration: 0.3)) { copied = true }
                try? await Task.sleep(for: .seconds(2))
                withAnimation(.spring(duration: 0.3)) { copied = false }
            }
        } label: {
            Label(copied ? language("Copied") : title, systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
    }
}

/// A shortcut as she'd do it: keys as keycaps, what she does between them in words.
struct Recipe: View {
    enum Step: Hashable {
        case key(String)
        case action(String)
    }

    let steps: [Step]

    init(_ steps: Step...) { self.steps = steps }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                if index > 0 { Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary) }
                switch step {
                case .key(let name):
                    Text(name)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary))
                case .action(let words):
                    Text(words).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Lays children out left to right, wrapping onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
        var y: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows = [Row()]
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if !rows[rows.count - 1].indices.isEmpty && rows[rows.count - 1].width + spacing + size.width > width {
                let last = rows[rows.count - 1]
                rows.append(Row(y: last.y + last.height + spacing))
            }
            let gap = rows[rows.count - 1].indices.isEmpty ? 0 : spacing
            rows[rows.count - 1].indices.append(index)
            rows[rows.count - 1].width += gap + size.width
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
        }
        return rows
    }
}
