import Foundation
import JournalCore

/// End-to-end, resumable meeting transcription, speaker clustering, voice recognition, and note generation pipeline.
struct MeetingPipeline: Sendable {
    let meetingStore: MeetingStore
    let journalStore: JournalStore
    let gateway: SpeechGateway
    let embedder: SpeakerEmbedder

    init(
        meetingStore: MeetingStore,
        journalStore: JournalStore,
        gateway: SpeechGateway,
        embedder: SpeakerEmbedder = .shared
    ) {
        self.meetingStore = meetingStore
        self.journalStore = journalStore
        self.gateway = gateway
        self.embedder = embedder
    }

    /// Processes a meeting's `audio.m4a` (or external audio path) through all stages and persists `meeting.json`, `transcript.md`, and `notes.md`.
    func process(
        meetingID: String,
        dictationWords: [String] = [],
        forceMono: Bool = false,
        onProgress: (@Sendable (MeetingRecord) -> Void)? = nil
    ) async -> Result<MeetingRecord, LabelError> {
        guard var record = meetingStore.loadMeeting(id: meetingID) else {
            return .failure(LabelError(message: "Meeting \(meetingID) not found."))
        }
        if record.hasIdentifiedSpeakers {
            return await reanalyze(meetingID: meetingID, onProgress: onProgress)
        }
        guard let audioFilename = record.audioFilename else {
            return .failure(LabelError(message: "Meeting has no audio file to process."))
        }
        let audioURL = meetingStore.audioURL(for: meetingID, filename: audioFilename)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return .failure(LabelError(message: "Audio file missing at \(audioURL.path)."))
        }

        func persist(_ updated: MeetingRecord) {
            try? meetingStore.saveMeeting(updated)
            onProgress?(updated)
        }

        func fail(stage: String, message: String) -> Result<MeetingRecord, LabelError> {
            record.status = .failed(stage: stage, message: message)
            persist(record)
            return .failure(LabelError(message: message))
        }

        let biasWords = MeetingContextBias.words(
            people: meetingStore.loadPeople().people,
            dictationWords: dictationWords,
            windowTitle: record.windowTitle
        )

        // Stage 1: Decode audio & transcribe in parallel 10-minute chunks, each checkpointed as it lands.
        let decoded: MeetingAudioCodec.DecodedAudio
        do {
            decoded = try await MeetingAudioCodec.readAudio(at: audioURL)
        } catch {
            return fail(stage: "decode", message: error.localizedDescription)
        }
        record.durationSeconds = decoded.durationSeconds
        let useDualTrack = decoded.isStereo && record.isStereoDualTrack && !forceMono
        let remoteTrack = useDualTrack ? decoded.right : decoded.channel(.monoMix)
        let micTrack = useDualTrack ? decoded.left : []

        var remoteSegments: [TranscriptSegment] = []
        var remoteChunkIndices: [Int] = []
        var micSegments: [TranscriptSegment] = []

        record.status = .transcribing
        persist(record)

        if !MeetingAudioCodec.isSilent(remoteTrack) {
            switch await transcribeTrackInParallel(
                meetingID: meetingID,
                track: .remote,
                samples: remoteTrack,
                sampleRate: decoded.sampleRate,
                words: biasWords,
                language: record.language,
                diarize: true
            ) {
            case .success(let result):
                remoteSegments = result.segments
                remoteChunkIndices = result.chunkIndices
            case .failure(let error):
                return fail(stage: "transcribe", message: error.message)
            }
        }

        if useDualTrack && !MeetingAudioCodec.isSilent(micTrack) {
            switch await transcribeTrackInParallel(
                meetingID: meetingID,
                track: .mic,
                samples: micTrack,
                sampleRate: decoded.sampleRate,
                words: biasWords,
                language: record.language,
                diarize: false
            ) {
            case .success(let result):
                micSegments = result.segments
            case .failure(let error):
                return fail(stage: "transcribe_mic", message: error.message)
            }
        }

        // Stage 2: Global CoreML voice clustering + People matching + Gray-Zone Pairwise Voxtral Gate.
        record.status = .matchingSpeakers
        persist(record)

