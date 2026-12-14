import Foundation

/// Pure chunking, hallucination trimming, global agglomerative voice clustering, and dual-track merging.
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

    /// Drops Voxtral tail hallucinations (`start >= chunkDuration - 0.1`), clamps `end`, and collapses 3x+ exact loops.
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

    /// Global average-linkage agglomerative clustering of per-segment voice embeddings across all chunks.
    public static func cluster(
        segments: [TranscriptSegment],
        embeddings: [TimedEmbedding],
        distanceThreshold: Float = 0.50,
        minClusterSeconds: Double = 10.0,
        absorbCosineThreshold: Float = 0.42
    ) -> ClusterResult {
        guard !segments.isEmpty else {
            return ClusterResult(segments: [], speakerOrder: [], centroids: [:], previewRanges: [:], speakingSeconds: [:])
        }
        guard !embeddings.isEmpty else {
            return fallbackWithoutEmbeddings(segments: segments)
        }

        // Exact Lance-Williams average-linkage clustering on cosine distance (1 - dot).
        let n = embeddings.count
        var clusterMembers: [[Int]] = (0..<n).map { [$0] }
        var active = Array(repeating: true, count: n)
        var distances = (0..<n).map { i in
            ((i + 1)..<n).map { j in
                max(0, 1 - VoiceMath.cosineSimilarity(embeddings[i].vector, embeddings[j].vector))
            }
        }
        func distance(_ i: Int, _ j: Int) -> Float {
            distances[min(i, j)][abs(i - j) - 1]
        }
        func nearestAfter(_ i: Int) -> Int? {
            var best: Int?
            var minimum = Float.infinity
            for j in (i + 1)..<n where active[j] {
                let d = distance(i, j)
                if d < minimum {
                    best = j
                    minimum = d
                }
            }
            return best
        }
        var nearest = (0..<n).map(nearestAfter)

        while true {
            var bestI = -1
            var bestJ = -1
            var bestD = Float.infinity
            for i in 0..<n where active[i] {
                if let j = nearest[i], distance(i, j) < bestD {
                    bestD = distance(i, j)
                    bestI = i
                    bestJ = j
                }
            }
            guard bestI >= 0, bestD <= distanceThreshold else { break }

            let sizeI = Float(clusterMembers[bestI].count)
            let sizeJ = Float(clusterMembers[bestJ].count)
            let combinedSize = sizeI + sizeJ
            for k in 0..<n where active[k] && k != bestI && k != bestJ {
                let updated = (sizeI * distance(bestI, k) + sizeJ * distance(bestJ, k)) / combinedSize
                distances[min(bestI, k)][abs(bestI - k) - 1] = updated
            }
            clusterMembers[bestI].append(contentsOf: clusterMembers[bestJ])
            clusterMembers[bestJ].removeAll()
            active[bestJ] = false
            distances[bestJ] = []
            // Only the merged row and rows whose closest pair changed need another search.
            nearest[bestI] = nearestAfter(bestI)
            for k in 0..<bestJ where active[k] && k != bestI {
                guard let j = nearest[k] else { continue }
                if j == bestI || j == bestJ {
                    nearest[k] = nearestAfter(k)
                } else if k < bestI {
                    let d = distance(k, bestI)
                    if d < distance(k, j) || (d == distance(k, j) && bestI < j) { nearest[k] = bestI }
                }
            }
        }

        // Collect active clusters and absorb tiny <10s artifacts into closest major cluster when cos >= 0.42.
        struct Cluster {
            var members: [Int]
            var totalDuration: Double
            var centroid: [Float]
        }

        var clusters: [Cluster] = []
        for i in 0..<n where active[i] {
            let members = clusterMembers[i]
            let totalDur = members.reduce(0.0) { $0 + max(0.2, embeddings[$1].duration) }
            let centroid = VoiceMath.weightedMean(members.map { (embeddings[$0].vector, Float(max(0.2, embeddings[$0].duration))) })
            clusters.append(Cluster(members: members, totalDuration: totalDur, centroid: centroid))
        }

        var majorIndices = clusters.indices.filter { clusters[$0].totalDuration >= minClusterSeconds }
        if !majorIndices.isEmpty {
            var absorbed = Set<Int>()
            for idx in clusters.indices where clusters[idx].totalDuration < minClusterSeconds {
                var bestMajor = -1
                var bestSim: Float = -1
                for m in majorIndices {
                    let sim = VoiceMath.cosineSimilarity(clusters[idx].centroid, clusters[m].centroid)
                    if sim > bestSim {
                        bestSim = sim
                        bestMajor = m
                    }
                }
                let threshold = clusters[idx].totalDuration < 3.0 ? min(absorbCosineThreshold, 0.20) : absorbCosineThreshold
                if bestMajor >= 0 && bestSim >= threshold {
                    clusters[bestMajor].members.append(contentsOf: clusters[idx].members)
                    clusters[bestMajor].totalDuration += clusters[idx].totalDuration
                    clusters[bestMajor].centroid = VoiceMath.weightedMean(
                        clusters[bestMajor].members.map { (embeddings[$0].vector, Float(max(0.2, embeddings[$0].duration))) }
                    )
                    absorbed.insert(idx)
                }
            }
            clusters = clusters.enumerated().filter { !absorbed.contains($0.offset) }.map(\.element)
            majorIndices = Array(clusters.indices)
        }

        // Order clusters chronologically by earliest segment index.
        clusters.sort { lhs, rhs in
            let lFirst = lhs.members.map { embeddings[$0].segmentIndex }.min() ?? Int.max
            let rFirst = rhs.members.map { embeddings[$0].segmentIndex }.min() ?? Int.max
            return lFirst < rFirst
        }

        var segToCluster: [Int: String] = [:]
        var speakerOrder: [String] = []
        var centroids: [String: [Float]] = [:]
        var previewRanges: [String: PreviewRange] = [:]

        for (index, cluster) in clusters.enumerated() {
            let canonicalID = "speaker_\(index + 1)"
            speakerOrder.append(canonicalID)
            centroids[canonicalID] = cluster.centroid
            for memberIdx in cluster.members {
                segToCluster[embeddings[memberIdx].segmentIndex] = canonicalID
            }
            if let preview = choosePreviewRange(memberIndices: cluster.members, embeddings: embeddings, centroid: cluster.centroid) {
                previewRanges[canonicalID] = preview
            }
        }

        // Assign unembedded ultra-short segments to nearest embedded segment with same localSpeakerID or nearest time.
        var relabeled = segments
        for i in relabeled.indices {
            if let assigned = segToCluster[i] {
                relabeled[i].speakerID = assigned
                continue
            }
            let seg = relabeled[i]
            let sameLocal = embeddings.min { lhs, rhs in
                let lMatch = lhs.localSpeakerID == seg.speakerID ? 0.0 : 10_000.0
                let rMatch = rhs.localSpeakerID == seg.speakerID ? 0.0 : 10_000.0
                return (lMatch + abs(lhs.start - seg.start)) < (rMatch + abs(rhs.start - seg.start))
            }
            if let nearest = sameLocal, let assigned = segToCluster[nearest.segmentIndex] {
                relabeled[i].speakerID = assigned
            } else if let first = speakerOrder.first {
                relabeled[i].speakerID = first
            }
        }

        var speakingSeconds: [String: Double] = [:]
        for seg in relabeled {
            speakingSeconds[seg.speakerID, default: 0] += seg.duration
        }

        return ClusterResult(
            segments: relabeled,
            speakerOrder: speakerOrder,
            centroids: centroids,
            previewRanges: previewRanges,
            speakingSeconds: speakingSeconds
        )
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
                  emb.duration >= 1.5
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
        var speaking: [String: Double] = [:]
        var previews: [String: PreviewRange] = [:]
        var relabeled: [TranscriptSegment] = []

        for seg in segments {
            let canonical: String
            if let existing = mapping[seg.speakerID] {
                canonical = existing
            } else {
                canonical = "speaker_\(order.count + 1)"
                mapping[seg.speakerID] = canonical
                order.append(canonical)
            }
            speaking[canonical, default: 0] += seg.duration
            if previews[canonical] == nil && seg.duration >= 1.5 {
                previews[canonical] = PreviewRange(start: seg.start, end: min(seg.end, seg.start + 4.5))
            }
            relabeled.append(TranscriptSegment(start: seg.start, end: seg.end, speakerID: canonical, text: seg.text))
        }
        return ClusterResult(segments: relabeled, speakerOrder: order, centroids: [:], previewRanges: previews, speakingSeconds: speaking)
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
