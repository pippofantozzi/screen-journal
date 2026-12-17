import JournalCore
import Observation
import SwiftUI

@MainActor
@Observable
final class MainNavigation {
    var pane: MainView.Pane = .meetings {
        didSet { if pane != .meetings { lastSettingsPane = pane } }
    }
    private(set) var lastSettingsPane: MainView.Pane = .journal
}

/// The app's one window: her meetings on top, then a pane per thing she might come to change.
struct MainView: View {
    let model: AppModel
    let dictation: DictationController
    let showAndTell: ShowController
    let awake: AwakeController
    let meetings: MeetingController
    let navigation: MainNavigation
    let useWhatsAppShortcut: (WhatsApp.Shortcut) -> Void
    @Environment(\.language) private var language

    enum Pane: CaseIterable {
        case meetings, journal, work, dictation, showAndTell, whatsapp, awake, general

        static let settings = allCases.filter { $0 != .meetings }

        var title: String {
            switch self {
            case .meetings: "Meetings"
            case .journal: "Journal"
            case .work: "Your Work"
            case .dictation: "Dictation"
            case .showAndTell: "Show & Tell"
            case .whatsapp: "WhatsApp"
            case .awake: "Keep Awake"
            case .general: "General"
            }
        }

        var symbol: String {
            switch self {
            case .meetings: "waveform"
            case .journal: "camera.aperture"
            case .work: "tag"
            case .dictation: "mic"
            case .showAndTell: "scribble.variable"
            case .whatsapp: "message"
            case .awake: "cup.and.saucer"
            case .general: "gearshape"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: Bindable(navigation).pane) {
                row(.meetings)
                Section(language("Settings")) {
                    ForEach(Pane.settings, id: \.self, content: row)
                }
            }
            .navigationSplitViewColumnWidth(170)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            switch navigation.pane {
            case .meetings: MeetingsView(controller: meetings)
            case .journal: JournalSettings(model: model)
            case .work: WorkSettings(model: model)
            case .dictation: DictationSettings(dictation: dictation)
            case .showAndTell: ShowSettings(show: showAndTell)
            case .whatsapp: WhatsAppSettings(dictation: dictation, useShortcut: useWhatsAppShortcut)
            case .awake: AwakeSettings(awake: awake)
            case .general: GeneralSettings(model: model)
            }
        }
    }

    private func row(_ pane: Pane) -> some View {
        Label(language(pane.title), systemImage: pane.symbol).tag(pane)
    }
}
