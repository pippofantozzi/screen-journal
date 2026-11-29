import AppKit
import SwiftUI

/// A titled list of apps as removable chips, with a button to add more from Applications.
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
                    ForEach(apps, id: \.self) { chip($0) }
                }
            }
        }
    }

    private func chip(_ bundleID: String) -> some View {
        let name = Self.name(of: bundleID)
        return HStack(spacing: 4) {
            Text(name)
            Button { withAnimation { apps.removeAll { $0 == bundleID } } } label: {
                Image(systemName: "xmark").font(.caption2.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(language("Delete %@", name))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.secondary.opacity(0.18)))
        .help(bundleID)
    }

    private static func name(of bundleID: String) -> String {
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
