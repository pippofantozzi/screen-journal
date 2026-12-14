import Foundation

/// Voxtral diarized transcription request/response wire codec for Vercel AI Gateway.
public enum MeetingTranscription {
    private struct Request: Encodable {
        struct Options: Encodable {
            struct Mistral: Encodable {
                let diarize: Bool
                let timestampGranularities: [String]
                let language: String?
                let contextBias: [String]?
            }
            let mistral: Mistral
            let gateway: Routing
        }
        let audio: String
        let mediaType: String
        let providerOptions: Options
    }

    private struct Response: Decodable {
        struct ProviderMetadata: Decodable {
            struct Mistral: Decodable {
                struct Segment: Decodable {
                    let startSecond: Double
                    let endSecond: Double
                    let speakerId: String?
                    let text: String
                }
                let segments: [Segment]?
            }
            let mistral: Mistral?
        }
        struct TopSegment: Decodable {
            let startSecond: Double?
            let endSecond: Double?
            let text: String?
        }
        let text: String?
        let segments: [TopSegment]?
        let providerMetadata: ProviderMetadata?
    }

    public static func request(
        audio: Data,
        mediaType: String = "audio/mp4",
        words: [String] = [],
        language: DictationLanguage = .default,
        diarize: Bool = true,
        zeroRetention: Bool = true
    ) throws -> Data {
        let mistral = Request.Options.Mistral(
            diarize: diarize,
            timestampGranularities: ["segment"],
            language: language.code,
            contextBias: words.isEmpty ? nil : Array(words.prefix(DictationWords.limit))
        )
        return try JSONEncoder().encode(Request(
            audio: audio.base64EncodedString(),
            mediaType: mediaType,
            providerOptions: .init(mistral: mistral, gateway: Routing(zeroRetention: zeroRetention))
        ))
    }

    public static func segments(
        from data: Data,
        chunkOffset: Double = 0,
        chunkDuration: Double? = nil,
        defaultSpeakerID: String = "speaker_0"
    ) -> Result<[TranscriptSegment], LabelError> {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            return .failure(LabelError(message: "Unexpected reply: \(String(decoding: data.prefix(200), as: UTF8.self))"))
        }
        var rawSegments: [TranscriptSegment] = []
        if let mistralSegments = response.providerMetadata?.mistral?.segments, !mistralSegments.isEmpty {
            rawSegments = mistralSegments.map { seg in
                TranscriptSegment(
                    start: seg.startSecond,
                    end: seg.endSecond,
                    speakerID: (seg.speakerId?.isEmpty == false ? seg.speakerId! : defaultSpeakerID),
                    text: seg.text
                )
            }
        } else if let topSegments = response.segments, !topSegments.isEmpty {
            rawSegments = topSegments.compactMap { seg in
                guard let text = seg.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return TranscriptSegment(
                    start: seg.startSecond ?? 0,
                    end: seg.endSecond ?? (seg.startSecond ?? 0),
                    speakerID: defaultSpeakerID,
                    text: text
                )
            }
        } else if let text = response.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            rawSegments = [TranscriptSegment(start: 0, end: chunkDuration ?? 0, speakerID: defaultSpeakerID, text: text)]
        }

        let trimmed = chunkDuration.map { MeetingDiarization.trimHallucinations(rawSegments, chunkDuration: $0) } ?? rawSegments
        let shifted = trimmed.map { seg in
            TranscriptSegment(
                start: seg.start + chunkOffset,
                end: seg.end + chunkOffset,
                speakerID: seg.speakerID,
                text: seg.text
            )
        }
        return .success(shifted)
    }
}

/// Decides whether two concatenated clips (`[clipA, silence, clipB]`) belong to the same speaker in Voxtral's output.
public enum PairwiseVoiceGate {
    public static func isSameSpeaker(segments: [TranscriptSegment], boundarySeconds: Double) -> Bool {
        var beforeDurations: [String: Double] = [:]
        var afterDurations: [String: Double] = [:]

        for seg in segments where seg.duration > 0.05 {
            let mid = (seg.start + seg.end) / 2.0
            if mid < boundarySeconds {
                beforeDurations[seg.speakerID, default: 0] += seg.duration
            } else {
                afterDurations[seg.speakerID, default: 0] += seg.duration
            }
        }
        guard let domBefore = beforeDurations.max(by: { $0.value < $1.value })?.key,
              let domAfter = afterDurations.max(by: { $0.value < $1.value })?.key
        else { return false }
        return domBefore == domAfter
    }
}

