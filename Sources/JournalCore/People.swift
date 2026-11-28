import Foundation

/// A saved person whose voice and name Screen Journal remembers across meetings.
public struct Person: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var isMe: Bool
    public var role: String?
    public var aliases: [String]
    /// L2-normalized 256-dim WeSpeaker voice centroid, averaged across confirmed meetings.
    public var embedding: [Float]?
    public var embeddingCount: Int
    /// Optional 10s voice clip inside `people/clips/` for playback preview and gray-zone verification.
    public var clipFilename: String?
    public var lastMetAt: Date?
    public var meetingCount: Int

    public init(
        id: UUID = UUID(),
        name: String,
        isMe: Bool = false,
        role: String? = nil,
        aliases: [String] = [],
        embedding: [Float]? = nil,
        embeddingCount: Int = 0,
        clipFilename: String? = nil,
        lastMetAt: Date? = nil,
        meetingCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.isMe = isMe
        self.role = role
        self.aliases = aliases
        self.embedding = embedding.map(VoiceMath.l2Normalize)
        self.embeddingCount = embedding == nil ? 0 : max(1, embeddingCount)
        self.clipFilename = clipFilename
        self.lastMetAt = lastMetAt
        self.meetingCount = meetingCount
    }

    public func matchesQuery(_ rawQuery: String) -> Bool {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if name.range(of: query, options: options) != nil { return true }
        if let role, role.range(of: query, options: options) != nil { return true }
        return aliases.contains { $0.range(of: query, options: options) != nil }
    }

    /// Updates the running L2-normalized voice centroid with a newly confirmed meeting vector.
    public func updatingEmbedding(_ vector: [Float], metAt: Date? = nil, incrementMeeting: Bool = false) -> Person {
        var copy = self
        let normalized = VoiceMath.l2Normalize(vector)
        if !normalized.isEmpty {
            if let existing = copy.embedding, existing.count == normalized.count, copy.embeddingCount > 0 {
                let count = Float(copy.embeddingCount)
                let combined = zip(existing, normalized).map { ($0 * count + $1) / (count + 1) }
                copy.embedding = VoiceMath.l2Normalize(combined)
                copy.embeddingCount += 1
            } else {
                copy.embedding = normalized
                copy.embeddingCount = 1
            }
        }
        if let metAt {
            if let existingDate = copy.lastMetAt {
                copy.lastMetAt = max(existingDate, metAt)
            } else {
                copy.lastMetAt = metAt
            }
        }
        if incrementMeeting {
            copy.meetingCount += 1
        }
        return copy
    }
}

/// The local `people.json` address book stored in `~/ScreenJournal/people.json`.
public struct PeopleDirectory: Codable, Equatable, Sendable {
    public var people: [Person]

    public init(people: [Person] = []) {
        self.people = people
    }

    public var me: Person? {
        people.first(where: \.isMe)
    }

    public func person(id: UUID) -> Person? {
        people.first { $0.id == id }
    }

    public func findByNameOrAlias(_ rawName: String) -> Person? {
        let needle = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if let exact = people.first(where: { $0.name.compare(needle, options: options) == .orderedSame }) {
            return exact
        }
        return people.first { person in
            person.aliases.contains { $0.compare(needle, options: options) == .orderedSame }
        }
    }

