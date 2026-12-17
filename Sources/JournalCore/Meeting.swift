import Foundation

public enum MeetingStatus: Codable, Equatable, Sendable {
    case recording
    case pendingTranscription
    case transcribing
    case matchingSpeakers
    case analyzing
    case ready
    case failed(stage: String, message: String)

    public var isProcessing: Bool {
        switch self {
        case .pendingTranscription, .transcribing, .matchingSpeakers, .analyzing: true
        default: false
        }
    }

    public var resumesAtLaunch: Bool {
        self == .recording || isProcessing
    }
}

/// Names the on-disk checkpoint of one transcribed audio piece, so a retry only pays for the pieces still missing.
public struct TranscriptChunkKey: Equatable, Sendable {
    public enum Track: String, Sendable {
        case remote
        case mic
    }

    public let track: Track
    public let startSample: Int
    public let endSample: Int
    public let language: DictationLanguage

    public init(track: Track, startSample: Int, endSample: Int, language: DictationLanguage) {
        self.track = track
        self.startSample = startSample
        self.endSample = endSample
        self.language = language
    }

    public var filename: String {
        "mai-2.5-\(track.rawValue)-\(startSample)-\(endSample)-\(language.rawValue).json"
    }
}

public enum SpeakerSuggestionSource: String, Codable, Equatable, Sendable {
    case voiceAuto
    case voiceVerified
    case transcriptAndScreen
    case manual
}

/// One voice in a meeting: either `"You"` (mic channel) or `"Person N"` (diarized remote/mono speaker).
public struct SpeakerSlot: Codable, Equatable, Identifiable, Sendable {
    public var id: String { rawID }
    public let rawID: String
    public var label: String
    public let isMe: Bool
    public var personID: UUID?
    public var displayName: String?
    public var suggestedPersonID: UUID?
    public var suggestedName: String?
    public var suggestionConfidence: Double?
    public var suggestionSource: SpeakerSuggestionSource?
    public var suggestionReason: String?
    public var embedding: [Float]?
    public var speakingSeconds: Double
    public var previewStart: Double?
    public var previewEnd: Double?
    /// The cleanest stretch of this speaker alone, saved as their voice clip once they are named.
    public var voiceClipStart: Double?
    public var voiceClipEnd: Double?

    public init(
        rawID: String,
        label: String,
        isMe: Bool = false,
        personID: UUID? = nil,
        displayName: String? = nil,
        suggestedPersonID: UUID? = nil,
        suggestedName: String? = nil,
        suggestionConfidence: Double? = nil,
        suggestionSource: SpeakerSuggestionSource? = nil,
        suggestionReason: String? = nil,
        embedding: [Float]? = nil,
        speakingSeconds: Double = 0,
        previewStart: Double? = nil,
        previewEnd: Double? = nil,
        voiceClipStart: Double? = nil,
        voiceClipEnd: Double? = nil
    ) {
        self.rawID = rawID
        self.label = label
        self.isMe = isMe
        self.personID = personID
        self.displayName = displayName
        self.suggestedPersonID = suggestedPersonID
        self.suggestedName = suggestedName
        self.suggestionConfidence = suggestionConfidence
        self.suggestionSource = suggestionSource
        self.suggestionReason = suggestionReason
        self.embedding = embedding
        self.speakingSeconds = speakingSeconds
        self.previewStart = previewStart
        self.previewEnd = previewEnd
        self.voiceClipStart = voiceClipStart
        self.voiceClipEnd = voiceClipEnd
    }

    public var voiceClipRange: ClosedRange<Double>? {
        guard let start = voiceClipStart ?? previewStart, let end = voiceClipEnd ?? previewEnd, end > start else { return nil }
        return start...end
    }

    /// Name shown in transcript and notes: confirmed name if assigned, otherwise the canonical label (`You` / `Person N`).
    public var resolvedName: String {
        if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return displayName
        }
        return label
    }

    public var isConfirmed: Bool {
        displayName != nil || personID != nil || isMe
    }
}

