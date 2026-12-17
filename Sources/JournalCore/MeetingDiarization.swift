import Foundation

/// Pure chunking, hallucination trimming, speaker alignment, and dual-track merging.
public enum MeetingDiarization {
    public struct ChunkRange: Equatable, Sendable {
        public let startSample: Int
        public let endSample: Int
        public let sampleRate: Int

        public var startSeconds: Double { Double(startSample) / Double(sampleRate) }
        public var endSeconds: Double { Double(endSample) / Double(sampleRate) }
        public var durationSeconds: Double { Double(endSample - startSample) / Double(sampleRate) }

        public init(startSample: Int, endSample: Int, sampleRate: Int) {
            self.startSample = startSample
            self.endSample = endSample
            self.sampleRate = sampleRate
        }
    }

    public struct TimedEmbedding: Equatable, Sendable {
        public let segmentIndex: Int
        public let chunkIndex: Int
        public let localSpeakerID: String
        public let start: Double
        public let end: Double
        public let vector: [Float]

        public var duration: Double { max(0, end - start) }

        public init(
            segmentIndex: Int,
            chunkIndex: Int = 0,
            localSpeakerID: String,
            start: Double,
            end: Double,
            vector: [Float]
        ) {
            self.segmentIndex = segmentIndex
            self.chunkIndex = chunkIndex
            self.localSpeakerID = localSpeakerID
            self.start = start
            self.end = end
            self.vector = VoiceMath.l2Normalize(vector)
        }
    }

    public struct PreviewRange: Equatable, Sendable {
        public let start: Double
        public let end: Double

        public init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
    }

    public struct ClusterResult: Equatable, Sendable {
        public let segments: [TranscriptSegment]
        public let speakerOrder: [String]
        public let centroids: [String: [Float]]
        public let previewRanges: [String: PreviewRange]
        public let speakingSeconds: [String: Double]
    }

    /// Splits a PCM buffer into ~10-minute chunks cut at quietest pauses inside the last `searchBackSeconds`.
    public static func chunkRanges(
        samples: [Float],
        sampleRate: Int,
        targetSeconds: Double = 600,
        searchBackSeconds: Double = 30
    ) -> [ChunkRange] {
        chunkRanges(sampleCount: samples.count, sampleRate: sampleRate, targetSeconds: targetSeconds,
                    searchBackSeconds: searchBackSeconds) { Array(samples[$0]) }
    }

    public static func chunkRanges(
        sampleCount: Int, sampleRate: Int, targetSeconds: Double = 600, searchBackSeconds: Double = 30,
        read: (Range<Int>) throws -> [Float]
    ) rethrows -> [ChunkRange] {
        guard sampleCount > 0, sampleRate > 0 else { return [] }
        let targetCount = max(sampleRate, Int(targetSeconds * Double(sampleRate)))
        let searchCount = max(0, Int(searchBackSeconds * Double(sampleRate)))
        let window = max(1, sampleRate / 5) // 200ms energy window
        let step = max(1, window / 2)

        var ranges: [ChunkRange] = []
        var start = 0
        while sampleCount - start > targetCount {
            let nominalEnd = start + targetCount
            let earliest = max(start + window, nominalEnd - searchCount)
            var bestCut = nominalEnd
            var bestEnergy = Float.infinity
            if earliest + window <= nominalEnd {
                let samples = try read(earliest..<nominalEnd)
                var cursor = 0
                while cursor + window <= samples.count {
                    var energy: Float = 0
                    for i in cursor..<(cursor + window) {
                        energy += abs(samples[i])
                    }
                    if energy <= bestEnergy {
                        bestEnergy = energy
                        bestCut = earliest + cursor + window / 2
                    }
                    cursor += step
                }
            }
            ranges.append(ChunkRange(startSample: start, endSample: bestCut, sampleRate: sampleRate))
            start = bestCut
        }
        if start < sampleCount {
            ranges.append(ChunkRange(startSample: start, endSample: sampleCount, sampleRate: sampleRate))
        }
        return ranges
    }

    /// Drops MAI tail hallucinations (`start >= chunkDuration - 0.1`), clamps `end`, and collapses 3x+ exact loops.
    public static func trimHallucinations(_ segments: [TranscriptSegment], chunkDuration: Double) -> [TranscriptSegment] {
        var cleaned: [TranscriptSegment] = []
        var repeatText = ""
        var repeatCount = 0

        for seg in segments {
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard seg.start < chunkDuration - 0.1 else { continue }
            let clampedStart = max(0, seg.start)
            let clampedEnd = min(max(clampedStart, seg.end), chunkDuration)

            let normalized = text.lowercased()
            if normalized == repeatText {
                repeatCount += 1
            } else {
                repeatText = normalized
                repeatCount = 1
            }
            if repeatCount >= 3 {
                continue
            }

            cleaned.append(TranscriptSegment(start: clampedStart, end: clampedEnd, speakerID: seg.speakerID, text: text))
        }
        return cleaned
    }

