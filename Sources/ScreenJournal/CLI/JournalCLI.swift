import Foundation
import JournalCore

/// `forget`, `tidy`, `rebuild` and the rest from the command line. Every change is a dry run unless `--apply` is given.
/// Writes go through JournalStore; with `--root` the running app is never quit or reopened.
struct JournalCLI {
    let command: JournalCommand
    let store: JournalStore
    private let ownsRealJournal: Bool

    init(command: JournalCommand, root: String?) {
        self.command = command
        self.store = root.map { JournalStore(root: URL(filePath: $0)) } ?? .default
        self.ownsRealJournal = root == nil
    }

    func run() -> Int32 {
        if case let .dictate(audio, selection, words, language) = command {
            return dictate(audio: URL(filePath: audio), selection: selection, words: words, language: language)
        }
        if case let .whatsapp(chat, last, out) = command {
            return whatsapp(chat: chat, last: last, out: out.map { URL(filePath: $0) } ?? WhatsAppArchive.downloads)
        }
        if case let .show(audio, words, language) = command {
            return show(audio: URL(filePath: audio), words: words, language: language)
        }
        if case let .polish(text, words) = command {
            return polish(text, words: words)
        }
        if case let .awake(arguments) = command {
            return AwakeCLI.run(arguments: arguments)
        }
        if case let .meetings(action) = command {
            return meetings(action)
        }
        guard FileManager.default.fileExists(atPath: store.daysDir.path) else {
            print("No journal at \(store.root.path).")
            return 1
        }
        switch command {
        case let .forget(target, apply): return forget(target, apply: apply)
        case let .tidy(keepDays, apply): return tidy(keepDays: keepDays, apply: apply)
        case .rebuild: return withAppQuit { rebuild() }
        case let .label(days, again, titlesOnly, apply): return label(days, again: again, titlesOnly: titlesOnly, apply: apply)
        case let .cases(day, out, apply): return cases(day: day, out: URL(filePath: out), apply: apply)
        case .dictate, .show, .whatsapp, .polish, .awake, .meetings: return 0
        }
    }

    // MARK: forget

    /// One day's share of a forget.
    private struct DayForget {
        let day: String
        let plan: Forget.Plan
        let removedFrames: [FrameRecord]
        let removedEvents: Int
        /// Active time as summary.md counts it, before and after.
        let active: (before: TimeInterval, after: TimeInterval)
        let screenshots: [String]
        /// Size of the screenshots it deletes, measured before deleting; dry run and apply both report this.
        let bytes: Int64

        var changes: Bool { !removedFrames.isEmpty || removedEvents > 0 || !screenshots.isEmpty }
    }

    private func forget(_ target: Forget.Target, apply: Bool) -> Int32 {
        let days: [DayForget]
        do { days = try forgetDays(target).filter(\.changes) } catch { return failed(error) }
        guard !days.isEmpty else {
            print("Nothing matches; the journal is unchanged.")
            return 0
        }
        days.forEach { print(sentence($0, target: target)) }
        print(total(days))
        if case .terms = target { printVisits(days) }
        guard apply else {
            print("\nDry run: nothing changed. Add --apply to remove it.")
            return 0
        }
        return withAppQuit {
            do {
                for day in days {
                    try store.rewrite(day: day.day, frames: day.plan.frames, events: day.plan.events, sessions: day.plan.sessions)
                    store.deleteImages(day.plan.deleteImages, day: day.day)
                    try store.summarize(day: day.day)
                    try store.pruneLabels(day: day.day)
                }
            } catch { return failed(error) }
            print("\nRemoved \(counts(days)). Freed \(megabytes(days.reduce(0) { $0 + $1.bytes })).")
            guard case .terms(let terms) = target else { return 0 }
            return confirmGone(terms)
        }
    }

    private func forgetDays(_ target: Forget.Target) throws -> [DayForget] {
        try candidateDays(target).map { day in
            let rows = try store.rows(day: day)
            let onDisk = store.imagesOnDisk(day: day)
            let plan = Forget.plan(
                frames: rows.frames, events: rows.events, sessions: rows.sessions, imagesOnDisk: onDisk, target: target
            )
            let keptIDs = Set(plan.frames.map(\.id))
            let screenshots = Set(onDisk).intersection(plan.deleteImages).sorted()
            return DayForget(
                day: day, plan: plan,
                removedFrames: rows.frames.filter { !keptIDs.contains($0.id) },
                removedEvents: rows.events.count - plan.events.count,
                active: (activeSeconds(rows.frames), activeSeconds(plan.frames)),
                screenshots: screenshots,
                bytes: store.size(day: day, files: screenshots)
            )
        }
    }

