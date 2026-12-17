import JournalCore
import SwiftUI

/// What the journal captures, what it never does, and how an agent gets to it.
struct JournalSettings: View {
    let model: AppModel
    @AppStorage(Preferences.interval) private var interval = Preferences.defaultInterval
    @AppStorage(Preferences.retentionDays) private var retentionDays = 30
    @AppStorage(Preferences.autoTidy) private var autoTidy = true
    @Environment(\.language) private var language
    @State private var excludedApps = Preferences.currentExcludedApps
    @State private var excludedKeywords = Preferences.currentExcludedKeywords

    var body: some View {
        Form {
            Section(language("Capture")) {
                Picker(language("Take a snapshot every"), selection: $interval) {
                    ForEach(Preferences.intervalOptions, id: \.self) { Text(language("%@ seconds", "\(Int($0))")).tag($0) }
                }
                Stepper(language("Keep the last %@ days", "\(retentionDays)"), value: $retentionDays, in: 3...180, step: 1)
                Toggle(language("Slim screenshots after 2 days"), isOn: $autoTidy)
            }

            Section(language("Never captured")) {
                AppChips(title: language("Apps"), apps: $excludedApps)
                VStack(alignment: .leading, spacing: 8) {
                    Text(language("Windows whose title has"))
                    ChipField(items: $excludedKeywords, prompt: language("e.g. bank name or portal, then press Return"))
                }
            }

            Section {
                LabeledContent(language("Prompt for your agent")) {
                    CopyButton(title: language("Copy")) {
                        AgentBrief.prompt(root: JournalLocation.link.path, language: language)
                    }
                }
                LabeledContent(language("Journal folder")) {
                    Button(language("Open"), action: model.openFolder)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: excludedApps) { UserDefaults.standard.set(excludedApps, forKey: Preferences.excludedApps) }
        .onChange(of: excludedKeywords) { UserDefaults.standard.set(excludedKeywords, forKey: Preferences.excludedKeywords) }
    }
}