    private static let matchSimilarity: Float = 0.52
    public static let minimumVoiceSeconds = 1.5

    /// Preserve MAI turns within each request and align recurring voices across requests.
    public static func cluster(segments: [TranscriptSegment], embeddings: [TimedEmbedding]) -> ClusterResult {
        guard !segments.isEmpty else {
            return ClusterResult(segments: [], speakerOrder: [], centroids: [:], previewRanges: [:], speakingSeconds: [:])
        }
        let samples = embeddings.filter { $0.duration >= minimumVoiceSeconds }
        guard !samples.isEmpty else { return fallbackWithoutEmbeddings(segments: segments) }

        struct Voice {
            var members: [Int]
            var centroid: [Float]
            var chunks: Set<Int>
        }
        func centroid(_ members: [Int]) -> [Float] {
            VoiceMath.weightedMean(members.map { (samples[$0].vector, Float(min(10, samples[$0].duration))) })
        }
        let chunks = Dictionary(grouping: samples.indices) { samples[$0].chunkIndex }
        var voices: [Voice] = []
        for chunk in chunks.keys.sorted() {
            let labels = Dictionary(grouping: chunks[chunk] ?? []) { samples[$0].localSpeakerID }
            let groups = labels.values.sorted { $0[0] < $1[0] }
            let centers = groups.map(centroid)
            var matches: [(group: Int, voice: Int, score: Float)] = []
            for group in groups.indices {
                for voice in voices.indices {
                    let score = VoiceMath.cosineSimilarity(centers[group], voices[voice].centroid)
                    if score >= matchSimilarity { matches.append((group, voice, score)) }
                }
            }
            var linked = Set<Int>()
            for match in matches.sorted(by: { $0.score > $1.score }) {
                guard !linked.contains(match.group), !voices[match.voice].chunks.contains(chunk) else { continue }
                voices[match.voice].members += groups[match.group]
                voices[match.voice].chunks.insert(chunk)
                voices[match.voice].centroid = centroid(voices[match.voice].members)
                linked.insert(match.group)
            }
            for group in groups.indices where !linked.contains(group) {
                let members = groups[group]
                if members.count == 1, samples[members[0]].duration < 4,
                   let similar = voices.indices.max(by: {
                       VoiceMath.cosineSimilarity(voices[$0].centroid, centers[group]) <
                       VoiceMath.cosineSimilarity(voices[$1].centroid, centers[group])
                   }), VoiceMath.cosineSimilarity(voices[similar].centroid, centers[group]) >= matchSimilarity {
                    voices[similar].members += members
                } else {
                    voices.append(Voice(members: members, centroid: centers[group], chunks: [chunk]))
                }
            }
        }

        var assignments: [Int: String] = [:]
        var order: [String] = []
        var centroids: [String: [Float]] = [:]
        var previews: [String: PreviewRange] = [:]
        for (index, voice) in voices.enumerated() {
            let id = "speaker_\(index + 1)"
            order.append(id)
            centroids[id] = voice.centroid
            for member in voice.members { assignments[samples[member].segmentIndex] = id }
            previews[id] = choosePreviewRange(memberIndices: voice.members, embeddings: samples, centroid: voice.centroid)
        }
        return assignedResult(segments, assignments, order, centroids, previews)
    }

    /// Selects up to `count` clean, centroid-aligned audio windows (e.g. 7s each) for voice clips or pairwise checks.
    public static func selectBestClips(
        for speakerID: String,
        segments: [TranscriptSegment],
        embeddings: [TimedEmbedding],
        centroid: [Float],
        count: Int = 2,
        clipSeconds: Double = 7.0
    ) -> [PreviewRange] {
        let candidates: [(start: Double, end: Double, score: Float)] = embeddings.compactMap { emb in
            guard emb.segmentIndex < segments.count,
                  segments[emb.segmentIndex].speakerID == speakerID,
                  emb.duration >= minimumVoiceSeconds
            else { return nil }
            let sim = VoiceMath.cosineSimilarity(emb.vector, centroid)
            let lengthBonus = min(Float(emb.duration) / Float(clipSeconds), 1.0) * 0.15
            return (emb.start, emb.end, sim + lengthBonus)
        }.sorted { $0.score > $1.score }

        var chosen: [PreviewRange] = []
        for candidate in candidates {
            guard chosen.count < count else { break }
            let span = min(clipSeconds, candidate.end - candidate.start)
            let range = PreviewRange(start: candidate.start, end: candidate.start + span)
            let overlaps = chosen.contains { $0.start < range.end && range.start < $0.end }
            if !overlaps {
                chosen.append(range)
            }
        }
        return chosen
    }