    /// A range touches its own days plus the day before, whose last moment may run past midnight.
    private func candidateDays(_ target: Forget.Target) -> [String] {
        let days = store.dayNames().sorted()
        guard case let .range(from, to) = target else { return days }
        let first = store.day(of: from.addingTimeInterval(-86400)), last = store.day(of: to)
        return days.filter { $0 >= first && $0 <= last }
    }

    private func sentence(_ day: DayForget, target: Forget.Target) -> String {
        let active = "\(Format.clock(day.active.before)) active → \(Format.clock(day.active.after))"
        var text = "\(day.day): \(active). Removes \(counts([day])) (\(megabytes(day.bytes)))."
        if case let .range(from, to) = target, let span = day.plan.removedSpan, span.start < from || span.end > to {
            text += " Because some moments overlap the range, this also covers \(clock(span.start))–\(clock(span.end))."
        }
        if day.plan.brokenReferences > 0 {
            text += " \(plural(day.plan.brokenReferences, "kept moment")) shared a removed screenshot and will show none."
        }
        return text
    }

    private func activeSeconds(_ frames: [FrameRecord]) -> TimeInterval {
        DaySummary.digest(day: "", sessions: SessionBuilder.sessions(from: frames), events: []).activeSeconds
    }

    private func total(_ days: [DayForget]) -> String {
        let bytes = days.reduce(0) { $0 + $1.bytes }
        return "Total: \(counts(days)) on \(plural(days.count, "day")), freeing \(megabytes(bytes))."
    }

    private func counts(_ days: [DayForget]) -> String {
        let frames = days.reduce(0) { $0 + $1.removedFrames.count }
        let events = days.reduce(0) { $0 + $1.removedEvents }
        let screenshots = days.reduce(0) { $0 + $1.screenshots.count }
        return "\(plural(frames, "moment")), \(plural(events, "event")), \(plural(screenshots, "screenshot"))"
    }

    private func printVisits(_ days: [DayForget]) {
        let frames = days.flatMap(\.removedFrames)
        let visits = days.reduce(0) { $0 + Visits.indices($1.removedFrames).count }
        print("\(plural(frames.count, "moment")) in \(plural(visits, "window visit")).")
        let titles = Dictionary(grouping: frames) { [$0.app, WindowTitle.stable($0.windowTitle)].compactMap { $0 }.joined(separator: " — ") }
            .map { (title: $0.key.isEmpty ? "(no window)" : $0.key, count: $0.value.count) }
            .sorted { ($0.count, $1.title) > ($1.count, $0.title) }
        guard !titles.isEmpty else { return }
        print("Windows:")
        titles.prefix(10).forEach { print("  \($0.count)× \($0.title)") }
        if titles.count > 10 { print("  …and \(plural(titles.count - 10, "more window"))") }
    }

    /// After a term forget nothing derived may still mention it.
    private func confirmGone(_ terms: [String]) -> Int32 {
        let left = store.mentions(of: terms)
        guard !left.isEmpty else {
            print("Checked: no file mentions \(terms.joined(separator: " or ")) any more.")
            return 0
        }
        print("Still mentioned in \(plural(left.count, "line")):")
        left.prefix(20).forEach { print("  " + String($0.prefix(200))) }
        return 1
    }

    // MARK: tidy

