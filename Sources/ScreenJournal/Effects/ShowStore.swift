import Foundation
import JournalCore

/// Show & Tells on disk, a folder each: `show.json`, the frames, and the recording while its words are still owed.
/// Kept apart from the journal; only the newest stay.
enum ShowStore {
    static let kept = 30
    static let root = URL.applicationSupportDirectory.appending(path: "ScreenJournal/Shows")
    private static let manifest = "show.json"
    private static let audio = "audio.wav"

    static func folder(of id: String) -> URL { root.appending(path: id) }

    /// A new, empty folder named for the moment the show started.
    static func makeFolder(at date: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let folder = folder(of: formatter.string(from: date))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func save(_ record: Show.Record) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: folder(of: record.id).appending(path: manifest), options: .atomic)
        for old in all().dropFirst(kept) { delete(old) }
    }

    /// Newest first: folder names sort by when each started.
    static func all() -> [Show.Record] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted(by: >).compactMap { name in
            (try? Data(contentsOf: folder(of: name).appending(path: manifest)))
                .flatMap { try? JSONDecoder().decode(Show.Record.self, from: $0) }
        }
    }

    static func delete(_ record: Show.Record) {
        try? FileManager.default.removeItem(at: folder(of: record.id))
    }

    /// The recording stays only until its words are written down.
    static func keepAudio(_ wav: Data, for record: Show.Record) {
        try? wav.write(to: folder(of: record.id).appending(path: audio), options: .atomic)
    }

    static func audio(for record: Show.Record) -> Data? {
        try? Data(contentsOf: folder(of: record.id).appending(path: audio))
    }

    static func dropAudio(for record: Show.Record) {
        try? FileManager.default.removeItem(at: folder(of: record.id).appending(path: audio))
    }
}