    public func search(_ rawQuery: String) -> [Person] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let filtered = query.isEmpty ? people : people.filter { $0.matchesQuery(query) }
        return filtered.sorted { lhs, rhs in
            if !query.isEmpty {
                let lPrefix = lhs.name.range(of: query, options: [options, .anchored]) != nil
                let rPrefix = rhs.name.range(of: query, options: [options, .anchored]) != nil
                if lPrefix != rPrefix { return lPrefix }
            }
            let lDate = lhs.lastMetAt ?? .distantPast
            let rDate = rhs.lastMetAt ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            if lhs.meetingCount != rhs.meetingCount { return lhs.meetingCount > rhs.meetingCount }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func upserting(_ person: Person) -> PeopleDirectory {
        var copy = people
        if let index = copy.firstIndex(where: { $0.id == person.id }) {
            copy[index] = person
        } else {
            copy.append(person)
        }
        return PeopleDirectory(people: copy)
    }

    public func removing(id: UUID) -> PeopleDirectory {
        PeopleDirectory(people: people.filter { $0.id != id })
    }

    /// Merges `sourceID` into `targetID`, preserving aliases, meeting counts, clip, and weighted voice centroid.
    public func merging(sourceID: UUID, into targetID: UUID) -> PeopleDirectory {
        guard sourceID != targetID,
              let source = person(id: sourceID),
              var target = person(id: targetID)
        else { return self }

        var aliasSet = target.aliases
        let candidates = [source.name] + source.aliases
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.compare(target.name, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame,
                  !aliasSet.contains(where: { $0.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame })
            else { continue }
            aliasSet.append(trimmed)
        }
        target.aliases = aliasSet
        target.meetingCount += source.meetingCount
        if let sourceDate = source.lastMetAt {
            target.lastMetAt = max(target.lastMetAt ?? .distantPast, sourceDate)
        }
        if target.role == nil || target.role?.isEmpty == true {
            target.role = source.role
        }
        if target.clipFilename == nil {
            target.clipFilename = source.clipFilename
        }
        if let srcVec = source.embedding, !srcVec.isEmpty {
            if let dstVec = target.embedding, dstVec.count == srcVec.count, target.embeddingCount > 0 {
                let w1 = Float(max(1, target.embeddingCount))
                let w2 = Float(max(1, source.embeddingCount))
                target.embedding = VoiceMath.weightedMean([(dstVec, w1), (srcVec, w2)])
                target.embeddingCount += max(1, source.embeddingCount)
            } else {
                target.embedding = VoiceMath.l2Normalize(srcVec)
                target.embeddingCount = max(1, source.embeddingCount)
            }
        }
        return upserting(target).removing(id: sourceID)
    }

    public static func decode(from data: Data) throws -> PeopleDirectory {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PeopleDirectory.self, from: data)
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// Vector math for L2-normalized speaker embeddings.
public enum VoiceMath {
    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        let sumSq = vector.reduce(Float(0)) { $0 + $1 * $1 }
        let norm = sqrt(sumSq)
        guard norm > 1e-12 else { return vector }
        return vector.map { $0 / norm }
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-12 else { return 0 }
        return max(-1, min(1, dot / denom))
    }

    public static func weightedMean(_ items: [(vector: [Float], weight: Float)]) -> [Float] {
        guard let dim = items.first?.vector.count, dim > 0 else { return [] }
        var sum = [Float](repeating: 0, count: dim)
        var totalWeight: Float = 0
        for item in items where item.vector.count == dim && item.weight > 0 {
            for i in 0..<dim {
                sum[i] += item.vector[i] * item.weight
            }
            totalWeight += item.weight
        }
        guard totalWeight > 0 else { return [] }
        return l2Normalize(sum)
    }
}

/// Optimal 1-to-1 voice matcher (Hungarian assignment) producing auto-match, gray-zone, or unknown decisions.
public enum PeopleMatcher {
    public static let autoMatchThreshold: Float = 0.80
    public static let autoMatchGap: Float = 0.10
    public static let grayZoneThreshold: Float = 0.52

    public enum Decision: Equatable, Sendable {
        case autoMatch(personID: UUID, score: Float, gap: Float)
        case grayZone(personID: UUID, score: Float, gap: Float)
        case unknown(bestScore: Float)
    }

