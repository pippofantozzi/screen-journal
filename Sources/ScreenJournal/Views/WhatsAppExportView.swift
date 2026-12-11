import AppKit
import JournalCore
import SwiftUI

/// The export shortcut: the open chat's selected messages, with their photos, videos and transcribed voice notes, as a zip in Downloads.
struct WhatsAppExportView: View {
    let chats: Result<[WhatsApp.Chat], WhatsAppStore.Failure>
    let onDone: () -> Void
    @State private var chat: WhatsApp.Chat?
    @State private var search = ""
    @State private var byRange = true
    @State private var bounds = WhatsApp.Bounds()
    @State private var previews: [WhatsAppStore.Preview] = []
    @State private var loadedChat: WhatsApp.Chat?
    @State private var query = ""
    @State private var jumpDate = Date()
    @State private var calendarOpen = false
    @State private var scrollTarget: Int?
    @State private var estimate: WhatsApp.Estimate?
    @State private var refresh = UUID()
    @State private var transcribeVoiceNotes = true
    @AppStorage(Preferences.whatsappLast) private var count = 200
    @State private var state = SaveState.ready
    @State private var progress: (done: Int, total: Int)?
    @State private var exportTask: Task<Void, Never>?
    @Environment(\.language) private var language

    enum SaveState: Equatable {
        case ready, saving
        case saved(WhatsAppArchive.Saved)
        case failed(WhatsAppArchive.Failure)
    }

