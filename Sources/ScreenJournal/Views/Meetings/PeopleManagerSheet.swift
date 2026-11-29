import JournalCore
import SwiftUI

/// Manage saved People, roles, aliases, voice samples, and duplicate merges (`people.json`).
struct PeopleManagerSheet: View {
    let controller: MeetingController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.language) private var language

    @State private var search = ""
    @State private var selectedID: UUID?
    @State private var editName = ""
    @State private var editRole = ""
    @State private var editAliases = ""

    private var filtered: [Person] {
        controller.people.search(search)
    }

    private var selectedPerson: Person? {
        guard let selectedID else { return filtered.first }
        return controller.people.person(id: selectedID)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(language("People"))
                    .font(.headline)
                Spacer()
                Button(language("Done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            HSplitView {
                VStack(spacing: 8) {
                    TextField(language("Search or add a person…"), text: $search)
                        .textFieldStyle(.roundedBorder)
                        .padding([.horizontal, .top], 10)

                    List(filtered, selection: $selectedID) { person in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(person.name).font(.callout.weight(.medium))
                                if let role = person.role, !role.isEmpty {
                                    Text(role).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if person.embedding != nil {
                                Image(systemName: "waveform")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(person.id)
                    }
                    .listStyle(.sidebar)
                }
                .frame(minWidth: 190, maxWidth: 230)

                if let person = selectedPerson {
                    editor(for: person)
                } else {
                    ContentUnavailableView(language("People"), systemImage: "person.2")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(width: 560, height: 420)
        .onChange(of: selectedID) { _, newValue in
            loadEditor(for: newValue.flatMap { controller.people.person(id: $0) })
        }
        .onAppear {
            if selectedID == nil { selectedID = filtered.first?.id }
            loadEditor(for: selectedPerson)
        }
    }

    private func editor(for person: Person) -> some View {
        Form {
            TextField(language("People"), text: $editName)
            TextField(language("Role (optional)"), text: $editRole)
            TextField(language("Aliases"), text: $editAliases)

            HStack(spacing: 10) {
                if person.clipFilename != nil {
                    Button {
                        controller.playPersonClip(person)
                    } label: {
                        Label(language("Voice sample saved"), systemImage: "play.circle")
                    }
                    Button(language("Remove voice sample"), role: .destructive) {
                        controller.deletePersonClip(id: person.id)
                    }
                }
            }

            HStack {
                Button(language("Save")) {
                    saveEdits(for: person)
                }
                .buttonStyle(.borderedProminent)

                let others = controller.people.people.filter { $0.id != person.id }
                if !others.isEmpty {
                    Menu(language("Merge with…")) {
                        ForEach(others) { target in
                            Button(target.name) {
                                controller.mergePeople(sourceID: person.id, into: target.id)
                                selectedID = target.id
                            }
                        }
                    }
                }

                Spacer()

                Button(language("Delete"), role: .destructive) {
                    controller.deletePerson(id: person.id)
                    selectedID = controller.people.people.first?.id
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadEditor(for person: Person?) {
        guard let person else { return }
        editName = person.name
        editRole = person.role ?? ""
        editAliases = person.aliases.joined(separator: ", ")
    }

    private func saveEdits(for person: Person) {
        let trimmedName = editName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let trimmedRole = editRole.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = editAliases
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        controller.editPerson(id: person.id) {
            $0.name = trimmedName
            $0.role = trimmedRole.isEmpty ? nil : trimmedRole
            $0.aliases = aliases
        }
    }
}
