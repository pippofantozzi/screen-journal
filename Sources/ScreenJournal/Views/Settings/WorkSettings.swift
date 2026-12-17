import JournalCore
import SwiftUI

/// What the AI is told about her work, so it can tell work from the rest and tag each session with a kind of task.
struct WorkSettings: View {
    let model: AppModel
    @AppStorage(Preferences.dropPersonal) private var dropPersonal = true
    @Environment(\.language) private var language
    @State private var about = ""
    @State private var picked: [String] = []
    @State private var screenshots = true
    @State private var loaded = false
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        Form {
            if !GatewayKey.isSaved {
                Section {
                    Label(language("Connect AI in Settings → General."), systemImage: "key")
                        .foregroundStyle(.secondary)
                }
            }

            Section(language("What you do")) {
                // No label beside it: there a form field is right-aligned, where a typed space can't be seen.
                TextField("", text: $about, prompt: Text(language("I do marketing for clients, so Instagram is usually work.")), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(3...6)
                    .multilineTextAlignment(.leading)
            }

            Section(language("Kinds of task")) {
                KindPicker(picked: $picked, suggestions: TaskKind.suggestions.map {
                    .init(id: $0.name, name: language.name(ofKind: $0.name), meaning: language.meaning(of: $0))
                })
            }

            Section {
                Toggle(language("Send screenshots too"), isOn: $screenshots)
                Toggle(language("Delete what's clearly not work"), isOn: $dropPersonal)
                LabeledContent(language("Sort again")) {
                    if model.isSorting {
                        ProgressView().controlSize(.small)
                    } else {
                        Menu(language("Sort again")) {
                            Button(language("Last 7 days")) { model.sortAgain(.last(7)) }
                            Button(language("Every day")) { model.sortAgain(.every) }
                        }
                        .fixedSize()
                    }
                }
                if let error = model.lastSortError {
                    Text(error).foregroundStyle(.red).lineLimit(2).help(error)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onDisappear(perform: flushSave)
        .onChange(of: about) { if loaded { scheduleSave() } }
        .onChange(of: picked) { if loaded { saveNow() } }
        .onChange(of: screenshots) { if loaded { saveNow() } }
    }

    private func load() {
        loaded = false
        if case .success(let setup) = model.store.labelSetup() {
            about = setup.about
            picked = setup.picked
            screenshots = setup.screenshots
        }
        DispatchQueue.main.async { loaded = true }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    private func flushSave() {
        guard saveTask != nil else { return }
        saveNow()
    }

    private func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        try? model.store.save(LabelSetup(about: about.trimmingCharacters(in: .whitespacesAndNewlines), picked: picked, screenshots: screenshots))
        model.sortAfterEdits()
    }
}