public struct TranscriptSegment: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public var speakerID: String
    public var text: String

    public init(start: Double, end: Double, speakerID: String, text: String) {
        self.start = start
        self.end = end
        self.speakerID = speakerID
        self.text = text
    }

    public var duration: Double { max(0, end - start) }
}

public struct MeetingAnalysis: Codable, Equatable, Sendable {
    public struct Decision: Codable, Equatable, Sendable {
        public var text: String
        public var timestampSeconds: Double?

        public init(text: String, timestampSeconds: Double? = nil) {
            self.text = text
            self.timestampSeconds = timestampSeconds
        }
    }

    public struct ActionItem: Codable, Equatable, Sendable {
        public var ownerSpeakerID: String?
        public var ownerName: String?
        public var task: String
        public var due: String?
        public var timestampSeconds: Double?

        public init(
            ownerSpeakerID: String? = nil,
            ownerName: String? = nil,
            task: String,
            due: String? = nil,
            timestampSeconds: Double? = nil
        ) {
            self.ownerSpeakerID = ownerSpeakerID
            self.ownerName = ownerName
            self.task = task
            self.due = due
            self.timestampSeconds = timestampSeconds
        }
    }

    public struct Topic: Codable, Equatable, Sendable {
        public var title: String
        public var summary: String
        public var timestampSeconds: Double?

        public init(title: String, summary: String, timestampSeconds: Double? = nil) {
            self.title = title
            self.summary = summary
            self.timestampSeconds = timestampSeconds
        }
    }

    public struct SpeakerGuess: Codable, Equatable, Sendable {
        public let speakerID: String
        public let suggestedName: String
        public let confidence: Double
        public let reason: String

        public init(speakerID: String, suggestedName: String, confidence: Double, reason: String) {
            self.speakerID = speakerID
            self.suggestedName = suggestedName
            self.confidence = confidence
            self.reason = reason
        }
    }

    public var title: String
    public var tldr: String
    public var decisions: [Decision]
    public var actionItems: [ActionItem]
    public var topics: [Topic]
    public var openQuestions: [String]
    public var speakerGuesses: [SpeakerGuess]

    public init(
        title: String,
        tldr: String,
        decisions: [Decision] = [],
        actionItems: [ActionItem] = [],
        topics: [Topic] = [],
        openQuestions: [String] = [],
        speakerGuesses: [SpeakerGuess] = []
    ) {
        self.title = title
        self.tldr = tldr
        self.decisions = decisions
        self.actionItems = actionItems
        self.topics = topics
        self.openQuestions = openQuestions
        self.speakerGuesses = speakerGuesses
    }
}

