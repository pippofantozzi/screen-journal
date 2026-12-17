import Foundation
import JournalCore

/// Dictation's two hosted models behind the Vercel AI Gateway: one hears, one writes (and polishes). Both keep nothing.
struct SpeechGateway: Sendable {
    static let transcriptionURL = URL(string: "https://ai-gateway.vercel.sh/v4/ai/transcription-model")!
    static let chatURL = URL(string: "https://ai-gateway.vercel.sh/v1/chat/completions")!
    /// About 1.4 s for a short clip, steadily; told the language, or left to detect it.
    static let transcriptionModel = "mistral/voxtral-small-transcribe-3"
    /// Small and fast, zero retention on every host; routed to the cheapest one serving full weights.
    static let writeModel = "meta/muse-ember-1.1"
    static let zeroRetention = true

    private let key: String

    static func configured() -> SpeechGateway? {
        GatewayKey.current().map(SpeechGateway.init)
    }

    init(key: String) {
        self.key = key
    }

    /// Empty when nothing was said. `mediaType` is WAV for dictation, Ogg for a WhatsApp voice note.
    func transcribe(_ audio: Data, mediaType: String = "audio/wav", words: [String], language: DictationLanguage, timeout: TimeInterval = 60) async -> Result<String, LabelError> {
        let body: Data
        do {
            body = try Transcription.request(audio: audio, mediaType: mediaType, words: words, language: language, zeroRetention: Self.zeroRetention)
        } catch { return .failure(LabelError(message: error.localizedDescription)) }
        let headers = [
            "ai-gateway-protocol-version": "0.0.1",
            "ai-transcription-model-specification-version": "4",
            "ai-model-id": Self.transcriptionModel,
        ]
        return await GatewayHTTP.post(Self.transcriptionURL, key: key, headers: headers, body: body, timeout: timeout).flatMap(Transcription.text)
    }

    func rewrite(_ intent: DictationIntent, transcript: String, words: [String]) async -> Result<String, LabelError> {
        let body: Data
        do {
            body = try Rewrite.request(model: Self.writeModel, intent: intent, transcript: transcript, words: words, zeroRetention: Self.zeroRetention)
        } catch { return .failure(LabelError(message: error.localizedDescription)) }
        return await written(body)
    }

    func polish(_ selection: String, words: [String]) async -> Result<String, LabelError> {
        let body: Data
        do {
            body = try Rewrite.polishRequest(model: Self.writeModel, selection: selection, words: words, zeroRetention: Self.zeroRetention)
        } catch { return .failure(LabelError(message: error.localizedDescription)) }
        return await written(body)
    }

    /// Diarized transcription for meeting chunks and gray-zone pairwise voice checks.
    func transcribeDiarized(
        _ audio: Data,
        mediaType: String = "audio/mp4",
        words: [String] = [],
        language: DictationLanguage = .default,
        diarize: Bool = true,
        chunkOffset: Double = 0,
        chunkDuration: Double? = nil,
        timeout: TimeInterval = 180
    ) async -> Result<[TranscriptSegment], LabelError> {
        let body: Data
        do {
            body = try MeetingTranscription.request(
                audio: audio,
                mediaType: mediaType,
                words: words,
                language: language,
                diarize: diarize,
                zeroRetention: Self.zeroRetention
            )
        } catch { return .failure(LabelError(message: error.localizedDescription)) }
        let headers = [
            "ai-gateway-protocol-version": "0.0.1",
            "ai-transcription-model-specification-version": "4",
            "ai-model-id": Self.transcriptionModel,
        ]
        return await GatewayHTTP.post(Self.transcriptionURL, key: key, headers: headers, body: body, timeout: timeout)
            .flatMap { MeetingTranscription.segments(from: $0, chunkOffset: chunkOffset, chunkDuration: chunkDuration) }
    }

    /// Structured meeting breakdown (title, TL;DR, decisions, action items, topics, speaker guesses) via the write model.
    func analyzeMeeting(
        record: MeetingRecord,
        knownPeople: [Person],
        ocrContext: String?,
        customPrompt: String? = nil,
        timeout: TimeInterval = 120
    ) async -> Result<MeetingAnalysis, LabelError> {
        let body: Data
        do {
            body = try MeetingAnalysisCodec.request(
                model: Self.writeModel,
                record: record,
                knownPeople: knownPeople,
                ocrContext: ocrContext,
                customPrompt: customPrompt,
                zeroRetention: Self.zeroRetention
            )
        } catch { return .failure(LabelError(message: error.localizedDescription)) }
        return await GatewayHTTP.post(Self.chatURL, key: key, body: body, timeout: timeout)
            .flatMap { MeetingAnalysisCodec.decode($0, customPrompt: customPrompt) }
    }

    private func written(_ body: Data) async -> Result<String, LabelError> {
        await GatewayHTTP.post(Self.chatURL, key: key, body: body, timeout: 90).flatMap(Rewrite.text)
    }
}

extension LabelError {
    /// What to tell her after a failed request: the key, the connection, or `otherwise`.
    func reason(in language: Language, otherwise: String = "Couldn't transcribe. Try again.") -> String {
        if message.hasPrefix("401") || message.hasPrefix("403") { return language("The gateway refused the AI key.") }
        if message.hasPrefix("No reply.") { return language("No internet connection.") }
        return language(otherwise)
    }
}