    public static func match(
        speakers: [(id: String, embedding: [Float])],
        against people: [Person]
    ) -> [String: Decision] {
        let candidates = people.filter { !$0.isMe && ($0.embedding?.isEmpty == false) }
        guard !speakers.isEmpty else { return [:] }
        guard !candidates.isEmpty else {
            return Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, .unknown(bestScore: 0)) })
        }

        let rowCount = speakers.count
        let colCount = candidates.count
        var scores = Array(repeating: Array(repeating: Float(0), count: colCount), count: rowCount)
        for i in 0..<rowCount {
            let spkVec = speakers[i].embedding
            for j in 0..<colCount {
                if let pVec = candidates[j].embedding, pVec.count == spkVec.count {
                    scores[i][j] = VoiceMath.cosineSimilarity(spkVec, pVec)
                }
            }
        }

        // Maximize total positive similarity via Hungarian algorithm on a square cost matrix.
        let n = max(rowCount, colCount)
        var cost = Array(repeating: Array(repeating: Double(1.0), count: n), count: n)
        for i in 0..<rowCount {
            for j in 0..<colCount {
                let clipped = Double(max(0, scores[i][j]))
                cost[i][j] = 1.0 - clipped
            }
        }
        let assignment = hungarianMinCost(cost)

        var result: [String: Decision] = [:]
        for i in 0..<rowCount {
            let speakerID = speakers[i].id
            let assignedCol = assignment[i]
            guard assignedCol >= 0, assignedCol < colCount else {
                let best = scores[i].max() ?? 0
                result[speakerID] = .unknown(bestScore: max(0, best))
                continue
            }
            let score = scores[i][assignedCol]
            var secondBest: Float = 0
            for j in 0..<colCount where j != assignedCol {
                if scores[i][j] > secondBest { secondBest = scores[i][j] }
            }
            let gap = score - secondBest
            let personID = candidates[assignedCol].id
            if score >= autoMatchThreshold && gap >= autoMatchGap {
                result[speakerID] = .autoMatch(personID: personID, score: score, gap: gap)
            } else if score >= grayZoneThreshold {
                result[speakerID] = .grayZone(personID: personID, score: score, gap: gap)
            } else {
                result[speakerID] = .unknown(bestScore: max(0, score))
            }
        }
        return result
    }

    /// Standard O(n^3) Jonker-Volgenant / Kuhn-Munkres assignment returning column assigned to each row.
    static func hungarianMinCost(_ cost: [[Double]]) -> [Int] {
        let n = cost.count
        guard n > 0 else { return [] }
        var u = Array(repeating: 0.0, count: n + 1)
        var v = Array(repeating: 0.0, count: n + 1)
        var p = Array(repeating: 0, count: n + 1)
        var way = Array(repeating: 0, count: n + 1)

        for i in 1...n {
            p[0] = i
            var j0 = 0
            var minv = Array(repeating: Double.infinity, count: n + 1)
            var used = Array(repeating: false, count: n + 1)
            repeat {
                used[j0] = true
                let i0 = p[j0]
                var delta = Double.infinity
                var j1 = 0
                for j in 1...n where !used[j] {
                    let cur = cost[i0 - 1][j - 1] - u[i0] - v[j]
                    if cur < minv[j] {
                        minv[j] = cur
                        way[j] = j0
                    }
                    if minv[j] < delta {
                        delta = minv[j]
                        j1 = j
                    }
                }
                for j in 0...n {
                    if used[j] {
                        u[p[j]] += delta
                        v[j] -= delta
                    } else {
                        minv[j] -= delta
                    }
                }
                j0 = j1
            } while p[j0] != 0

            repeat {
                let j1 = way[j0]
                p[j0] = p[j1]
                j0 = j1
            } while j0 != 0
        }

        var rowToCol = Array(repeating: -1, count: n)
        for j in 1...n where p[j] > 0 {
            rowToCol[p[j] - 1] = j - 1
        }
        return rowToCol
    }
}

/// Builds a bounded Voxtral `context_bias` list from saved People, dictation words, and window title.
public enum MeetingContextBias {
    public static func words(
        people: [Person],
        dictationWords: [String],
        windowTitle: String? = nil,
        limit: Int = DictationWords.limit
    ) -> [String] {
        var result: [String] = []
        func appendIfNew(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2,
                  result.count < limit,
                  !result.contains(where: { $0.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame })
            else { return }
            result.append(trimmed)
        }

        let sortedPeople = people.sorted { ($0.lastMetAt ?? .distantPast) > ($1.lastMetAt ?? .distantPast) }
        for person in sortedPeople {
            appendIfNew(person.name)
            for alias in person.aliases {
                appendIfNew(alias)
            }
        }
        for word in dictationWords {
            appendIfNew(word)
        }
        if let title = windowTitle {
            let tokens = title.components(separatedBy: CharacterSet.alphanumerics.inverted)
            for token in tokens where token.count >= 3 {
                appendIfNew(token)
            }
        }
        return result
    }
}