        let embeddings = await embedder.embedSegments(
            remoteSegments,
            chunkIndices: remoteChunkIndices,
            samples: remoteTrack,
            sampleRate: decoded.sampleRate
        )
        let clustered = MeetingDiarization.cluster(segments: remoteSegments, embeddings: embeddings)
        let mergedSegments = useDualTrack
            ? MeetingDiarization.mergeDualTracks(micSegments: micSegments, remoteSegments: clustered.segments)
            : clustered.segments

        let directory = meetingStore.loadPeople()
        var recognized: [(speakerID: String, personID: UUID, centroid: [Float]?)] = []
        var slots: [SpeakerSlot] = []
        if useDualTrack && mergedSegments.contains(where: { $0.speakerID == "me" }) {
            let meDur = mergedSegments.filter { $0.speakerID == "me" }.reduce(0.0) { $0 + $1.duration }
            let mePerson = directory.me
            slots.append(SpeakerSlot(
                rawID: "me",
                label: "You",
                isMe: true,
                personID: mePerson?.id,
                displayName: mePerson?.name ?? "You",
                speakingSeconds: meDur
            ))
        }

        let speakerVectors: [(id: String, embedding: [Float])] = clustered.speakerOrder.compactMap { id in
            guard let vec = clustered.centroids[id], !vec.isEmpty else { return nil }
            return (id, vec)
        }
        let matchDecisions = PeopleMatcher.match(speakers: speakerVectors, against: directory.people)

        for (idx, speakerID) in clustered.speakerOrder.enumerated() {
            let label = "Person \(idx + 1)"
            let centroid = clustered.centroids[speakerID]
            let preview = clustered.previewRanges[speakerID]
            let speaking = clustered.speakingSeconds[speakerID] ?? 0
            let voiceClip = centroid.flatMap {
                MeetingDiarization.selectBestClips(
                    for: speakerID,
                    segments: clustered.segments,
                    embeddings: embeddings,
                    centroid: $0,
                    count: 1,
                    clipSeconds: 10
                ).first
            }
            var slot = SpeakerSlot(
                rawID: speakerID,
                label: label,
                isMe: false,
                embedding: centroid,
                speakingSeconds: speaking,
                previewStart: preview?.start,
                previewEnd: preview?.end,
                voiceClipStart: voiceClip?.start,
                voiceClipEnd: voiceClip?.end
            )

            if let decision = matchDecisions[speakerID] {
                switch decision {
                case .autoMatch(let personID, let score, _):
                    if let person = directory.person(id: personID) {
                        slot.personID = person.id
                        slot.displayName = person.name
                        slot.suggestionConfidence = Double(score)
                        slot.suggestionSource = .voiceAuto
                        recognized.append((speakerID, person.id, centroid))
                    }
                case .grayZone(let personID, let score, _):
                    if let person = directory.person(id: personID) {
                        let verified = await verifyGrayZonePair(
                            speakerID: speakerID,
                            person: person,
                            segments: clustered.segments,
                            embeddings: embeddings,
                            centroid: centroid,
                            remoteSamples: remoteTrack,
                            sampleRate: decoded.sampleRate,
                            language: record.language
                        )
                        if verified {
                            slot.personID = person.id
                            slot.displayName = person.name
                            slot.suggestionConfidence = Double(score)
                            slot.suggestionSource = .voiceVerified
                            recognized.append((speakerID, person.id, centroid))
                        }
                    }
                case .unknown:
                    break
                }
            }
            slots.append(slot)
        }

        let heardAt = record.startedAt
        let recognition = meetingStore.updatePeople { current in
            recognized.reduce(current) { people, match in
                people.attributing(
                    speakerID: match.speakerID,
                    meetingID: meetingID,
                    embedding: match.centroid,
                    at: heardAt,
                    to: match.personID,
                    insteadOf: nil
                )
            }
        }
        let updatedDirectory = (try? recognition.get()) ?? directory

        record.speakers = slots
        record.segments = mergedSegments

        // Pull compact redacted OCR context from Screen Journal frames overlapping the meeting.
        let endTime = record.endedAt ?? record.startedAt.addingTimeInterval(record.durationSeconds)
        let ocrContext = loadOCRContext(from: record.startedAt, to: endTime)
        record.ocrSummary = ocrContext.isEmpty ? nil : ocrContext