    /// `open` is preselected; otherwise the most recent chat.
    init(chats: Result<[WhatsApp.Chat], WhatsAppStore.Failure>, open: WhatsApp.Chat?, onDone: @escaping () -> Void) {
        self.chats = chats
        self.onDone = onDone
        _chat = State(initialValue: open ?? (try? chats.get())?.first)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch chats {
            case .success(let all):
                HStack(alignment: .top, spacing: 16) {
                    VStack {
                        TextField(language("Search chats…"), text: $search)
                        List(choices(all), selection: $chat) { item in
                            Text(item.name).lineLimit(1).tag(item)
                        }
                    }
                    .frame(width: 200)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(chat?.name ?? language("Chat")).font(.headline).lineLimit(1)
                        Picker("", selection: $byRange) {
                            Text(language("Message range")).tag(true)
                            Text(language("Last messages")).tag(false)
                        }.labelsHidden().pickerStyle(.segmented)
                        if byRange {
                            rangePicker
                        } else {
                            HStack {
                                Text(language("Last"))
                                TextField("", value: $count, format: .number).frame(width: 80).onSubmit(save)
                                Text(language("messages"))
                            }
                            Spacer()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .textFieldStyle(.roundedBorder)
                .listStyle(.bordered)
                .disabled(locked)
                .task(id: refresh) { await load() }
                .onChange(of: chat) { restart() }
                if let indices = selectedIndices {
                    let rows = previews[indices]
                    summary(indices)
                        .task(id: indices) {
                            estimate = nil
                            let result = await WhatsAppStore.estimate(rows)
                            if !Task.isCancelled { estimate = result }
                        }
                }
            case .failure(let failure):
                Text(message(.store(failure)))
            }
            if let line = statusLine {
                Text(line).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if case .success = chats {
                    Toggle(language("Transcribe voice notes"), isOn: $transcribeVoiceNotes).disabled(locked)
                }
                Spacer()
                if case .saved = state {
                    Button(language("Done"), action: onDone).keyboardShortcut(.defaultAction)
                } else {
                    Button(language("Cancel"), action: cancelExport).keyboardShortcut(.cancelAction)
                    Button(language("Export"), action: save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
        }
        .padding(20)
        .onDisappear { exportTask?.cancel() }
    }

    private var locked: Bool {
        if case .saved = state { return true }
        return state == .saving
    }

    private var canSave: Bool {
        !locked && selectedIndices != nil
    }

    private var selectedIndices: ClosedRange<Int>? {
        guard let chat, loadedChat == chat, !previews.isEmpty else { return nil }
        if byRange { return bounds.indices }
        guard count > 0 else { return nil }
        return 0...(min(count, previews.count) - 1)
    }

    private func summary(_ indices: ClosedRange<Int>) -> some View {
        HStack(spacing: 16) {
            Text(indices.count == 1 ? language("1 message") : language("%@ messages", String(indices.count)))
            if let estimate {
                Label(String(estimate.files), systemImage: "paperclip").help(language("Other media"))
                Label(String(estimate.voiceNotes), systemImage: "waveform").help(language("Voice notes"))
                if estimate.bytes > 0 {
                    Text(language("%@ of media", ByteCountFormatter.string(fromByteCount: estimate.bytes, countStyle: .file)))
                }
                if estimate.missing > 0 {
                    Text(language("%@ unavailable", String(estimate.missing))).foregroundStyle(.orange)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }.foregroundStyle(.secondary).monospacedDigit()
    }

    private func restart() {
        bounds = WhatsApp.Bounds()
        loadedChat = nil
        scrollTarget = nil
        estimate = nil
        previews = []
        query = ""
        state = .ready
        refresh = UUID()
    }

    private func load() async {
        guard let selected = chat else { return }
        let result = await WhatsAppStore.previews(in: selected)
        guard !Task.isCancelled, selected == chat else { return }
        switch result {
        case .success(let rows):
            previews = rows
            jumpDate = rows.first?.date ?? Date()
            loadedChat = selected
        case .failure(let failure): state = .failed(.store(failure))
        }
    }

    @ViewBuilder private var rangePicker: some View {
        HStack {
            TextField(language("Search messages…"), text: $query)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle") }
                    .help(language("Clear search"))
            }
            Button(language("Paste & find")) {
                if let text = NSPasteboard.general.string(forType: .string) {
                    query = WhatsApp.searchText(text, copied: true)
                }
            }
            if let first = previews.last, let last = previews.first {
                Button { calendarOpen = true } label: { Image(systemName: "calendar") }
                    .help(language("Jump to date"))
                    .popover(isPresented: $calendarOpen) {
                        VStack {
                            DatePicker(language("Jump to date"), selection: $jumpDate,
                                       in: Calendar.current.startOfDay(for: first.date)...last.date,
                                       displayedComponents: .date)
                                .datePickerStyle(.graphical)
                            Button(language("Jump to date")) {
                                let day = Calendar.current.startOfDay(for: jumpDate)
                                query = ""
                                scrollTarget = WhatsApp.jump(in: previews, since: day, date: { $0.date })
                                calendarOpen = false
                            }
                        }.padding()
                    }
            }
            Button(action: restart) { Image(systemName: "arrow.clockwise") }
                .help(language("Refresh messages and clear range"))
        }
        if let chat, loadedChat == chat {
            let rows = previews
            let matches = matchingIndices
            ScrollViewReader { proxy in
                List(matches, id: \.self) { index in
                    messageRow(rows[index], at: index)
                        .listRowBackground(bounds.indices?.contains(index) == true ? Color.accentColor.opacity(0.12) : Color.clear)
                }
                .onChange(of: scrollTarget) {
                    guard let scrollTarget else { return }
                    proxy.scrollTo(scrollTarget, anchor: .center)
                    self.scrollTarget = nil
                }
            }
            .overlay {
                if matches.isEmpty { Text(language("No messages found")).foregroundStyle(.secondary) }
            }
            endpoint("From", bounds.start, "Choose a starting message") { bounds = WhatsApp.Bounds() }
            endpoint("To", bounds.end, "Latest message") { bounds.end = nil }
        } else if chat != nil, state == .ready {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Spacer()
        }
    }

    private var matchingIndices: [Int] {
        let term = WhatsApp.searchText(query)
        if term.isEmpty { return Array(previews.indices) }
        return previews.indices.filter { previews[$0].searchable.localizedStandardContains(term) }
    }

    private func sender(_ row: WhatsAppStore.Preview) -> String {
        switch row.sender {
        case .you: language("You")
        case .member(let name): name ?? chat?.name ?? ""
        }
    }

    private func messageRow(_ row: WhatsAppStore.Preview, at index: Int) -> some View {
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(sender(row)).bold().lineLimit(1)
                    Text(row.date, format: .dateTime.day().month().year().hour().minute().second())
                        .foregroundStyle(.secondary)
                }.font(.caption)
                Text(row.body).lineLimit(2).help(row.body)
            }
            Spacer()
            Button(language("From")) { bounds.start(at: index) }
                .tint(bounds.start == index ? Color.accentColor : nil)
            Button(language("To")) { bounds.end = index }
                .disabled(bounds.start.map { index > $0 } ?? true)
                .tint(bounds.end == index ? Color.accentColor : nil)
        }
        .buttonStyle(.bordered)
        .padding(.vertical, 4)
    }

    private func endpoint(_ title: String, _ index: Int?, _ placeholder: String, clear: @escaping () -> Void) -> some View {
        HStack {
            Text(language(title)).bold().frame(width: 42, alignment: .leading)
            if let index {
                let row = previews[index]
                Text(row.date, format: .dateTime.day().month().hour().minute().second())
                Text(row.body).lineLimit(1).help(row.body)
                Spacer()
                Button(action: clear) { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
            } else {
                Text(language(placeholder)).foregroundStyle(.secondary)
            }
        }.frame(height: 20)
    }

    /// Searches across all chats when typing; otherwise shows the 50 latest plus the currently selected chat.
    private func choices(_ all: [WhatsApp.Chat]) -> [WhatsApp.Chat] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            return Array(all.filter { $0.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.prefix(50))
        }
        let recent = Array(all.prefix(50))
        guard let chat, !recent.contains(chat) else { return recent }
        return [chat] + recent
    }

    private var statusLine: String? {
        switch state {
        case .ready: nil
        case .saving:
            if let progress, progress.total > 0 {
                language("Transcribing voice notes (%@/%@)…", "\(progress.done)", "\(progress.total)")
            } else {
                language("Saving…")
            }
        case .saved(let saved):
            [saved.missing > 0 ? language("Saved. %@ media files were never downloaded to this Mac and are marked omitted.", "\(saved.missing)") : nil,
             saved.untranscribed > 0 ? language("%@ voice notes couldn't be transcribed.", "\(saved.untranscribed)") : nil]
                .compactMap { $0 }.joined(separator: " ")
        case .failed(let failure): message(failure)
        }
    }

    private func message(_ failure: WhatsAppArchive.Failure) -> String {
        switch failure {
        case .store(.selectionChanged): language("Messages changed. Refresh and select again.")
        case .store(.notInstalled): language("WhatsApp for Mac isn't set up on this Mac.")
        case .store(.unreadable(let reason)): language("Can't read WhatsApp's messages: %@", reason)
        case .writing(let reason): language("Couldn't save the zip: %@", reason)
        case .cancelled: language("Export cancelled.")
        }
    }

    private func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        onDone()
    }

    /// Transcribing voice notes and copying media can take a while, so it runs off the main thread; Finder shows the zip when it's done.
    private func save() {
        guard !locked, let chat, let indices = selectedIndices else { return }
        let selection = WhatsAppStore.Selection.range(previews[indices].map(\.id))
        state = .saving
        progress = nil
        let transcribe = transcribeVoiceNotes
        exportTask = Task {
            let result = await WhatsAppArchive.save(chat, selection: selection, transcribeVoiceNotes: transcribe) { done, total in
                Task { @MainActor in
                    self.progress = (done, total)
                }
            }
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let saved):
                NSWorkspace.shared.activateFileViewerSelecting([saved.zip])
                if saved.missing == 0 && saved.untranscribed == 0 { onDone() } else { state = .saved(saved) }
            case .failure(.cancelled):
                state = .ready
            case .failure(let failure):
                state = .failed(failure)
            }
        }
    }
}
