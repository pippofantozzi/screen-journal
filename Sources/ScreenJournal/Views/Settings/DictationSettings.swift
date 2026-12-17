import JournalCore
import SwiftUI

/// The key that starts dictation, the microphone and language, the words it should know, and what it still needs to work.
struct DictationSettings: View {
    let dictation: DictationController
    @AppStorage(Preferences.dictationKey) private var key = DictationKey.rightCommand
    @AppStorage(Preferences.dictationLanguage) private var spoken = DictationLanguage.default
    @AppStorage(Preferences.dictationMicrophone) private var microphoneUID = ""
    @Environment(\.language) private var language
    @State private var words = Preferences.currentDictationWords
    @State private var inputs = AudioInputs.available()
    @State private var micAllowed = Microphone.isAllowed
    @State private var trusted = WindowContext.isTrusted

    var body: some View {
        Form {
            Section {
                Picker(language("Shortcut"), selection: $key) {
                    Text(language("Off")).tag(DictationKey.off)
                    Text(language("Right %@", DictationKey.rightCommand.symbol)).tag(DictationKey.rightCommand)
                    Text(language("Right %@", DictationKey.rightOption.symbol)).tag(DictationKey.rightOption)
                }
                if key != .off {
                    needs
                    LabeledContent(language("Write")) { Recipe(tap, .action(language("speak")), tap) }
                    LabeledContent(language("Edit")) { Recipe(.action(language("highlight")), tap, .action(language("say how")), tap) }
                    LabeledContent(language("Pause")) { Recipe(.action(language("speak")), .action(language("double-tap Right %@", key.symbol))) }
                    LabeledContent(language("Cancel")) { Recipe(.action(language("speak")), .key("esc")) }
                }
            }

            Section {
                Picker(language("Language"), selection: $spoken) {
                    Text(language("Portuguese")).tag(DictationLanguage.portuguese)
                    Text(language("English")).tag(DictationLanguage.english)
                    Text(language("Automatic")).tag(DictationLanguage.automatic)
                }
                Picker(language("Microphone"), selection: $microphoneUID) {
                    Text(language("Automatic (avoids Bluetooth)")).tag("")
                    if !inputs.isEmpty {
                        Divider()
                        ForEach(inputs) { input in
                            Text(input.name).tag(input.id)
                        }
                    }
                }
            }

            Section(language("Words")) {
                ChipField(items: $words, prompt: language("Add a name or term, then press Return"))
            }
        }
        .formStyle(.grouped)
        .onChange(of: key) { dictation.use(key) }
        .onChange(of: words) { UserDefaults.standard.set(words, forKey: Preferences.dictationWords) }
        // Grants are given in System Settings; the rows go away as soon as they are.
        .task {
            while !Task.isCancelled {
                micAllowed = Microphone.isAllowed
                trusted = WindowContext.isTrusted
                inputs = AudioInputs.available()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Only what's missing, each with the one button that fixes it.
    @ViewBuilder private var needs: some View {
        if !trusted {
            LabeledContent(language("Accessibility")) {
                Button(language("Allow…"), action: WindowContext.requestTrust)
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

    private var tap: Recipe.Step { .key(language("Right %@", key.symbol)) }
}