    private func tidy(keepDays: Int, apply: Bool) -> Int32 {
        let days = store.dayNames().sorted(by: >)
        let today = store.day(of: Date())
        guard let first = days.last else {
            print("The journal is empty.")
            return 0
        }
        printSizes(days)

        // Strictly before (today − keepDays) in local calendar days, so today is never touched.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = store.timeZone
        let cutoff = calendar.date(byAdding: .day, value: -keepDays, to: Date()).map(store.day(of:)) ?? today
        let old = days.filter { $0 < min(cutoff, today) }
        guard !old.isEmpty else {
            let age = keepDays == 0 ? "before today" : "older than \(plural(keepDays, "day"))"
            print("Nothing \(age) yet; the journal starts \(first).")
            return 0
        }
        var deletions: [DaySlim] = []
        for day in old {
            switch slim(day) {
            case .success(let slim) where !slim.images.isEmpty: deletions.append(slim)
            case .success: continue
            case .failure(let refusal): print("\(day): \(refusal.reason)")
            }
        }
        let verb = apply ? "freed" : "frees"
        for deletion in deletions {
            if apply {
                // Rows first, so no row ever points at a deleted screenshot.
                do {
                    try store.rewrite(day: deletion.day, frames: deletion.frames, events: deletion.rows.events, sessions: deletion.rows.sessions)
                } catch { return failed(error) }
                store.deleteImages(deletion.images, day: deletion.day)
            }
            print("\(deletion.day): \(verb) \(megabytes(deletion.bytes)) (\(plural(deletion.images.count, "screenshot"))).")
        }
        let bytes = megabytes(deletions.reduce(0) { $0 + $1.bytes })
        let screenshots = plural(deletions.reduce(0) { $0 + $1.images.count }, "screenshot")
        let total = "Total: \(verb) \(bytes) on \(plural(deletions.count, "day")) (\(screenshots))."
        guard apply else {
            print(total + " Add --apply to delete them.")
            return 0
        }
        print(total + " Now:\n")
        printSizes(days)
        return 0
    }

    /// Bytes per day, newest first, with a total.
    private func printSizes(_ days: [String]) {
        let sizes = days.map { store.size(day: $0) }
        zip(days, sizes).forEach { print("\($0)  \(megabytes($1))") }
        print("Total  \(megabytes(sizes.reduce(0, +)))\n")
    }

    /// One old day's tidy: screenshots to delete, and its rows repointed at the screenshots that stay.
    private struct DaySlim {
        let day: String
        let rows: JournalStore.DayRows
        let images: [String]
        let frames: [FrameRecord]
        let bytes: Int64
    }

    private struct Refusal: Error {
        let reason: String
    }

    private func slim(_ day: String) -> Result<DaySlim, Refusal> {
        guard let rows = try? store.rows(day: day) else { return .failure(Refusal(reason: "Couldn't read this day's rows.")) }
        let plan = Tidy.plan(
            frames: rows.frames, sessions: rows.sessions,
            notes: rows.events.filter { $0.kind == .note }, imagesOnDisk: store.imagesOnDisk(day: day)
        )
        switch plan {
        case let .slim(images, frames):
            return .success(DaySlim(day: day, rows: rows, images: images, frames: frames, bytes: store.size(day: day, files: images)))
        case .refused(let reason):
            return .failure(Refusal(reason: reason))
        }
    }

    // MARK: rebuild

    private func rebuild() -> Int32 {
        let days = store.dayNames().sorted()
        do {
            for day in days { try store.summarize(day: day) }
        } catch { return failed(error) }
        print("Rebuilt \(plural(days.count, "day")), index.md and week.md.")
        return 0
    }

    // MARK: label

    private typealias Ask = SessionSorter.Ask