/// Complete persisted state of one recorded meeting (`~/ScreenJournal/meetings/<id>/meeting.json`).
public struct MeetingRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public let startedAt: Date
    public var endedAt: Date?
    public var durationSeconds: Double
    public var appName: String?
    public var bundleID: String?
    public var windowTitle: String?
    public var language: DictationLanguage
    public var audioFilename: String?
    public var isStereoDualTrack: Bool
    public var status: MeetingStatus
    public var speakers: [SpeakerSlot]
    public var segments: [TranscriptSegment]
    public var analysis: MeetingAnalysis?
    public var ocrSummary: String?

    public init(
        id: String,
        title: String,
        startedAt: Date,
        endedAt: Date? = nil,
        durationSeconds: Double = 0,
        appName: String? = nil,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        language: DictationLanguage = .default,
        audioFilename: String? = "audio.m4a",
        isStereoDualTrack: Bool = true,
        status: MeetingStatus = .recording,
        speakers: [SpeakerSlot] = [],
        segments: [TranscriptSegment] = [],
        analysis: MeetingAnalysis? = nil,
        ocrSummary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.language = language
        self.audioFilename = audioFilename
        self.isStereoDualTrack = isStereoDualTrack
        self.status = status
        self.speakers = speakers
        self.segments = segments
        self.analysis = analysis
        self.ocrSummary = ocrSummary
    }

    /// Generates a deterministic, filesystem-safe folder name such as `2026-11-28-1430-google-meet`.
    public static func folderID(startedAt: Date, appName: String?, title: String?, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        let prefix = formatter.string(from: startedAt)
        let source = [title, appName].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? "meeting"
        let slug = slugify(source)
        return "\(prefix)-\(slug)"
    }

    public static func slugify(_ raw: String) -> String {
        let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let allowed = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let collapsed = String(allowed)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        let trimmed = String(collapsed.prefix(36)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "meeting" : trimmed
    }

    public var hasIdentifiedSpeakers: Bool {
        !segments.isEmpty && !speakers.isEmpty
    }

    public func speaker(for rawID: String) -> SpeakerSlot? {
        speakers.first { $0.rawID == rawID }
    }

    public func displayName(for rawID: String) -> String {
        speaker(for: rawID)?.resolvedName ?? rawID
    }

    public func dayStamp(timeZone: TimeZone) -> String {
        DayStamp(startedAt, in: timeZone).string
    }

    /// Applies LLM analysis and maps speaker guesses onto unassigned speaker slots without overwriting confirmed names.
    public func applying(analysis: MeetingAnalysis, directory: PeopleDirectory) -> MeetingRecord {
        var copy = self
        copy.analysis = analysis
        let trimmedTitle = analysis.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            let genericTitles: Set<String> = ["meeting", "reunião", "google meet", "zoom", "microsoft teams", "facetime", "slack", "discord", "whatsapp"]
            let currentLower = copy.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let appLower = (copy.appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if currentLower.isEmpty || genericTitles.contains(currentLower) || currentLower == appLower {
                copy.title = trimmedTitle
            }
        }

        for guess in analysis.speakerGuesses {
            guard let index = copy.speakers.firstIndex(where: { $0.rawID == guess.speakerID }) else { continue }
            guard !copy.speakers[index].isConfirmed else { continue }
            let existingConf = copy.speakers[index].suggestionConfidence ?? 0
            // Keep high-confidence voice verification over weaker text guesses.
            if copy.speakers[index].suggestionSource == .voiceVerified && existingConf >= guess.confidence {
                continue
            }
            let guessedName = guess.suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !guessedName.isEmpty else { continue }
            let matchedPerson = directory.findByNameOrAlias(guessedName)
            copy.speakers[index].suggestedName = matchedPerson?.name ?? guessedName
            copy.speakers[index].suggestedPersonID = matchedPerson?.id
            copy.speakers[index].suggestionConfidence = guess.confidence
            copy.speakers[index].suggestionSource = .transcriptAndScreen
            copy.speakers[index].suggestionReason = guess.reason
        }
        return copy
    }

    /// Assigns a speaker slot to a saved person or one-off name and cascades the name across notes immediately.
    public func assigning(speakerID: String, personID: UUID?, displayName: String?) -> MeetingRecord {
        var copy = self
        guard let index = copy.speakers.firstIndex(where: { $0.rawID == speakerID }) else { return copy }
        let oldResolved = copy.speakers[index].resolvedName
        let oldLabel = copy.speakers[index].label
        let cleanedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (cleanedName?.isEmpty == false) ? cleanedName : nil

        copy.speakers[index].personID = personID
        copy.speakers[index].displayName = finalName
        if finalName != nil {
            copy.speakers[index].suggestedName = nil
            copy.speakers[index].suggestedPersonID = nil
            copy.speakers[index].suggestionConfidence = nil
            copy.speakers[index].suggestionReason = nil
            copy.speakers[index].suggestionSource = .manual
        }

        let newResolved = copy.speakers[index].resolvedName
        if var analysis = copy.analysis, oldResolved != newResolved {
            analysis = Self.replacingSpeakerName(
                in: analysis,
                speakerID: speakerID,
                oldNames: [oldResolved, oldLabel],
                newName: newResolved
            )
            copy.analysis = analysis
        }
        return copy
    }

    /// Merges a split speaker (`sourceSpeakerID`) into `targetSpeakerID`, updating segments, centroid, and notes.
    public func merging(sourceSpeakerID: String, into targetSpeakerID: String) -> MeetingRecord {
        guard sourceSpeakerID != targetSpeakerID,
              let sourceIndex = speakers.firstIndex(where: { $0.rawID == sourceSpeakerID }),
              let targetIndex = speakers.firstIndex(where: { $0.rawID == targetSpeakerID })
        else { return self }

        var copy = self
        let source = copy.speakers[sourceIndex]
        var target = copy.speakers[targetIndex]

        for i in copy.segments.indices where copy.segments[i].speakerID == sourceSpeakerID {
            copy.segments[i].speakerID = targetSpeakerID
        }

        let srcDur = Float(max(1.0, source.speakingSeconds))
        let dstDur = Float(max(1.0, target.speakingSeconds))
        if let srcVec = source.embedding, let dstVec = target.embedding, srcVec.count == dstVec.count {
            target.embedding = VoiceMath.weightedMean([(dstVec, dstDur), (srcVec, srcDur)])
        } else if target.embedding == nil {
            target.embedding = source.embedding
        }
        target.speakingSeconds += source.speakingSeconds
        copy.speakers[targetIndex] = target
        copy.speakers.remove(at: sourceIndex)

        if var analysis = copy.analysis {
            for i in analysis.actionItems.indices where analysis.actionItems[i].ownerSpeakerID == sourceSpeakerID {
                analysis.actionItems[i].ownerSpeakerID = targetSpeakerID
                analysis.actionItems[i].ownerName = target.resolvedName
            }
            analysis = Self.replacingSpeakerName(
                in: analysis,
                speakerID: targetSpeakerID,
                oldNames: [source.resolvedName, source.label],
                newName: target.resolvedName
            )
            copy.analysis = analysis
        }
        return copy
    }

    private static func replacingSpeakerName(
        in analysis: MeetingAnalysis,
        speakerID: String,
        oldNames: [String],
        newName: String
    ) -> MeetingAnalysis {
        var updated = analysis
        let uniqueOld = Array(Set(oldNames.filter { !$0.isEmpty && $0 != newName }))

        func replaceTokens(_ text: String) -> String {
            var out = text
            for old in uniqueOld {
                let escaped = NSRegularExpression.escapedPattern(for: old)
                let pattern = "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])"
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    let range = NSRange(out.startIndex..., in: out)
                    out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: newName))
                }
            }
            return out
        }

        updated.tldr = replaceTokens(updated.tldr)
        updated.decisions = updated.decisions.map {
            MeetingAnalysis.Decision(text: replaceTokens($0.text), timestampSeconds: $0.timestampSeconds)
        }
        updated.topics = updated.topics.map {
            MeetingAnalysis.Topic(title: replaceTokens($0.title), summary: replaceTokens($0.summary), timestampSeconds: $0.timestampSeconds)
        }
        updated.openQuestions = updated.openQuestions.map(replaceTokens)
        updated.actionItems = updated.actionItems.map { item in
            var copy = item
            if copy.ownerSpeakerID == speakerID {
                copy.ownerName = newName
            } else if let owner = copy.ownerName, uniqueOld.contains(owner) {
                copy.ownerName = newName
            }
            copy.task = replaceTokens(copy.task)
            return copy
        }
        return updated
    }

    public func transcriptMarkdown(timeZone: TimeZone) -> String {
        let headerDate = Self.formatHeaderDate(startedAt, timeZone: timeZone)
        let names = speakers.map(\.resolvedName).joined(separator: ", ")
        var lines = [
            "# \(title) — Transcript",
            "",
            "- Date: \(headerDate)",
            "- Duration: \(Format.clock(durationSeconds))",
        ]
        if let appName, !appName.isEmpty {
            lines.append("- App: \(appName)")
        }
        if !names.isEmpty {
            lines.append("- Speakers: \(names)")
        }
        lines.append("")

        for segment in segments {
            let speaker = displayName(for: segment.speakerID)
            let ts = Self.formatTimestamp(segment.start)
            lines.append("**[\(ts)] \(speaker):** \(segment.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public func notesMarkdown(timeZone: TimeZone) -> String {
        let headerDate = Self.formatHeaderDate(startedAt, timeZone: timeZone)
        let names = speakers.map(\.resolvedName).joined(separator: ", ")
        var lines = [
            "# \(title)",
            "",
            "- Date: \(headerDate)",
            "- Duration: \(Format.clock(durationSeconds))",
        ]
        if let appName, !appName.isEmpty {
            lines.append("- App: \(appName)")
        }
        if !names.isEmpty {
            lines.append("- Participants: \(names)")
        }
        lines.append("")

        guard let analysis else {
            lines.append("_Notes are not generated yet._")
            lines.append("")
            return lines.joined(separator: "\n")
        }

        if !analysis.tldr.isEmpty {
            lines += ["## TL;DR", "", analysis.tldr, ""]
        }
        if !analysis.decisions.isEmpty {
            lines += ["## Decisions", ""]
            for decision in analysis.decisions {
                let ts = decision.timestampSeconds.map { " [\(Self.formatTimestamp($0))]" } ?? ""
                lines.append("- \(decision.text)\(ts)")
            }
            lines.append("")
        }
        if !analysis.actionItems.isEmpty {
            lines += ["## Action Items", ""]
            for item in analysis.actionItems {
                let owner: String
                if let speakerID = item.ownerSpeakerID, let slot = speaker(for: speakerID) {
                    owner = slot.resolvedName
                } else if let ownerName = item.ownerName, !ownerName.isEmpty {
                    owner = ownerName
                } else {
                    owner = "Unassigned"
                }
                let due = item.due.flatMap { $0.isEmpty ? nil : " (due: \($0))" } ?? ""
                let ts = item.timestampSeconds.map { " [\(Self.formatTimestamp($0))]" } ?? ""
                lines.append("- [ ] **\(owner):** \(item.task)\(due)\(ts)")
            }
            lines.append("")
        }
        if !analysis.topics.isEmpty {
            lines += ["## Key Topics", ""]
            for topic in analysis.topics {
                let ts = topic.timestampSeconds.map { " [\(Self.formatTimestamp($0))]" } ?? ""
                lines.append("### \(topic.title)\(ts)")
                lines.append("")
                lines.append(topic.summary)
                lines.append("")
            }
        }
        if !analysis.openQuestions.isEmpty {
            lines += ["## Open Questions", ""]
            for question in analysis.openQuestions {
                lines.append("- \(question)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public static func parseTimestamp(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] ()"))
        let parts = cleaned.split(separator: ":").compactMap { Double($0) }
        switch parts.count {
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return nil
        }
    }

    private static func formatHeaderDate(_ date: Date, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    public static func decode(from data: Data) throws -> MeetingRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MeetingRecord.self, from: data)
    }

    public func encode(timeZone: TimeZone = .current) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let style = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone)
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(style))
        }
        return try encoder.encode(self)
    }
}

