import JournalCore
import SwiftUI

/// Keyboard-first popover to preview a speaker's voice, pick or create a saved Person, or merge split speakers.
struct SpeakerPickerPopover: View {
    let controller: MeetingController
    let meeting: MeetingRecord
    let slot: SpeakerSlot
    let dismiss: () -> Void

    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.language) private var language

    private var matchingPeople: [Person] {
        controller.people.search(query).filter { !$0.isMe || slot.isMe }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var exactMatchExists: Bool {
        guard !trimmedQuery.isEmpty else { return false }
        return controller.people.findByNameOrAlias(trimmedQuery) != nil
    }

    private var mergeTargets: [SpeakerSlot] {
        meeting.speakers.filter { $0.rawID != slot.rawID && !$0.isMe }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if let suggested = slot.suggestedName, !slot.isConfirmed {
                suggestionBanner(name: suggested)
            }

            TextField(language("Search or add a person…"), text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit(handleSubmit)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(matchingPeople.prefix(12)) { person in
                        personRow(person)
                    }

                    if !trimmedQuery.isEmpty && !exactMatchExists {
                        Button {
                            controller.createPersonAndAssign(meetingID: meeting.id, speakerID: slot.rawID, name: trimmedQuery)
                            dismiss()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                                Text(language("Add \"%@\"", trimmedQuery))
                                    .fontWeight(.medium)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            controller.assignSpeakerOneOff(meetingID: meeting.id, speakerID: slot.rawID, name: trimmedQuery)
                            dismiss()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "person.badge.clock")
                                    .foregroundStyle(.secondary)
                                Text("\(trimmedQuery) — \(language("Just this meeting"))")
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 190)

            if !slot.isMe && !mergeTargets.isEmpty {
                Divider()
                Menu(language("Merge with…")) {
                    ForEach(mergeTargets) { target in
                        Button(target.resolvedName) {
                            controller.mergeSpeakers(meetingID: meeting.id, sourceSpeakerID: slot.rawID, into: target.rawID)
                            dismiss()
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 280)
        .onAppear {
            searchFocused = true
            controller.playVoiceSamples(meeting: meeting, slot: slot)
        }
        .onDisappear {
            if controller.previewingSpeakerID == slot.rawID { controller.stopPreview() }
        }
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(slot.resolvedName)
                    .font(.headline)
                if slot.resolvedName != slot.label {
                    Text(slot.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if meeting.audioFilename != nil {
                let isPreviewing = controller.previewingSpeakerID == slot.rawID
                Button {
                    controller.toggleVoiceSamples(meeting: meeting, slot: slot)
                } label: {
                    Image(systemName: isPreviewing ? "stop.circle.fill" : "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(isPreviewing ? Color.red : Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(language("Play voice sample"))
            }
        }
    }

    private func suggestionBanner(name: String) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(language("Suggested: %@", name))
                    .font(.caption.weight(.semibold))
                if let reason = slot.suggestionReason, !reason.isEmpty {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            Button(language("Confirm %@", name)) {
                if let personID = slot.suggestedPersonID {
                    controller.assignSpeaker(meetingID: meeting.id, speakerID: slot.rawID, toPerson: personID)
                } else {
                    controller.createPersonAndAssign(meetingID: meeting.id, speakerID: slot.rawID, name: name)
                }
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
    }

    private func personRow(_ person: Person) -> some View {
        let isSelected = slot.personID == person.id
        return Button {
            controller.assignSpeaker(meetingID: meeting.id, speakerID: slot.rawID, toPerson: person.id)
            dismiss()
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(person.name)
                        .font(.callout)
                    if let role = person.role, !role.isEmpty {
                        Text(role)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if person.embedding != nil {
                    Image(systemName: "waveform")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func handleSubmit() {
        guard !trimmedQuery.isEmpty else { return }
        if let exact = controller.people.findByNameOrAlias(trimmedQuery) {
            controller.assignSpeaker(meetingID: meeting.id, speakerID: slot.rawID, toPerson: exact.id)
        } else if let first = matchingPeople.first, matchingPeople.count == 1 {
            controller.assignSpeaker(meetingID: meeting.id, speakerID: slot.rawID, toPerson: first.id)
        } else {
            controller.createPersonAndAssign(meetingID: meeting.id, speakerID: slot.rawID, name: trimmedQuery)
        }
        dismiss()
    }
}
