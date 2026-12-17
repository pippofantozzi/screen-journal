import AppKit
import JournalCore
import SwiftUI
import UniformTypeIdentifiers

/// Her meetings: record, browse, play, name speakers, and copy the notes.
struct MeetingsView: View {
    let controller: MeetingController
    @Environment(\.language) private var language

    @State private var search = ""
    @State private var detailTab: DetailTab = .summary
    @State private var editingSpeakerID: String?
    @State private var showPeopleManager = false
    @State private var showSettings = false
    @State private var pendingReprocessID: String?
    @State private var pendingDeleteID: String?
    @State private var titleDraft = ""
    @State private var showImporter = false

    enum DetailTab: String, CaseIterable {
        case summary, transcript
    }

    private var filteredMeetings: [MeetingRecord] {
        controller.meetings.filter { meeting in
            let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return true }
            let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            if meeting.title.range(of: q, options: opts) != nil { return true }
            if meeting.speakers.contains(where: { $0.resolvedName.range(of: q, options: opts) != nil }) { return true }
            if let tldr = meeting.analysis?.tldr, tldr.range(of: q, options: opts) != nil { return true }
            return meeting.segments.contains { $0.text.range(of: q, options: opts) != nil }
        }
    }

    var body: some View {
        HSplitView {
            sidebarColumn
                .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)

            detailColumn
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .dropDestination(for: URL.self) { files, _ in
            importMeetings(files)
            return !files.isEmpty
        }
        .sheet(isPresented: $showPeopleManager) {
            Localized { PeopleManagerSheet(controller: controller) }
        }
        .sheet(isPresented: $showSettings) {
            Localized { MeetingSettingsSheet(controller: controller) }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio, .movie], allowsMultipleSelection: true) { result in
            importMeetings((try? result.get()) ?? [])
        }
        .alert(
            language("Reprocess recording?"),
            isPresented: Binding(get: { pendingReprocessID != nil }, set: { if !$0 { pendingReprocessID = nil } })
        ) {
            Button(language("Reprocess")) {
                if let id = pendingReprocessID { controller.reprocess(id) }
                pendingReprocessID = nil
            }
            Button(language("Cancel"), role: .cancel) { pendingReprocessID = nil }
        } message: {
            Text(language("A new transcript, speaker assignments and notes will replace the current ones only after processing succeeds."))
        }
        .alert(
            language("Delete this meeting?"),
            isPresented: Binding(get: { pendingDeleteID != nil }, set: { if !$0 { pendingDeleteID = nil } })
        ) {
            Button(language("Delete"), role: .destructive) {
                if let id = pendingDeleteID { controller.deleteMeeting(id: id) }
                pendingDeleteID = nil
            }
            Button(language("Cancel"), role: .cancel) { pendingDeleteID = nil }
        } message: {
            Text(language("This permanently removes the recording, transcript, and notes for this meeting."))
        }
    }

    // MARK: Left Column

    private func importMeetings(_ files: [URL]) {
        Task {
            for file in files { await controller.importMeeting(from: file) }
        }
    }

    private var sidebarColumn: some View {
        VStack(spacing: 0) {
            recordingControlsBar
                .padding(10)

            TextField(language("Search meetings…"), text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)

            Divider()

            List(filteredMeetings, selection: Binding(
                get: { controller.selectedMeetingID },
                set: { controller.selectedMeetingID = $0 }
            )) { meeting in
                meetingRow(meeting)
                    .tag(meeting.id)
            }
            .listStyle(.inset)
        }
    }

    private var recordingControlsBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                if controller.isRecording {
                    Button {
                        Task { await controller.stopRecordingAndProcess() }
                    } label: {
                        HStack(spacing: 6) {
                            Circle().fill(.white).frame(width: 7, height: 7)
                            Text("\(language("Stop")) · \(controller.recordingClockText)")
                                .monospacedDigit()
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                    Button {
                        controller.togglePauseRecording()
                    } label: {
                        Image(systemName: controller.isPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        controller.startManualRecording()
                    } label: {
                        Label(language("Record Meeting"), systemImage: "record.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Menu {
                    Button(language("Import Meeting…")) { showImporter = true }
                    Button(language("Manage People…")) { showPeopleManager = true }
                    Divider()
                    Button(language("Meeting Settings")) { showSettings = true }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuIndicator(.hidden)
                .fixedSize()
            }

            if let err = controller.lastError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func meetingRow(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(meeting.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
                statusBadge(meeting.status)
            }
            HStack(spacing: 6) {
                Text(meeting.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.locale)))
                if meeting.durationSeconds > 0 {
                    Text("·")
                    Text(Format.clock(meeting.durationSeconds))
                }
                if let app = meeting.appName, !app.isEmpty {
                    Text("·")
                    Text(app).lineLimit(1)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func statusBadge(_ status: MeetingStatus) -> some View {
        switch status {
        case .recording:
            Circle().fill(.red).frame(width: 7, height: 7)
        case .pendingTranscription, .transcribing, .matchingSpeakers, .analyzing:
            ProgressView().controlSize(.mini)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
        case .ready:
            EmptyView()
        }
    }

    // MARK: Right Column

    @ViewBuilder
    private var detailColumn: some View {
        if let meeting = controller.selectedMeeting {
            VStack(spacing: 0) {
                detailHeader(meeting)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                if !meeting.speakers.isEmpty {
                    speakersBar(meeting)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                if meeting.audioFilename != nil && meeting.status != .recording {
                    audioPlayerBar(meeting)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                if controller.reprocessingIDs.contains(meeting.id) {
                    processingStrip(language("Reprocessing…"))
                } else {
                    statusBanner(meeting)
                }

                Divider()

                Picker("", selection: $detailTab) {
                    Text(language("Summary")).tag(DetailTab.summary)
                    Text(language("Transcript")).tag(DetailTab.transcript)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
                .padding(.vertical, 8)

                ScrollView {
                    switch detailTab {
                    case .summary:
                        summaryBody(meeting)
                            .padding(.horizontal, 18)
                            .padding(.bottom, 24)
                    case .transcript:
                        transcriptBody(meeting)
                            .padding(.horizontal, 18)
                            .padding(.bottom, 24)
                    }
                }
            }
            .onChange(of: meeting.id, initial: true) { _, _ in
                titleDraft = meeting.title
            }
            .onChange(of: meeting.title) { _, newTitle in
                titleDraft = newTitle
            }
        } else {
            ContentUnavailableView(
                language("No meetings yet"),
                systemImage: "waveform.and.mic",
                description: Text(language("Start a call in Meet, Zoom, Teams or FaceTime, click Record Meeting, or drop a recording here."))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detailHeader(_ meeting: MeetingRecord) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("", text: $titleDraft)
                    .font(.title3.weight(.semibold))
                    .textFieldStyle(.plain)
                    .onSubmit {
                        controller.renameMeeting(id: meeting.id, title: titleDraft)
                    }
                HStack(spacing: 8) {
                    Text(meeting.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.locale)))
                    if meeting.durationSeconds > 0 {
                        Text("·")
                        Text(Format.clock(meeting.durationSeconds))
                    }
                    if let app = meeting.appName, !app.isEmpty {
                        Text("·")
                        Text(app)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                if meeting.audioFilename != nil && !meeting.status.resumesAtLaunch {
                    Button(language("Reprocess")) { pendingReprocessID = meeting.id }
                        .controlSize(.small)
                        .disabled(controller.reprocessingIDs.contains(meeting.id))
                }
                CopyButton(title: detailTab == .summary ? language("Copy Notes") : language("Copy Transcript")) {
                    detailTab == .summary
                        ? meeting.notesMarkdown(timeZone: .current)
                        : meeting.transcriptMarkdown(timeZone: .current)
                }
                .controlSize(.small)

                Menu {
                    Button(language("Open Folder")) {
                        controller.openMeetingFolder(id: meeting.id)
                    }
                    Divider()
                    Button(language("Delete Meeting"), role: .destructive) {
                        pendingDeleteID = meeting.id
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 24)
            }
        }
    }

    private func speakersBar(_ meeting: MeetingRecord) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(meeting.speakers) { slot in
                    let hasSuggestion = !slot.isConfirmed && slot.suggestedName != nil
                    Button {
                        editingSpeakerID = slot.rawID
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(speakerColor(for: slot))
                                .frame(width: 7, height: 7)
                            Text(slot.isMe && slot.displayName == nil ? language("You") : slot.resolvedName)
                                .font(.caption.weight(.medium))
                            if let suggested = slot.suggestedName, hasSuggestion {
                                Text("· \(suggested)?")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(hasSuggestion ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.12))
                        )
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: Binding(
                        get: { editingSpeakerID == slot.rawID },
                        set: { if !$0 && editingSpeakerID == slot.rawID { editingSpeakerID = nil } }
                    )) {
                        Localized {
                            SpeakerPickerPopover(controller: controller, meeting: meeting, slot: slot) {
                                editingSpeakerID = nil
                            }
                        }
                    }
                }
            }
        }
    }

    private func audioPlayerBar(_ meeting: MeetingRecord) -> some View {
        let isThisMeeting = controller.playingMeetingID == meeting.id
        let current = isThisMeeting ? controller.playbackTime : 0
        let total = max(1, isThisMeeting && controller.playbackDuration > 0 ? controller.playbackDuration : meeting.durationSeconds)

        return HStack(spacing: 10) {
            Button {
                controller.togglePlay(meeting: meeting)
            } label: {
                Image(systemName: isThisMeeting && controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.plain)

            Text(MeetingRecord.formatTimestamp(current))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { current },
                    set: { newVal in controller.seek(meeting: meeting, to: newVal, autoPlay: isThisMeeting && controller.isPlaying) }
                ),
                in: 0...total
            )

            Text(MeetingRecord.formatTimestamp(total))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    @ViewBuilder
    private func statusBanner(_ meeting: MeetingRecord) -> some View {
        switch meeting.status {
        case .pendingTranscription, .transcribing:
            processingStrip(language("Transcribing…"))
        case .matchingSpeakers:
            processingStrip(language("Matching voices…"))
        case .analyzing:
            processingStrip(language("Writing notes…"))
        case .failed(_, let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("\(language("Processing failed")): \(message)")
                    .font(.caption)
                    .lineLimit(2)
                Spacer()
                Button(language("Retry")) {
                    controller.queueProcessing(meetingID: meeting.id)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12))
        case .recording, .ready:
            EmptyView()
        }
    }

    private func processingStrip(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    // MARK: Summary & Transcript Views

    @ViewBuilder
    private func summaryBody(_ meeting: MeetingRecord) -> some View {
        if let analysis = meeting.analysis {
            VStack(alignment: .leading, spacing: 18) {
                if !analysis.tldr.isEmpty {
                    sectionCard(language("TL;DR")) {
                        Text(analysis.tldr)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                }

                if !analysis.decisions.isEmpty {
                    sectionCard(language("Decisions")) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(analysis.decisions.enumerated()), id: \.offset) { _, decision in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("•").foregroundStyle(.secondary)
                                    Text(decision.text).textSelection(.enabled)
                                    if let ts = decision.timestampSeconds {
                                        timestampButton(meeting: meeting, seconds: ts)
                                    }
                                }
                                .font(.callout)
                            }
                        }
                    }
                }

                if !analysis.actionItems.isEmpty {
                    sectionCard(language("Action Items")) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(analysis.actionItems.enumerated()), id: \.offset) { _, item in
                                let owner = item.ownerSpeakerID.flatMap { meeting.speaker(for: $0)?.resolvedName }
                                    ?? item.ownerName
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Image(systemName: "circle")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            if let owner, !owner.isEmpty {
                                                Text(owner)
                                                    .font(.caption.weight(.semibold))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1)
                                                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                            }
                                            if let due = item.due, !due.isEmpty {
                                                Text(due)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if let ts = item.timestampSeconds {
                                                timestampButton(meeting: meeting, seconds: ts)
                                            }
                                        }
                                        Text(item.task)
                                            .font(.callout)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                }

                if !analysis.topics.isEmpty {
                    sectionCard(language("Key Topics")) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(analysis.topics.enumerated()), id: \.offset) { _, topic in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(topic.title).font(.callout.weight(.semibold))
                                        if let ts = topic.timestampSeconds {
                                            timestampButton(meeting: meeting, seconds: ts)
                                        }
                                    }
                                    Text(topic.summary)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                }

                if !analysis.openQuestions.isEmpty {
                    sectionCard(language("Open Questions")) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(analysis.openQuestions.enumerated()), id: \.offset) { _, question in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("?").font(.callout.weight(.semibold)).foregroundStyle(.orange)
                                    Text(question).font(.callout).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(meeting.status.isProcessing ? language("Writing notes…") : "")
                .foregroundStyle(.secondary)
                .padding(.top, 24)
        }
    }

    private func transcriptBody(_ meeting: MeetingRecord) -> some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(Array(meeting.segments.enumerated()), id: \.offset) { _, segment in
                let isActive = controller.playingMeetingID == meeting.id
                    && controller.playbackTime >= segment.start
                    && controller.playbackTime <= segment.end
                let slot = meeting.speaker(for: segment.speakerID)
                HStack(alignment: .top, spacing: 10) {
                    timestampButton(meeting: meeting, seconds: segment.start)
                        .frame(width: 48, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 2) {
                        Button {
                            editingSpeakerID = segment.speakerID
                        } label: {
                            Text(slot?.isMe == true && slot?.displayName == nil ? language("You") : meeting.displayName(for: segment.speakerID))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(slot.map(speakerColor) ?? .primary)
                        }
                        .buttonStyle(.plain)

                        Text(segment.text)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isActive ? Color.accentColor.opacity(0.12) : Color.clear)
                )
            }
        }
    }

    private func sectionCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func timestampButton(meeting: MeetingRecord, seconds: Double) -> some View {
        Button {
            controller.seek(meeting: meeting, to: seconds, autoPlay: true)
        } label: {
            Text(MeetingRecord.formatTimestamp(seconds))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .disabled(meeting.audioFilename == nil)
    }

    private func speakerColor(for slot: SpeakerSlot) -> Color {
        if slot.isMe { return .blue }
        let palette: [Color] = [.purple, .teal, .orange, .pink, .green, .indigo]
        let hash = abs(slot.rawID.hashValue)
        return palette[hash % palette.count]
    }
}
