import JournalCore
import Observation
import SwiftUI

@MainActor
@Observable
final class SettingsNavigation {
    var pane: SettingsView.Pane = .journal
}

/// One window, a pane per thing she might come to change: the journal, meetings, keeping awake, dictation, Show & Tell, and what they share.
struct SettingsView: View {
    let model: AppModel
    let dictation: DictationController
    let showAndTell: ShowController
    let awake: AwakeController
    let meetings: MeetingController
    let navigation: SettingsNavigation
    let noteShortcutWorks: Bool
    let useWhatsAppShortcut: (WhatsApp.Shortcut) -> Void
    let showGuide: () -> Void
    @Environment(\.language) private var language

    enum Pane: CaseIterable {
        case journal, meetings, awake, dictation, showAndTell, general

        var title: String {
            switch self {
            case .journal: "Journal"
            case .meetings: "Meetings"
            case .awake: "Keep Awake"
            case .dictation: "Dictation"
            case .showAndTell: "Show & Tell"
            case .general: "General"
            }
        }

        var symbol: String {
            switch self {
            case .journal: "camera.aperture"
            case .meetings: "waveform.and.mic"
            case .awake: "eye"
            case .dictation: "mic"
            case .showAndTell: "scribble.variable"
            case .general: "gearshape"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, id: \.self, selection: Bindable(navigation).pane) { pane in
                Label(language(pane.title), systemImage: pane.symbol)
            }
            .navigationSplitViewColumnWidth(160)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            switch navigation.pane {
            case .journal: JournalSettings(model: model, noteShortcutWorks: noteShortcutWorks)
            case .meetings: MeetingsView(controller: meetings)
            case .awake: AwakeSettings(awake: awake)
            case .dictation: DictationSettings(dictation: dictation, useWhatsAppShortcut: useWhatsAppShortcut)
            case .showAndTell: ShowSettings(show: showAndTell)
            case .general: GeneralSettings(model: model, showGuide: showGuide)
            }
        }
    }
}