    private func label(_ choice: DayChoice, again: Bool, titlesOnly: Bool, apply: Bool) -> Int32 {
        let setup: LabelSetup
        switch store.labelSetup() {
        case .success(let found): setup = found
        case .failure(let error): return failed(error)
        }
        let days = choice.pick(from: store.dayNames())
        if case .on(let day) = choice, days.isEmpty {
            print("No captured day \(day).")
            return 1
        }
        let asks: [Ask]
        let sorter = SessionSorter(store: store), now = Date()
        do { asks = try days.flatMap { try sorter.pending($0, setup: setup, titlesOnly: titlesOnly, again: again, now: now) } } catch { return failed(error) }

        print(setup.about.isEmpty ? "No description of your work yet (Settings, or about in labels.json)." : "About your work: \(setup.about)")
        print("Task kinds: \(setup.kinds.map(\.name).joined(separator: ", ")).")
        for day in days {
            let count = asks.filter { $0.day == day }.count, looks = asks.filter { $0.day == day && $0.screenshot != nil }.count
            if count > 0 { print("\(day): \(plural(count, "session")) to label\(looks > 0 ? ", \(looks) with the screenshot" : "").") }
        }
        guard !asks.isEmpty else {
            print("Every session is labelled.\n")
            printHandoff(days, setup: setup)
            return 0
        }
        let sent = titlesOnly ? "your description, app, window titles and durations" : "your description, app, window titles, durations and up to 600 characters of screen text (keys redacted)"
        let retention = DecisionGateway.zeroRetention ? "zero data retention, no prompt training" : "no prompt training"
        print("Sends, per session: \(sent), to \(DecisionGateway.model) through the Vercel AI Gateway (\(retention)).")
        if asks.contains(where: { $0.screenshot != nil }) {
            print("Sessions with nothing redacted on screen send the screenshot too (Settings → Journal).")
        }
        guard apply else {
            print("\nDry run: nothing sent. Add --apply to label them.\n")
            printHandoff(days, setup: setup)
            return 0
        }
        guard let gateway = DecisionGateway.configured() else {
            print("\nNo AI Gateway key: save one in Settings → General, or set \(GatewayKey.envName).")
            return 1
        }

        let outcome: SessionSorter.Outcome
        switch blocking({ await sorter.sort(asks, setup: setup, gateway: gateway) }) {
        case .success(let found): outcome = found
        case .failure(let error): return failed(error)
        }
        let failures = outcome.failures
        print("\nLabelled \(plural(outcome.sorted, "session")).")
        if let first = failures.first {
            print("\(plural(failures.count, "session")) failed (first: \(first)). Run again to retry them.")
        }
        print("")
        printHandoff(days, setup: setup)
        return failures.isEmpty ? 0 : 1
    }

    // MARK: cases

    /// Every session whose screenshot can be sent, whatever its labels say. Nothing redacted, since a key on screen would leave as pixels.
    private func lookAsks(_ day: String, setup: LabelSetup) throws -> [Ask] {
        let rows = try store.rows(day: day)
        let sessions = rows.sessions
        return sessions.indices.compactMap { i in
            let state = SessionSorter.state(at: i, of: sessions, frames: rows.frames, setup: setup, textLimit: 600)
            let image = store.screenshot(of: sessions[i])
            guard Labeling.wantsLook(state), FileManager.default.fileExists(atPath: image.path) else { return nil }
            return Ask(day: day, session: sessions[i], state: state, screenshot: image)
        }
    }

