import Foundation
import JournalCore

/// What she said during a show, sentence by sentence, each with the second it began.
enum ShowNarration {
    /// Long recordings go as pieces cut at quiet moments, all at once; each piece's times are moved to where it began.
    static func sentences(of wav: Data, words: [String], language: DictationLanguage, through gateway: SpeechGateway) async -> Result<[TranscriptSegment], LabelError> {
        let rate = Microphone.sampleRate
        let pieces = RecordingPieces.split(WAV.samples(of: wav), sampleRate: rate, longest: DictationController.piece)
        var offsets: [Double] = []
        var offset = 0.0
        for piece in pieces {
            offsets.append(offset)
            offset += Double(piece.count) / Double(rate)
        }
        let results = await withTaskGroup(of: (Int, Result<[TranscriptSegment], LabelError>).self) { group in
            for (index, piece) in pieces.enumerated() {
                let audio = WAV.encode(samples: piece, sampleRate: rate)
                let duration = Double(piece.count) / Double(rate)
                group.addTask {
                    (index, await gateway.transcribeDiarized(
                        audio, mediaType: "audio/wav", words: words, language: language, diarize: false,
                        chunkOffset: offsets[index], chunkDuration: duration
                    ))
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        var segments: [TranscriptSegment] = []
        for index in pieces.indices {
            switch results[index] {
            case .success(let piece): segments += piece
            case .failure(let error): return .failure(error)
            case nil: break
            }
        }
        return .success(Show.sentences(segments))
    }
}