/// Extracts a compact, secret-redacted digest of Screen Journal frames captured during a meeting.
public enum MeetingOCRContext {
    public static func digest(
        frames: [FrameRecord],
        from start: Date,
        to end: Date,
        maxChars: Int = 2500
    ) -> String {
        let headerLimit = 12
        let lineLimit = 60
        var windowHeaders: [String] = []
        var seenHeaders = Set<String>()
        var salientLines: [String] = []
        var seenLines = Set<String>()

        for frame in frames where frame.end >= start && frame.start <= end && frame.secretOnScreen != true {
            if windowHeaders.count == headerLimit && salientLines.count == lineLimit { break }
            let headerParts = [frame.app, frame.windowTitle, frame.place]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if windowHeaders.count < headerLimit && !headerParts.isEmpty {
                let header = Secrets.redact(headerParts.joined(separator: " — "))
                if seenHeaders.insert(header).inserted {
                    windowHeaders.append(header)
                }
            }

            guard salientLines.count < lineLimit else { continue }
            let rawLines: [String]
            if let text = frame.text {
                rawLines = text.components(separatedBy: .newlines)
            } else if let newLines = frame.newLines {
                rawLines = newLines
            } else {
                rawLines = []
            }

            for raw in rawLines {
                let trimmed = Secrets.redact(raw.trimmingCharacters(in: .whitespacesAndNewlines))
                guard trimmed.count >= 3, trimmed.count <= 140 else { continue }
                let key = trimmed.lowercased()
                if seenLines.insert(key).inserted {
                    salientLines.append(trimmed)
                    if salientLines.count == lineLimit { break }
                }
            }
        }

        var parts: [String] = []
        if !windowHeaders.isEmpty {
            parts.append("Windows on screen:\n" + windowHeaders.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !salientLines.isEmpty {
            parts.append("On-screen text excerpts:\n" + salientLines.joined(separator: "\n"))
        }
        let joined = parts.joined(separator: "\n\n")
        if joined.count <= maxChars { return joined }
        return String(joined.prefix(maxChars)) + "\n…"
    }
}

/// DeepSeek structured meeting breakdown codec (`deepseek/deepseek-v4.1-flash-1017`).
public enum MeetingAnalysisCodec {
    public static let defaultModel = "deepseek/deepseek-v4.1-flash-1017"

    public static let systemInstructions = """
        You turn a diarized meeting transcript into clear, accurate, trustworthy meeting notes.
        Write all text (title, TL;DR, decisions, action items, topics, open questions) in the SAME language the meeting was spoken in (Brazilian Portuguese if Portuguese, English if English).
        Never invent decisions, owners, deadlines, or facts that were not actually said.
        When referring to unnamed speakers, keep their exact canonical label (e.g. "You", "Person 1", "Person 2") so the app can automatically replace them when the user assigns names.
        Also look for clues in the transcript (e.g. "Oi Ana", "valeu Bruno") and in <screen_context> (participant names on screen) to suggest who each unnamed speaker ("Person N") might be — including people who are not in <known_people>. Never guess a name without real evidence.
        Reply with a single valid JSON object matching this exact schema and nothing else:
        {
          "title": "Short specific meeting title (3-7 words)",
          "tldr": "2-4 crisp sentences covering the purpose, key outcomes, and next steps.",
          "decisions": [
            { "text": "What was decided", "timestampSeconds": 125 }
          ],
          "actionItems": [
            { "ownerSpeakerID": "speaker_1 or me or null", "ownerName": "Speaker label or name", "task": "Concrete action", "due": "Optional deadline or null", "timestampSeconds": 240 }
          ],
          "topics": [
            { "title": "Topic name", "summary": "1-3 concise sentences", "timestampSeconds": 60 }
          ],
          "openQuestions": ["Unresolved question or blocker"],
          "speakerGuesses": [
            { "speakerID": "speaker_1", "suggestedName": "First Last", "confidence": 0.85, "reason": "Addressed by name at 01:12 and visible on Meet participant tile" }
          ]
        }
        """

    private struct Request: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        struct Options: Encodable { let gateway: Routing }
        let model: String
        let messages: [Message]
        let temperature = 0.1
        let providerOptions: Options
    }

    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
        }
        let choices: [Choice]
    }

    private struct RawAnalysis: Decodable {
        struct RawDecision: Decodable {
            let text: String
            let timestampSeconds: Double?
        }
        struct RawActionItem: Decodable {
            let ownerSpeakerID: String?
            let ownerName: String?
            let task: String
            let due: String?
            let timestampSeconds: Double?
        }
        struct RawTopic: Decodable {
            let title: String
            let summary: String
            let timestampSeconds: Double?
        }
        struct RawGuess: Decodable {
            let speakerID: String
            let suggestedName: String
            let confidence: Double?
            let reason: String?
        }
        let title: String?
        let tldr: String?
        let decisions: [RawDecision]?
        let actionItems: [RawActionItem]?
        let topics: [RawTopic]?
        let openQuestions: [String]?
        let speakerGuesses: [RawGuess]?
    }

    public static func request(
        model: String = defaultModel,
        record: MeetingRecord,
        knownPeople: [Person],
        ocrContext: String?,
        customPrompt: String? = nil,
        zeroRetention: Bool = true
    ) throws -> Data {
        var sections: [String] = []

        var metaLines = ["App: \(record.appName ?? "Unknown")", "Duration: \(Format.clock(record.durationSeconds))"]
        if let windowTitle = record.windowTitle, !windowTitle.isEmpty {
            metaLines.append("Window: \(Secrets.redact(windowTitle))")
        }
        sections.append("<metadata>\n\(metaLines.joined(separator: "\n"))\n</metadata>")

        if !record.speakers.isEmpty {
            let speakerList = record.speakers.map { slot -> String in
                let status = slot.isConfirmed ? "confirmed: \(slot.resolvedName)" : "unassigned (\(slot.label))"
                return "- \(slot.rawID): \(status)"
            }.joined(separator: "\n")
            sections.append("<speakers>\n\(speakerList)\n</speakers>")
        }

        if !knownPeople.isEmpty {
            let peopleList = knownPeople.prefix(40).map { p -> String in
                let role = p.role.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                return "- \(p.name)\(role)"
            }.joined(separator: "\n")
            sections.append("<known_people>\n\(peopleList)\n</known_people>")
        }

        if let ocrContext, !ocrContext.isEmpty {
            sections.append("<screen_context>\n\(ocrContext)\n</screen_context>")
        }

        let transcriptLines = record.segments.map { seg -> String in
            let ts = MeetingRecord.formatTimestamp(seg.start)
            let name = record.displayName(for: seg.speakerID)
            return "[\(ts)] \(name) (\(seg.speakerID)): \(seg.text)"
        }.joined(separator: "\n")
        sections.append("<transcript>\n\(transcriptLines)\n</transcript>")

        if let customPrompt, !customPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("<extra_focus>\n\(customPrompt.trimmingCharacters(in: .whitespacesAndNewlines))\n</extra_focus>")
        }

        return try JSONEncoder().encode(Request(
            model: model,
            messages: [
                .init(role: "system", content: systemInstructions),
                .init(role: "user", content: sections.joined(separator: "\n\n")),
            ],
            providerOptions: .init(gateway: Routing(zeroRetention: zeroRetention, sort: "tps"))
        ))
    }

    public static func decode(_ data: Data, customPrompt: String? = nil) -> Result<MeetingAnalysis, LabelError> {
        guard let content = (try? JSONDecoder().decode(Response.self, from: data))?.choices.first?.message.content else {
            return .failure(LabelError(message: "Unexpected reply: \(String(decoding: data.prefix(200), as: UTF8.self))"))
        }
        let cleaned = extractJSONObject(from: content)
        guard let jsonData = cleaned.data(using: .utf8),
              let raw = try? JSONDecoder().decode(RawAnalysis.self, from: jsonData)
        else {
            return .failure(LabelError(message: "Could not parse meeting analysis JSON: \(String(content.prefix(200)))"))
        }

        let analysis = MeetingAnalysis(
            title: raw.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            tldr: raw.tldr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            decisions: (raw.decisions ?? []).map { .init(text: $0.text, timestampSeconds: $0.timestampSeconds) },
            actionItems: (raw.actionItems ?? []).map {
                .init(
                    ownerSpeakerID: $0.ownerSpeakerID,
                    ownerName: $0.ownerName,
                    task: $0.task,
                    due: $0.due,
                    timestampSeconds: $0.timestampSeconds
                )
            },
            topics: (raw.topics ?? []).map { .init(title: $0.title, summary: $0.summary, timestampSeconds: $0.timestampSeconds) },
            openQuestions: raw.openQuestions ?? [],
            speakerGuesses: (raw.speakerGuesses ?? []).map {
                .init(
                    speakerID: $0.speakerID,
                    suggestedName: $0.suggestedName,
                    confidence: $0.confidence ?? 0.6,
                    reason: $0.reason ?? ""
                )
            },
            customPrompt: customPrompt
        )
        return .success(analysis)
    }

    private static func extractJSONObject(from raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}") {
            return String(text[first...last])
        }
        return text
    }
}
