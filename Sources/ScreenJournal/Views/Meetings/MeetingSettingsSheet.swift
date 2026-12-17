import JournalCore
import SwiftUI

/// How meetings are noticed, heard and kept.
struct MeetingSettingsSheet: View {
    let controller: MeetingController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.language) private var language
    @AppStorage(Preferences.meetingsAutoDetect) private var autoDetect = true
    @AppStorage(Preferences.meetingsLanguage) private var transcriptionLanguage = DictationLanguage.automatic.rawValue
    @AppStorage(Preferences.meetingsMicrophone) private var microphoneUID = ""
    @AppStorage(Preferences.meetingsAudioRetentionDays) private var audioRetentionDays = 30
    @State private var words = Preferences.currentMeetingsWords
    @State private var mutedApps = Preferences.currentMutedMeetingApps
    @State private var audioInputs = AudioInputs.available()

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(language("Detect meetings automatically"), isOn: $autoDetect)
                    Picker(language("Transcription language"), selection: $transcriptionLanguage) {
                        Text(language("Automatic")).tag(DictationLanguage.automatic.rawValue)
                        Text(language("Portuguese")).tag(DictationLanguage.portuguese.rawValue)
                        Text(language("English")).tag(DictationLanguage.english.rawValue)
                    }
                    Picker(language("Microphone"), selection: $microphoneUID) {
                        Text(language("System Default")).tag("")
                        if !audioInputs.isEmpty {
                            Divider()
                            ForEach(audioInputs) { Text($0.name).tag($0.id) }
                        }
                    }
                    Picker(language("Keep meeting audio for"), selection: $audioRetentionDays) {
                        Text(language("30 days")).tag(30)
                        Text(language("Forever")).tag(0)
                    }
                }

                Section(language("Words")) {
                    ChipField(items: $words, prompt: language("Add a name or term, then press Return"))
                }

                if !mutedApps.isEmpty {
                    Section(language("Muted apps")) {
                        ForEach(mutedApps, id: \.self) { bundleID in
                            LabeledContent(AppChips.name(of: bundleID)) {
                                Button(language("Ask again")) {
                                    controller.unmuteApp(bundleID: bundleID)
                                    mutedApps = Preferences.currentMutedMeetingApps
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(language("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 460, height: 440)
        .onChange(of: words) { UserDefaults.standard.set(words, forKey: Preferences.meetingsWords) }
    }
}
