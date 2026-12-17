import AppKit
import JournalCore
import SwiftUI
import UniformTypeIdentifiers

/// Master-detail Meetings workspace inside Screen Journal Settings: record, browse, play, name speakers, and export notes.
struct MeetingsView: View {
    let controller: MeetingController
    @Environment(\.language) private var language

    @State private var search = ""
    @State private var personFilterID: UUID?
    @State private var detailTab: DetailTab = .summary
    @State private var editingSpeakerID: String?
    @State private var showPeopleManager = false
    @State private var showSettingsPopover = false
    @State private var showReanalyzePopover = false
    @State private var customFocusPrompt = ""
    @State private var pendingDeleteID: String?
    @State private var titleDraft = ""
    @State private var copiedBadge = false
    @State private var showImporter = false

    @AppStorage(Preferences.meetingsAutoDetect) private var autoDetect = true
    @AppStorage(Preferences.meetingsLanguage) private var meetingLanguageRaw = DictationLanguage.automatic.rawValue
    @AppStorage(Preferences.meetingsMicrophone) private var meetingMicrophoneUID = ""
    @AppStorage(Preferences.meetingsAudioRetentionDays) private var audioRetentionDays = 30
    @State private var meetingWords = Preferences.currentMeetingsWords
    @State private var wordDraft = ""
    @State private var audioInputs = AudioInputs.available()

    enum DetailTab: String, CaseIterable {
        case summary, transcript
    }

    private var filteredMeetings: [MeetingRecord] {
        controller.meetings.filter { meeting in
            if let personFilterID {
                guard meeting.speakers.contains(where: { $0.personID == personFilterID }) else { return false }
            }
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

            VStack(spacing: 6) {
                TextField(language("Search meetings…"), text: $search)
                    .textFieldStyle(.roundedBorder)

                if !controller.people.people.isEmpty {
                    Picker(language("People"), selection: $personFilterID) {
                        Text(language("All people")).tag(Optional<UUID>.none)
                        ForEach(controller.people.search("")) { person in
                            Text(person.name).tag(Optional(person.id))
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Divider()

            if filteredMeetings.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform.and.mic")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(language("No meetings yet"))
                        .font(.callout.weight(.medium))
                    Text(language("Start a call in Meet, Zoom, Teams or FaceTime, click Record Meeting, or drop a recording here."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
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

                Button {
                    showImporter = true
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .help(language("Import Meeting…"))
                .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio, .movie], allowsMultipleSelection: true) { result in
                    importMeetings((try? result.get()) ?? [])
                }

                Button {
                    showPeopleManager = true
                } label: {
                    Image(systemName: "person.2")
                }
                .buttonStyle(.bordered)
                .help(language("Manage People…"))

                Button {
                    showSettingsPopover.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(.bordered)
                .help(language("Meeting Settings"))
                .popover(isPresented: $showSettingsPopover) {
                    Localized { meetingSettingsPopover }
                }
            }

            if let err = controller.lastError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var meetingSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(language("Detect meetings automatically"), isOn: $autoDetect)

            HStack {
                Text(language("Transcription language"))
                Spacer()
                Picker("", selection: $meetingLanguageRaw) {
                    Text(language("Automatic")).tag(DictationLanguage.automatic.rawValue)
                    Text(language("Portuguese")).tag(DictationLanguage.portuguese.rawValue)
                    Text(language("English")).tag(DictationLanguage.english.rawValue)
                }
                .labelsHidden()
                .frame(width: 130)
            }

            HStack {
                Text(language("Microphone"))
                Spacer()
                Picker("", selection: $meetingMicrophoneUID) {
                    Text(language("System Default")).tag("")
                    if !audioInputs.isEmpty {
                        Divider()
                        ForEach(audioInputs) { input in
                            Text(input.name).tag(input.id)
                        }
                    }
                }
                .labelsHidden()
                .frame(width: 160)
            }

            HStack {
                Text(language("Keep meeting audio for"))
                Spacer()
                Picker("", selection: $audioRetentionDays) {
                    Text(language("30 days")).tag(30)
                    Text(language("Forever")).tag(0)
                }
                .labelsHidden()
                .frame(width: 130)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text(language("Words"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !meetingWords.isEmpty {
                    FlowLayout(spacing: 5) {
                        ForEach(meetingWords, id: \.self) { word in
                            HStack(spacing: 4) {
                                Text(word).font(.caption)
                                Button {
                                    meetingWords.removeAll { $0 == word }
                                    UserDefaults.standard.set(meetingWords, forKey: Preferences.meetingsWords)
                                } label: {
                                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.16)))
                        }
                    }
                }
                TextField(language("Add a name or term, then press Return"), text: $wordDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit {
                        meetingWords = DictationWords.adding(wordDraft, to: meetingWords)
                        UserDefaults.standard.set(meetingWords, forKey: Preferences.meetingsWords)
                        wordDraft = ""
                    }
            }

            let muted = Preferences.currentMutedMeetingApps
            if !muted.isEmpty {
                Divider()
                Text(language("Muted apps"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(muted, id: \.self) { bundleID in
                    HStack {
                        Text(bundleID).font(.caption).lineLimit(1)
                        Spacer()
                        Button(language("Ask again")) {
                            controller.unmuteApp(bundleID: bundleID)
                        }
                        .controlSize(.mini)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            audioInputs = AudioInputs.available()
            meetingWords = Preferences.currentMeetingsWords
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

                statusBanner(meeting)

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
                Button {
                    let md = detailTab == .summary
                        ? meeting.notesMarkdown(timeZone: .current)
                        : meeting.transcriptMarkdown(timeZone: .current)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(md, forType: .string)
                    copiedBadge = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedBadge = false
                    }
                } label: {
                    Label(
                        copiedBadge ? language("Copied") : (detailTab == .summary ? language("Copy Notes") : language("Copy Transcript")),
                        systemImage: copiedBadge ? "checkmark" : "doc.on.doc"
                    )
                }
                .controlSize(.small)

                Button {
                    showReanalyzePopover.toggle()
                } label: {
                    Image(systemName: "sparkles")
                }
                .controlSize(.small)
                .help(language("Re-analyze"))
                .disabled(meeting.segments.isEmpty || meeting.status.isProcessing)
                .popover(isPresented: $showReanalyzePopover) {
                    Localized { reanalyzePopover(meeting) }
                }

                Menu {
                    if meeting.audioFilename != nil && !meeting.status.isProcessing {
                        Menu(language("Re-transcribe in")) {
                            Button(language("Automatic")) {
                                controller.retranscribe(meetingID: meeting.id, language: .automatic)
                            }
                            Button(language("Portuguese")) {
                                controller.retranscribe(meetingID: meeting.id, language: .portuguese)
                            }
                            Button(language("English")) {
                                controller.retranscribe(meetingID: meeting.id, language: .english)
                            }
                        }
                        Divider()
                    }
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

    private func reanalyzePopover(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(language("Re-analyze with custom focus"))
                .font(.callout.weight(.semibold))
            TextField(language("e.g. Focus on pricing objections and timeline commitments"), text: $customFocusPrompt, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(language("Re-analyze")) {
                    let prompt = customFocusPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    controller.reanalyze(meetingID: meeting.id, customPrompt: prompt.isEmpty ? nil : prompt)
                    showReanalyzePopover = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 300)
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