        // Stage 3: DeepSeek structured breakdown (TL;DR, Decisions, Action Items, Topics, Speaker Guesses).
        record.status = .analyzing
        persist(record)
        meetingStore.clearChunks(meetingID: meetingID)

        switch await gateway.analyzeMeeting(
            record: record,
            knownPeople: updatedDirectory.people,
            ocrContext: record.ocrSummary,
            customPrompt: nil
        ) {
        case .success(let analysis):
            record = record.applying(analysis: analysis, directory: updatedDirectory)
            record.status = .ready
            persist(record)
            refreshDaySummary(for: record)
            return .success(record)
        case .failure(let error):
            return fail(stage: "analyze", message: error.message)
        }
    }

    /// Re-runs only DeepSeek analysis with current speaker names and an optional custom focus prompt.
    func reanalyze(
        meetingID: String,
        customPrompt: String? = nil,
        onProgress: (@Sendable (MeetingRecord) -> Void)? = nil
    ) async -> Result<MeetingRecord, LabelError> {
        guard var record = meetingStore.loadMeeting(id: meetingID) else {
            return .failure(LabelError(message: "Meeting \(meetingID) not found."))
        }
        guard !record.segments.isEmpty else {
            return .failure(LabelError(message: "Meeting has no transcript to analyze yet."))
        }
        let directory = meetingStore.loadPeople()
        record.status = .analyzing
        try? meetingStore.saveMeeting(record)
        onProgress?(record)

        switch await gateway.analyzeMeeting(
            record: record,
            knownPeople: directory.people,
            ocrContext: record.ocrSummary,
            customPrompt: customPrompt
        ) {
        case .success(let analysis):
            record = record.applying(analysis: analysis, directory: directory)
            record.status = .ready
            try? meetingStore.saveMeeting(record)
            onProgress?(record)
            refreshDaySummary(for: record)
            return .success(record)
        case .failure(let error):
            record.status = .failed(stage: "analyze", message: error.message)
            try? meetingStore.saveMeeting(record)
            onProgress?(record)
            return .failure(error)
        }
    }

    // MARK: Private helpers

    private struct ChunkedTranscript: Sendable {
        let segments: [TranscriptSegment]
        let chunkIndices: [Int]
    }

    private func transcribeTrackInParallel(
        meetingID: String,
        track: TranscriptChunkKey.Track,
        samples: [Float],
        sampleRate: Int,
        words: [String],
        language: DictationLanguage,
        diarize: Bool
    ) async -> Result<ChunkedTranscript, LabelError> {
        let chunks = MeetingDiarization.chunkRanges(samples: samples, sampleRate: sampleRate, targetSeconds: 600, searchBackSeconds: 30)
        guard !chunks.isEmpty else { return .success(ChunkedTranscript(segments: [], chunkIndices: [])) }

        let maxConcurrent = 3
        var resultsByChunk: [Int: [TranscriptSegment]] = [:]
        var firstFailure: LabelError?

        return await withTaskGroup(of: (Int, Result<[TranscriptSegment], LabelError>).self) { group in
            var nextIndex = 0
            func enqueue() {
                guard nextIndex < chunks.count else { return }
                let idx = nextIndex
                nextIndex += 1
                let range = chunks[idx]
                let slice = samples[range.startSample..<range.endSample]
                let key = TranscriptChunkKey(track: track, startSample: range.startSample, endSample: range.endSample, language: language)
                group.addTask {
                    if let checkpoint = meetingStore.loadChunk(key, meetingID: meetingID) {
                        return (idx, .success(checkpoint))
                    }
                    do {
                        let m4a = try await MeetingAudioCodec.encodeM4A(samples: slice, sampleRate: sampleRate, bitRate: 32_000)
                        let result = await gateway.transcribeDiarized(
                            m4a,
                            mediaType: "audio/mp4",
                            words: words,
                            language: language,
                            diarize: diarize,
                            chunkOffset: range.startSeconds,
                            chunkDuration: range.durationSeconds
                        )
                        if case .success(let segments) = result {
                            meetingStore.saveChunk(segments, key: key, meetingID: meetingID)
                        }
                        return (idx, result)
                    } catch {
                        return (idx, .failure(LabelError(message: error.localizedDescription)))
                    }
                }
            }

            for _ in 0..<min(maxConcurrent, chunks.count) { enqueue() }
            for await (idx, outcome) in group {
                switch outcome {
                case .success(let segs):
                    // Namespace local speaker IDs per chunk so clustering unifies them cleanly.
                    resultsByChunk[idx] = segs.map { seg in
                        TranscriptSegment(start: seg.start, end: seg.end, speakerID: "c\(idx)_\(seg.speakerID)", text: seg.text)
                    }
                case .failure(let error):
                    firstFailure = firstFailure ?? error
                }
                if firstFailure == nil { enqueue() }
            }
            if let firstFailure { return .failure(firstFailure) }

            var mergedSegments: [TranscriptSegment] = []
            var mergedChunkIndices: [Int] = []
            for idx in 0..<chunks.count {
                let segs = resultsByChunk[idx] ?? []
                mergedSegments.append(contentsOf: segs)
                mergedChunkIndices.append(contentsOf: Array(repeating: idx, count: segs.count))
            }
            return .success(ChunkedTranscript(segments: mergedSegments, chunkIndices: mergedChunkIndices))
        }
    }

    /// Gray-Zone Pairwise Voxtral Gate: verifies borderline (`0.52 <= cos < 0.80`) matches using up to 2 voice clips.
    private func verifyGrayZonePair(
        speakerID: String,
        person: Person,
        segments: [TranscriptSegment],
        embeddings: [MeetingDiarization.TimedEmbedding],
        centroid: [Float]?,
        remoteSamples: [Float],
        sampleRate: Int,
        language: DictationLanguage
    ) async -> Bool {
        guard let clipFilename = person.clipFilename,
              let centroid,
              let refDecoded = try? await MeetingAudioCodec.readAudio(at: meetingStore.clipURL(filename: clipFilename), targetSampleRate: sampleRate)
        else { return false }

        let refSamples = refDecoded.channel(.monoMix)
        let refEnd = min(refSamples.count, 7 * sampleRate)
        guard refEnd > sampleRate else { return false }
        let refSlice = refSamples[0..<refEnd]

        let probes = MeetingDiarization.selectBestClips(
            for: speakerID,
            segments: segments,
            embeddings: embeddings,
            centroid: centroid,
            count: 2,
            clipSeconds: 7.0
        )
        guard !probes.isEmpty else { return false }

        // Require all available probes (up to 2) to agree — rejects borderline strangers cleanly.
        for probe in probes {
            let a = max(0, Int(probe.start * Double(sampleRate)))
            let b = min(remoteSamples.count, Int(probe.end * Double(sampleRate)))
            guard b - a > sampleRate else { return false }
            guard let built = try? await MeetingAudioCodec.buildPairwiseProbeM4A(
                clipA: refSlice,
                clipB: remoteSamples[a..<b],
                silenceSeconds: 1.5,
                sampleRate: sampleRate
            ) else { return false }

            switch await gateway.transcribeDiarized(
                built.data,
                mediaType: "audio/mp4",
                words: [],
                language: language,
                diarize: true,
                chunkOffset: 0,
                chunkDuration: Double(refSlice.count + (b - a)) / Double(sampleRate) + 1.5,
                timeout: 60
            ) {
            case .success(let segs):
                if !PairwiseVoiceGate.isSameSpeaker(segments: segs, boundarySeconds: built.boundarySeconds) {
                    return false
                }
            case .failure:
                return false
            }
        }
        return true
    }

    private func loadOCRContext(from start: Date, to end: Date) -> String {
        let dayStart = journalStore.day(of: start)
        let dayEnd = journalStore.day(of: end)
        let days = dayStart == dayEnd ? [dayStart] : [dayStart, dayEnd]
        var frames: [FrameRecord] = []
        for day in days {
            if let rows = try? journalStore.rows(day: day) {
                frames.append(contentsOf: rows.frames)
            }
        }
        return MeetingOCRContext.digest(frames: frames, from: start, to: end)
    }

    private func refreshDaySummary(for record: MeetingRecord) {
        let day = record.dayStamp(timeZone: journalStore.timeZone)
        let framesFile = journalStore.dayDir(day).appending(path: "frames.jsonl")
        guard FileManager.default.fileExists(atPath: framesFile.path) else { return }
        try? journalStore.summarize(day: day)
    }
}
