import Foundation
import JournalCore

/// End-to-end, resumable meeting transcription, speaker clustering, voice recognition, and note generation pipeline.
struct MeetingPipeline: Sendable {
    let meetingStore: MeetingStore
    let journalStore: JournalStore
    let gateway: SpeechGateway

    /// Processes a meeting's `audio.m4a` (or external audio path) through all stages and persists `meeting.json`, `transcript.md`, and `notes.md`.
    func process(
        meetingID: String,
        dictationWords: [String] = [],
        forceMono: Bool = false,
        reprocess: Bool = false,
        onProgress: (@Sendable (MeetingRecord) -> Void)? = nil
    ) async -> Result<MeetingRecord, LabelError> {
        guard var record = meetingStore.loadMeeting(id: meetingID) else {
            return .failure(LabelError(message: "Meeting \(meetingID) not found."))
        }
        let original = record
        if reprocess {
            record.segments = []
            record.speakers = []
            record.analysis = nil
            record.ocrSummary = nil
        } else if record.hasIdentifiedSpeakers {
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
            if !reprocess { try? meetingStore.saveMeeting(updated) }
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

        let audio: MeetingAudio
        do {
            audio = try await MeetingAudio.open(audioURL)
        } catch {
            return fail(stage: "decode", message: (error as? LabelError)?.message ?? error.localizedDescription)
        }
        record.durationSeconds = Double(audio.sampleCount) / Double(MeetingAudio.rate)
        let useDualTrack = audio.isStereo && record.isStereoDualTrack && !forceMono
        let remoteTrack = audio.track(useDualTrack ? .right : .monoMix)
        record.status = .transcribing
        persist(record)

        let remote: ChunkedTranscript
        var micSegments: [TranscriptSegment] = []
        do {
            remote = try await transcribe(remoteTrack, as: .remote, meetingID: meetingID, words: biasWords, language: record.language, useCheckpoints: !reprocess)
        } catch {
            return fail(stage: "transcribe", message: (error as? LabelError)?.message ?? error.localizedDescription)
        }
        if useDualTrack {
            do {
                micSegments = try await transcribe(audio.track(.left), as: .mic, meetingID: meetingID, words: biasWords, language: record.language, useCheckpoints: !reprocess).segments
            } catch {
                return fail(stage: "transcribe_mic", message: (error as? LabelError)?.message ?? error.localizedDescription)
            }
        }

        // Stage 2: Global CoreML voice clustering + People matching + Gray-Zone Pairwise MAI Gate.
        record.status = .matchingSpeakers
        persist(record)

        let embeddings = await SpeakerEmbedder().embedSegments(
            remote.segments, chunkIndices: remote.chunkIndices, track: remoteTrack
        )
        let clustered = MeetingDiarization.cluster(segments: remote.segments, embeddings: embeddings)
        let mergedSegments = useDualTrack
            ? MeetingDiarization.mergeDualTracks(micSegments: micSegments, remoteSegments: clustered.segments)
            : clustered.segments

        if reprocess && mergedSegments.isEmpty {
            return fail(stage: "transcribe", message: "No speech found in the recording.")
        }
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
                            remoteTrack: remoteTrack,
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

        func saveRecognition() -> Result<PeopleDirectory, LabelError> {
            meetingStore.updatePeople { current in
                var directory = current
                if reprocess {
                    for slot in original.speakers {
                        directory = directory.attributing(
                            speakerID: slot.rawID, meetingID: meetingID, embedding: nil, at: original.startedAt,
                            to: nil, insteadOf: slot.personID
                        )
                    }
                }
                return recognized.reduce(directory) { people, match in
                    people.attributing(
                        speakerID: match.speakerID, meetingID: meetingID, embedding: match.centroid,
                        at: original.startedAt, to: match.personID, insteadOf: nil
                    )
                }
            }
        }
        let updatedDirectory = reprocess ? directory : ((try? saveRecognition().get()) ?? directory)

        record.speakers = slots
        record.segments = mergedSegments

        // Pull compact redacted OCR context from Screen Journal frames overlapping the meeting.
        let endTime = record.endedAt ?? record.startedAt.addingTimeInterval(record.durationSeconds)
        let ocrContext = loadOCRContext(from: record.startedAt, to: endTime)
        record.ocrSummary = ocrContext.isEmpty ? nil : ocrContext

        // Stage 3: write model structured breakdown (TL;DR, Decisions, Action Items, Topics, Speaker Guesses).
        record.status = .analyzing
        persist(record)
        if !reprocess { meetingStore.clearChunks(meetingID: meetingID) }

        switch await gateway.analyzeMeeting(
            record: record,
            knownPeople: updatedDirectory.people,
            ocrContext: record.ocrSummary
        ) {
        case .success(let analysis):
            record = record.applying(analysis: analysis, directory: updatedDirectory)
            record.status = .ready
            if reprocess {
                guard meetingStore.loadMeeting(id: meetingID) == original else {
                    return .failure(LabelError(message: "Meeting changed during reprocessing. Try again."))
                }
                do {
                    try meetingStore.saveMeeting(record)
                    _ = try saveRecognition().get()
                } catch {
                    try? meetingStore.saveMeeting(original)
                    return .failure((error as? LabelError) ?? LabelError(message: error.localizedDescription))
                }
                meetingStore.clearChunks(meetingID: meetingID)
            } else {
                persist(record)
            }
            refreshDaySummary(for: record)
            return .success(record)
        case .failure(let error):
            return fail(stage: "analyze", message: error.message)
        }
    }

    /// Re-runs only the write model analysis with current speaker names.
    func reanalyze(
        meetingID: String,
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
            ocrContext: record.ocrSummary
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

    private func transcribe(
        _ audio: MeetingAudio.Track, as track: TranscriptChunkKey.Track, meetingID: String,
        words: [String], language: DictationLanguage, useCheckpoints: Bool
    ) async throws -> ChunkedTranscript {
        let chunks = try MeetingDiarization.chunkRanges(sampleCount: audio.count, sampleRate: audio.sampleRate, targetSeconds: 3600, read: audio.read)
        var segments: [TranscriptSegment] = []
        var indices: [Int] = []
        for (index, range) in chunks.enumerated() {
            let key = TranscriptChunkKey(track: track, startSample: range.startSample, endSample: range.endSample, language: language)
            let result: [TranscriptSegment]
            if useCheckpoints, let saved = meetingStore.loadChunk(key, meetingID: meetingID) {
                result = saved
            } else {
                guard let data = try audio.encodedChunk(range.startSample..<range.endSample) else { continue }
                result = try await gateway.transcribeDiarized(
                    data, words: words, language: language, diarize: track == .remote,
                    chunkOffset: range.startSeconds, chunkDuration: range.durationSeconds
                ).get()
                if useCheckpoints { meetingStore.saveChunk(result, key: key, meetingID: meetingID) }
            }
            for segment in result {
                var labeled = segment
                labeled.speakerID = "c\(index)_\(segment.speakerID)"
                segments.append(labeled)
                indices.append(index)
            }
        }
        return ChunkedTranscript(segments: segments, chunkIndices: indices)
    }

    /// Gray-Zone Pairwise MAI Gate: verifies borderline (`0.52 <= cos < 0.80`) matches using up to 2 voice clips.
    private func verifyGrayZonePair(
        speakerID: String,
        person: Person,
        segments: [TranscriptSegment],
        embeddings: [MeetingDiarization.TimedEmbedding],
        centroid: [Float]?,
        remoteTrack: MeetingAudio.Track,
        language: DictationLanguage
    ) async -> Bool {
        let sampleRate = remoteTrack.sampleRate
        guard let clipFilename = person.clipFilename, let centroid,
              let reference = try? await MeetingAudio.open(meetingStore.clipURL(filename: clipFilename)),
              let refSlice = try? reference.track(.monoMix).read(seconds: 0...7),
              refSlice.count > sampleRate else { return false }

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
            guard let clip = try? remoteTrack.read(seconds: probe.start...probe.end), clip.count > sampleRate,
                  let built = try? MeetingAudioCodec.buildPairwiseProbeM4A(
                clipA: refSlice[...],
                clipB: clip[...],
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
                chunkDuration: Double(refSlice.count + clip.count) / Double(sampleRate) + 1.5,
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
            if let dayFrames = try? journalStore.frames(day: day) {
                frames.append(contentsOf: dayFrames)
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