extension MeetingRecord {
    /// A recording made elsewhere: one mixed track named after its file, waiting to be transcribed like a finished recording.
    public static func imported(id: String, file: URL, recordedAt: Date, durationSeconds: Double, language: DictationLanguage) -> MeetingRecord {
        MeetingRecord(
            id: id,
            title: importedTitle(file),
            startedAt: recordedAt,
            endedAt: recordedAt.addingTimeInterval(durationSeconds),
            durationSeconds: durationSeconds,
            language: language,
            audioFilename: importedAudioFilename(file),
            isStereoDualTrack: false,
            status: .pendingTranscription
        )
    }

    public static func importedTitle(_ file: URL) -> String {
        let name = file.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Meeting" : name
    }

    /// Keeps the extension: AVFoundation reads the container from it.
    public static func importedAudioFilename(_ file: URL) -> String {
        let ext = file.pathExtension.lowercased()
        return ext.isEmpty ? "audio" : "audio.\(ext)"
    }
}

extension MeetingRecord {
    /// Where to listen to tell a speaker's voice: their longest turns, the opening seconds of each, in the order they were said.
    public func voiceSamples(of speakerID: String, count: Int = 3, seconds: Double = 5) -> [ClosedRange<Double>] {
        segments
            .filter { $0.speakerID == speakerID && $0.end > $0.start }
            .sorted { $0.end - $0.start > $1.end - $1.start }
            .prefix(count)
            .sorted { $0.start < $1.start }
            .map { $0.start...min($0.end, $0.start + seconds) }
    }
}
