import JournalCore
import SwiftUI

/// The two things the app does for WhatsApp: polish a draft, and export a chat.
struct WhatsAppSettings: View {
    let dictation: DictationController
    let useShortcut: (WhatsApp.Shortcut) -> Void
    @AppStorage(Preferences.whatsappShortcut) private var shortcut = WhatsApp.Shortcut.default
    @Environment(\.language) private var language

    var body: some View {
        Form {
            if dictation.polishShortcutWorks {
                LabeledContent(language("Polish a draft")) {
                    Recipe(.action(language("highlight")), .key(GlobalHotKey.polish.label))
                }
            }
            Picker(language("Export a chat"), selection: $shortcut) {
                Text(language("Off")).tag(WhatsApp.Shortcut.off)
                Text(GlobalHotKey.whatsappExport.label).tag(WhatsApp.Shortcut.controlOptionE)
                Text(language("Left ⌘ in WhatsApp")).tag(WhatsApp.Shortcut.leftCommand)
            }
        }
        .formStyle(.grouped)
        .onChange(of: shortcut) { useShortcut(shortcut) }
    }
}