    /// Merges mic ("me") and remote segments chronologically, dropping acoustic speaker-bleed echoes from mic.
    public static func mergeDualTracks(
        micSegments: [TranscriptSegment],
        remoteSegments: [TranscriptSegment],
        micBleedThreshold: Double = 0.65
    ) -> [TranscriptSegment] {
        let filteredMic: [TranscriptSegment] = micSegments.compactMap { mic in
            let isEcho = remoteSegments.contains { remote in
                let overlapStart = max(mic.start, remote.start)
                let overlapEnd = min(mic.end, remote.end)
                let overlap = max(0, overlapEnd - overlapStart)
                let micDur = max(0.01, mic.duration)
                guard overlap / micDur >= 0.55 else { return false }
                return tokenJaccard(mic.text, remote.text) >= micBleedThreshold
            }
            guard !isEcho else { return nil }
            return TranscriptSegment(start: mic.start, end: mic.end, speakerID: "me", text: mic.text)
        }
        return (filteredMic + remoteSegments).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    private static func choosePreviewRange(
        memberIndices: [Int],
        embeddings: [TimedEmbedding],
        centroid: [Float]
    ) -> PreviewRange? {
        guard let best = memberIndices.max(by: { lhs, rhs in
            previewScore(embeddings[lhs], centroid: centroid) < previewScore(embeddings[rhs], centroid: centroid)
        }) else { return nil }
        let emb = embeddings[best]
        let span = min(4.5, max(1.0, emb.duration))
        return PreviewRange(start: emb.start, end: min(emb.end, emb.start + span))
    }

    private static func previewScore(_ emb: TimedEmbedding, centroid: [Float]) -> Float {
        let sim = VoiceMath.cosineSimilarity(emb.vector, centroid)
        let idealDur: Float = emb.duration >= 2.5 && emb.duration <= 10.0 ? 0.25 : (emb.duration >= 1.2 ? 0.1 : 0.0)
        return sim + idealDur
    }

    private static func fallbackWithoutEmbeddings(segments: [TranscriptSegment]) -> ClusterResult {
        var mapping: [String: String] = [:]
        var order: [String] = []
        var previews: [String: PreviewRange] = [:]
        var assignments: [Int: String] = [:]
        for (i, seg) in segments.enumerated() where seg.duration >= minimumVoiceSeconds {
            if mapping[seg.speakerID] == nil {
                let id = "speaker_\(order.count + 1)"
                mapping[seg.speakerID] = id
                order.append(id)
                previews[id] = PreviewRange(start: seg.start, end: min(seg.end, seg.start + 4.5))
            }
            assignments[i] = mapping[seg.speakerID]
        }
        if order.isEmpty { order.append("speaker_1") }
        return assignedResult(segments, assignments, order, [:], previews)
    }

    private static func assignedResult(
        _ segments: [TranscriptSegment], _ assignments: [Int: String], _ order: [String],
        _ centroids: [String: [Float]], _ previews: [String: PreviewRange]
    ) -> ClusterResult {
        let anchors = segments.indices.filter { assignments[$0] != nil && segments[$0].duration >= minimumVoiceSeconds }
        let byLabel = Dictionary(grouping: anchors) { segments[$0].speakerID }
        var relabeled = segments
        var speaking: [String: Double] = [:]
        for (i, seg) in segments.enumerated() {
            func gap(_ index: Int) -> Double {
                let other = segments[index]
                return max(0, other.start - seg.end, seg.start - other.end)
            }
            let id: String
            if let assigned = assignments[i] {
                id = assigned
            } else {
                let candidates = byLabel[seg.speakerID] ?? anchors
                let closest = candidates.min { gap($0) < gap($1) }
                id = closest.flatMap { assignments[$0] } ?? order[0]
            }
            relabeled[i].speakerID = id
            speaking[id, default: 0] += seg.duration
        }
        return ClusterResult(segments: relabeled, speakerOrder: order, centroids: centroids,
                             previewRanges: previews, speakingSeconds: speaking)
    }

    private static func tokenJaccard(_ a: String, _ b: String) -> Double {
        let setA = normalizedTokens(a)
        let setB = normalizedTokens(b)
        guard !setA.isEmpty, !setB.isEmpty else { return 0 }
        let inter = setA.intersection(setB).count
        let union = setA.union(setB).count
        return Double(inter) / Double(max(1, union))
    }

    private static func normalizedTokens(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return Set(folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 })
    }
}
