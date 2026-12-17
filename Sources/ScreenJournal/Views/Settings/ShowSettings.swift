import JournalCore
import SwiftUI

/// How a Show & Tell is made, what it still needs to work, and the recent ones to copy again.
struct ShowSettings: View {
    let show: ShowController
    @Environment(\.language) private var language
    @State private var screenAllowed = SystemAccess.hasScreenAccess
    @State private var micAllowed = Microphone.isAllowed

    var body: some View {
        Form {
            Section {
                needs
                if show.shortcutWorks {
                    LabeledContent(language("Record")) {
                        Recipe(.key(GlobalHotKey.show.label), .action(language("speak")), .key(GlobalHotKey.show.label), .key("⌘V"))
                    }
                } else {
                    LabeledContent(language("Record")) {
                        Button(language("Start")) { show.toggle() }
                    }
                    Text(language("Another app uses %@.", GlobalHotKey.show.label)).foregroundStyle(.secondary)
                }
                LabeledContent(language("Mark")) { Recipe(.action(language("hold")), .key("⇧"), .action(language("drag"))) }
                LabeledContent(language("Pin")) { Recipe(.action(language("hold")), .key("⇧"), .action(language("click"))) }
            }

            if !show.shows.isEmpty {
                Section {
                    ForEach(show.shows) { row($0) }
                } header: {
                    Text(language("Recent"))
                }
            }
        }
        .formStyle(.grouped)
        // Grants are given in System Settings; the rows go away as soon as they are.
        .task {
            while !Task.isCancelled {
                screenAllowed = SystemAccess.hasScreenAccess
                micAllowed = Microphone.isAllowed
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Only what's missing, each with the one button that fixes it.
    @ViewBuilder private var needs: some View {
        if SpeechGateway.configured() == nil {
            LabeledContent(language("AI")) { Text(language("Connect AI in Settings → General.")).foregroundStyle(.secondary) }
        }
        if !screenAllowed {
            LabeledContent(language("Screen Recording")) {
                Button(language("Allow…"), action: SystemAccess.requestScreenAccess)
            }
        }
        if !micAllowed {
            LabeledContent(language("Microphone")) {
                Button(language("Allow…")) {
                    Task { if Microphone.wasAsked { Microphone.openPrivacyPane() } else { _ = await Microphone.requestAccess() } }
                }
            }
        }
    }

    private func row(_ record: Show.Record) -> some View {
        HStack(spacing: 10) {
            thumbnail(of: record)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title.isEmpty ? language("Show & Tell") : record.title).lineLimit(1)
                Text(summary(of: record)).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if record.narration == nil {
                Button(language("Retry")) { show.retry(record) }
            } else {
                Button(language("Copy")) { show.copy(record) }
            }
            icon("folder", language("Show in Finder")) { show.reveal(record) }
            icon("trash", language("Delete")) { show.delete(record) }
        }
    }

    private func summary(of record: Show.Record) -> String {
        let when = record.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.locale))
        let frames = record.frames.count == 1 ? language("1 frame") : language("%@ frames", "\(record.frames.count)")
        return [when, DictationClock.format(record.duration), frames].joined(separator: " · ")
    }

    @ViewBuilder private func thumbnail(of record: Show.Record) -> some View {
        let first = record.frames.first.map { ShowStore.folder(of: record.id).appending(path: $0.file) }
        if let first, let image = ImageCodec.preview(at: first, maxPixelSize: 160) {
            Image(decorative: image, scale: 2)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 56, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 56, height: 36)
        }
    }

    private func icon(_ symbol: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .accessibilityLabel(name)
            .help(name)
    }
}