    /// One folder per session: the request as sent (the image beside it as screen.jpg), and the raw reply.
    /// Holds screenshots and screen text, so it belongs outside any repository.
    private func cases(day: String?, out: URL, apply: Bool) -> Int32 {
        let setup: LabelSetup
        switch store.labelSetup() {
        case .success(let found): setup = found
        case .failure(let error): return failed(error)
        }
        let days = day.map { [$0] } ?? store.dayNames().sorted()
        let asks: [Ask]
        do { asks = try days.flatMap { try lookAsks($0, setup: setup) } } catch { return failed(error) }
        print("\(plural(asks.count, "session")) with a screenshot and nothing redacted, to \(DecisionGateway.model); nothing is labelled.")
        guard apply else {
            print("Dry run: nothing sent. Add --apply to ask and keep them in \(out.path).")
            return 0
        }
        guard let gateway = DecisionGateway.configured() else {
            print("No AI Gateway key: save one in Settings → General, or set \(GatewayKey.envName).")
            return 1
        }
        let kinds = setup.kinds
        let results = blocking {
            await withTaskGroup(of: (Ask, Data?, Result<CaseFiles, LabelError>).self) { group in
                var results: [(Ask, Data?, Result<CaseFiles, LabelError>)] = []
                var next = asks.makeIterator()
                func start() {
                    guard let ask = next.next() else { return }
                    group.addTask {
                        guard let jpeg = ask.screenshot.flatMap({ ImageCodec.jpeg(at: $0) }),
                              let body = try? DecisionGateway.body(ask.state, kinds: kinds, screenshot: jpeg)
                        else { return (ask, nil, .failure(LabelError(message: "Couldn't read the screenshot."))) }
                        return (ask, jpeg, await gateway.reply(to: body, withImage: true).map { reply in Self.caseFiles(body: body, reply: reply) })
                    }
                }
                for _ in 0..<8 { start() }
                for await result in group {
                    results.append(result)
                    start()
                }
                return results
            }
        }
        var kept = 0, failures: [String] = []
        for (ask, jpeg, result) in results {
            switch result {
            case .success(let files):
                let folder = out.appending(path: caseName(ask))
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try files.request.write(to: folder.appending(path: "request.json"))
                    try files.reply.write(to: folder.appending(path: "reply.json"))
                    try jpeg?.write(to: folder.appending(path: "screen.jpg"))
                    kept += 1
                } catch { failures.append(error.localizedDescription) }
            case .failure(let error): failures.append(error.message)
            }
        }
        print("Kept \(plural(kept, "case")) in \(out.path).")
        if let first = failures.first { print("\(plural(failures.count, "session")) failed (first: \(first)).") }
        return failures.isEmpty ? 0 : 1
    }

    private struct CaseFiles: Sendable {
        let request: Data
        let reply: Data
    }

    /// The request without the base64 image, pretty, so a person or a replay can read it.
    private static func caseFiles(body: Data, reply: Data) -> CaseFiles {
        func pretty(_ data: Data, dropping key: String? = nil) -> Data {
            guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
            if let key { object[key] = nil }
            return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? data
        }
        return CaseFiles(request: pretty(body, dropping: "assets"), reply: pretty(reply))
    }

    private func caseName(_ ask: Ask) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = store.timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HHmmss"
        return formatter.string(from: ask.session.start)
    }

    /// Time per task, then the windows agents could take most time off, across the days.
    private func printHandoff(_ days: [String], setup: LabelSetup) {
        var sessions: [Session] = [], labels: [Label] = []
        for day in days {
            guard let rows = try? store.rows(day: day), let found = try? store.labels(day: day) else { continue }
            sessions += rows.sessions
            labels += found
        }
        let tasks = Labeling.tasks(sessions: sessions, labels: labels, def: setup.def)
        guard !tasks.isEmpty else { return }
        print("Time by task (all / work / what agents could take over of the work):")
        for t in tasks {
            print("  \(Format.clock(t.seconds))\t\(Format.clock(t.work))\t\(Format.clock(t.handoff))\t\(t.task)")
        }
        let top = Labeling.candidates(sessions: sessions, labels: labels, def: setup.def).filter { $0.handoff >= 60 }.prefix(15)
        guard !top.isEmpty else { return }
        print("\nWhere to look first (windows by work time agents could take over; read their frames before believing it):")
        for c in top {
            print("  \(Format.clock(c.handoff)) of \(Format.clock(c.seconds))\t\(c.task)\t\(c.app) | \(c.window)\t\(plural(c.sessions, "session"))")
        }
    }

    /// The command line is synchronous; network work runs on the cooperative pool while it waits.
    private func blocking<T>(_ work: @escaping @Sendable () async -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: T?
        Task.detached {
            result = await work()
            done.signal()
        }
        done.wait()
        return result!
    }

    // MARK: polish

    /// The same request the polish shortcut sends; nothing is pasted.
    private func polish(_ text: String, words: [String]) -> Int32 {
        guard let gateway = SpeechGateway.configured() else {
            print("No AI Gateway key: save one in Settings → General, or set \(GatewayKey.envName).")
            return 1
        }
        switch blocking({ await gateway.polish(text, words: words) }) {
        case .success(let polished):
            print(polished)
            return 0
        case .failure(let error): return failed(message: error.message)
        }
    }

    // MARK: dictate

    /// The same two requests the app sends after the second tap; nothing is pasted.
    private func dictate(audio: URL, selection: String?, words: [String], language: DictationLanguage) -> Int32 {
        guard let wav = try? Data(contentsOf: audio) else {
            print("Can't read \(audio.path).")
            return 1
        }
        guard let gateway = SpeechGateway.configured() else {
            print("No AI Gateway key: save one in Settings → General, or set \(GatewayKey.envName).")
            return 1
        }
        let intent = DictationIntent(selection: selection)
        let started = Date()
        let transcript: String
        switch blocking({ await gateway.transcribe(wav, words: words, language: language) }) {
        case .success(let text): transcript = text
        case .failure(let error): return failed(message: error.message)
        }
        let heard = Date()
        print("Heard (\(String(format: "%.1f", heard.timeIntervalSince(started))) s): \(transcript)")
        guard !transcript.isEmpty else { return 1 }
        switch blocking({ await gateway.rewrite(intent, transcript: transcript, words: words) }) {
        case .success(let text):
            print("Typed (\(String(format: "%.1f", Date().timeIntervalSince(heard))) s): \(text)")
            return 0
        case .failure(let error):
            return failed(message: error.message)
        }
    }

    // MARK: show

    /// The same requests a Show & Tell sends for its narration; nothing is copied.
    private func show(audio: URL, words: [String], language: DictationLanguage) -> Int32 {
        guard let wav = try? Data(contentsOf: audio) else {
            print("Can't read \(audio.path).")
            return 1
        }
        guard let gateway = SpeechGateway.configured() else {
            print("No AI Gateway key: save one in Settings → General, or set \(GatewayKey.envName).")
            return 1
        }
        switch blocking({ await ShowNarration.sentences(of: wav, words: words, language: language, through: gateway) }) {
        case .success(let sentences):
            let seconds = Double(WAV.samples(of: wav).count) / Double(Microphone.sampleRate)
            let record = Show.Record(id: "", startedAt: Date(), duration: seconds, app: nil, window: nil, place: nil, frames: [], narration: sentences)
            print(Show.prompt(record, folder: ""))
            return 0
        case .failure(let error): return failed(message: error.message)
        }
    }

    // MARK: whatsapp

    private func whatsapp(chat name: String?, last: Int, out: URL) -> Int32 {
        let chats: [WhatsApp.Chat]
        switch WhatsAppStore.chats() {
        case .success(let found): chats = found
        case .failure(let failure): return failed(message: "\(failure)")
        }
        let wanted = name ?? WhatsAppWindow.openChatName()
        guard let chat = WhatsApp.chat(named: wanted, among: chats) else {
            print(wanted.map { "No WhatsApp chat named \($0)." } ?? "No chat open in WhatsApp; name one with --chat.")
            return 1
        }
        switch blocking({ await WhatsAppArchive.save(chat, selection: .last(last), to: out) }) {
        case .success(let saved):
            print("Saved \(saved.messages) messages from \(chat.name) to \(saved.zip.path).")
            if saved.missing > 0 { print("\(saved.missing) media files were never downloaded to this Mac and are marked omitted.") }
            if saved.untranscribed > 0 { print("\(saved.untranscribed) voice notes couldn't be transcribed.") }
            return 0
        case .failure(let failure):
            return failed(message: "\(failure)")
        }
    }

    // MARK: meetings

    private func meetings(_ action: JournalCommand.MeetingsAction) -> Int32 {
        let meetingStore = MeetingStore(root: store.root)
        switch action {
        case .list:
            let records = meetingStore.listMeetings()
            guard !records.isEmpty else {
                print("No meetings recorded yet.")
                return 0
            }
            for record in records {
                let speakers = record.speakers.map(\.resolvedName).joined(separator: ", ")
                print("\(record.id)\t\(Format.clock(record.durationSeconds))\t\(record.title)\t[\(speakers)]")
            }
            return 0

        case .show(let id):
            guard let record = meetingStore.loadMeeting(id: id) else {
                return failed(message: "No meeting with id \(id).")
            }
            print(record.notesMarkdown(timeZone: store.timeZone))
            print("---\n")
            print(record.transcriptMarkdown(timeZone: store.timeZone))
            return 0

        case let .process(audioPath, mono, title, language):
            let sourceURL = URL(filePath: audioPath)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                return failed(message: "Audio file not found: \(audioPath)")
            }
            guard let gateway = SpeechGateway.configured() else {
                return failed(message: "No AI Gateway key: save one in Settings → General, or set \(GatewayKey.envName).")
            }
            let startedAt = Date()
            let folderID = meetingStore.uniqueFolderID(
                startedAt: startedAt,
                appName: nil,
                title: title ?? sourceURL.deletingPathExtension().lastPathComponent
            )
            let dir = meetingStore.meetingDir(folderID)
            let audioFilename = "audio.\(sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension.lowercased())"
            let destAudio = meetingStore.audioURL(for: folderID, filename: audioFilename)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: sourceURL, to: destAudio)
                let initial = MeetingRecord(
                    id: folderID,
                    title: title ?? sourceURL.deletingPathExtension().lastPathComponent,
                    startedAt: startedAt,
                    language: language,
                    audioFilename: audioFilename,
                    isStereoDualTrack: !mono,
                    status: .pendingTranscription
                )
                try meetingStore.saveMeeting(initial)
            } catch {
                return failed(error)
            }

            let pipeline = MeetingPipeline(meetingStore: meetingStore, journalStore: store, gateway: gateway)
            let result = blocking {
                await pipeline.process(meetingID: folderID, forceMono: mono)
            }
            switch result {
            case .success(let record):
                print("Processed meeting: \(record.id)")
                print("Title: \(record.title)")
                print("Duration: \(Format.clock(record.durationSeconds))")
                print("Speakers (\(record.speakers.count)):")
                for spk in record.speakers {
                    let matchInfo = spk.suggestionSource.map { " [\($0.rawValue)]" } ?? ""
                    let suggestion = spk.suggestedName.map { " (suggested: \($0))" } ?? ""
                    print("  - \(spk.rawID): \(spk.resolvedName)\(matchInfo)\(suggestion) — \(String(format: "%.1fs", spk.speakingSeconds))")
                }
                print("Notes: \(meetingStore.notesURL(for: record.id).path)")
                print("Transcript: \(meetingStore.transcriptURL(for: record.id).path)")
                return 0
            case .failure(let error):
                return failed(message: error.message)
            }

        case let .assign(meetingID, speakerID, personName):
            guard let record = meetingStore.loadMeeting(id: meetingID) else {
                return failed(message: "No meeting with id \(meetingID).")
            }
            guard let slot = record.speaker(for: speakerID) else {
                return failed(message: "No speaker \(speakerID) in meeting \(meetingID).")
            }
            let newcomer = Person(name: personName)
            let attribution = meetingStore.updatePeople { directory in
                let person = directory.findByNameOrAlias(personName) ?? newcomer
                return directory.upserting(person).attributing(
                    speakerID: speakerID,
                    meetingID: meetingID,
                    embedding: slot.embedding,
                    at: record.startedAt,
                    to: person.id,
                    insteadOf: slot.personID
                )
            }
            guard case .success(let directory) = attribution, var person = directory.findByNameOrAlias(personName) else {
                return failed(message: "Could not save \(personName) to people.json.")
            }
            let personID = person.id
            if person.clipFilename == nil,
               case .success(let clipFilename) = blocking({ await meetingStore.saveVoiceClip(of: slot, in: record, for: personID) }) {
                meetingStore.updatePeople { directory in
                    guard var saved = directory.person(id: personID) else { return directory }
                    saved.clipFilename = clipFilename
                    return directory.upserting(saved)
                }
                person.clipFilename = clipFilename
            }
            do {
                try meetingStore.saveMeeting(record.assigning(speakerID: speakerID, personID: person.id, displayName: person.name))
            } catch {
                return failed(error)
            }
            print("Assigned \(speakerID) in \(meetingID) to \(person.name) (voice samples: \(person.voiceSamples.count), clip: \(person.clipFilename ?? "none")).")
            return 0
        }
    }

    // MARK: shared

    /// The app appends to today's files, so it's quit while they're rewritten and reopened after.
    private func withAppQuit(_ body: () -> Int32) -> Int32 {
        guard ownsRealJournal else { return body() }
        let app = RunningApp.quit()
        if app != nil { print("Quit Screen Journal while the journal changes.") }
        defer {
            if let app {
                RunningApp.reopen(app)
                print("Reopened Screen Journal.")
            }
        }
        return body()
    }

    private func failed(message: String) -> Int32 {
        FileHandle.standardError.write(Data("Failed: \(message)\n".utf8))
        return 1
    }

    private func failed(_ error: Error) -> Int32 {
        FileHandle.standardError.write(Data("Failed: \(error.localizedDescription)\n".utf8))
        return 1
    }

    private func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = store.timeZone
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    private func megabytes(_ bytes: Int64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_000_000)
    }

    private func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}
