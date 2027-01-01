import Foundation
import Observation

/// A playlist on this iPhone that someone else has a copy of.
struct PlaylistLink: Identifiable, Codable, Equatable {
    var id = UUID()
    /// Its number in this iPhone's library.
    var playlist: Int64
    var name: String
    /// The number its copies go by, decided the first time it's sent.
    var copies: Int64?
    /// Who gets it.
    var person = ""
    var number = ""
    /// Songs that went along before. They don't go again.
    var sent: Set<Int64> = []
    /// Stays the same for as long as the playlist does.
    var state = ""
    var lastSent: Date?
}

/// A playlist that came from another iPhone.
struct Incoming: Identifiable, Decodable, Equatable {
    var folder: String
    var id: Int64
    var name: String
    var songs: Int
    /// Of those, the ones that came along and aren't in Music yet.
    var files: Int
    /// Whether it's in Music.
    var done: Bool
    /// The songs that weren't on this iPhone then.
    var leftOut: [Missing]

    enum CodingKeys: String, CodingKey {
        case folder, id, name, songs, files, done
        case leftOut = "left_out"
    }

    struct Missing: Decodable, Hashable {
        var title: String
        var artist: String
        /// Apple Music's number for it, or 0 if it's a file.
        var store: Int64

        /// Its page in the Music app.
        var page: URL? {
            store > 0 ? URL(string: "https://music.apple.com/song/\(store)") : nil
        }
    }
}

/// A playlist to choose from.
struct ListedPlaylist: Identifiable, Decodable, Equatable {
    var id: Int64
    var name: String
    var songs: Int
    /// How many of them are files.
    var files: Int
}

/// An update for another iPhone, ready to go.
struct Parcel: Decodable, Equatable {
    /// What a text carries: iOS turns down more than about 100 MB.
    static let limit = 90_000_000

    var id: Int64
    var name: String
    /// Usually one.
    var files: [String]
    var size: Int64
    /// Whether it's small enough for texts.
    var fits: Bool
    var songs: Int
    /// The songs in it.
    var packed: [Int64]
    /// Titles of songs that can't go to another iPhone.
    var leftOut: [String]
    var state: String

    enum CodingKeys: String, CodingKey {
        case id, name, files, size, fits, songs, packed, state
        case leftOut = "left_out"
    }

    /// Whether there's anything in it that wasn't in the last one.
    func isNews(to link: PlaylistLink) -> Bool {
        !packed.isEmpty || state != link.state
    }
}

/// The playlists that are on more than one iPhone.
@MainActor
@Observable
final class Sharing {
    private(set) var links: [PlaylistLink] = []
    private(set) var incoming: [Incoming] = []
    private let list = Files.support.appending(path: "playlists.json")

    init() {
        // What was sent last has long arrived.
        try? FileManager.default.removeItem(at: Files.outgoing)
        if let data = try? Data(contentsOf: list), let saved = try? JSONDecoder().decode([PlaylistLink].self, from: data) {
            links = saved
        }
    }

    // MARK: Going out

    subscript(id: PlaylistLink.ID) -> PlaylistLink? { links.first { $0.id == id } }

    func share(_ playlist: ListedPlaylist) {
        guard !links.contains(where: { $0.playlist == playlist.id }) else { return }
        links.append(PlaylistLink(playlist: playlist.id, name: playlist.name))
        save()
    }

    func setPerson(_ name: String, number: String, for id: PlaylistLink.ID) {
        change(id) {
            $0.person = name
            $0.number = number
        }
    }

    func markSent(_ parcel: Parcel, for id: PlaylistLink.ID) {
        change(id) {
            $0.name = parcel.name
            $0.copies = parcel.id
            $0.sent.formUnion(parcel.packed)
            $0.state = parcel.state
            $0.lastSent = .now
        }
    }

    /// The next update takes every file along again, for someone who missed one.
    func startOver(_ id: PlaylistLink.ID) {
        change(id) {
            $0.sent = []
            $0.state = ""
        }
    }

    func stop(_ id: PlaylistLink.ID) {
        links.removeAll { $0.id == id }
        save()
    }

    private func change(_ id: PlaylistLink.ID, _ change: (inout PlaylistLink) -> Void) {
        guard let index = links.firstIndex(where: { $0.id == id }) else { return }
        change(&links[index])
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(links) else { return }
        try? data.write(to: list, options: .atomic)
    }

    // MARK: Coming in

    func refresh() async {
        incoming = (try? await Core.ask(["do": "received", "root": Files.received.filePath])) ?? []
    }

    /// Takes in an update from another iPhone.
    func receive(_ file: URL) async throws -> Incoming {
        let access = file.startAccessingSecurityScopedResource()
        defer {
            if access { file.stopAccessingSecurityScopedResource() }
            // iOS puts a copy there for this app, and leaves it lying around.
            if file.deletingLastPathComponent().lastPathComponent == "Inbox" {
                try? FileManager.default.removeItem(at: file)
            }
        }
        let new: Incoming = try await Core.ask([
            "do": "receive",
            "path": file.filePath,
            "root": Files.received.filePath,
        ])
        await refresh()
        return new
    }

    /// Forgets about it here. The playlist itself stays in Music.
    func forget(_ playlist: Incoming) {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: playlist.folder))
        incoming.removeAll { $0.id == playlist.id }
    }

    #if DEBUG
    func pretend(links: [PlaylistLink], incoming: [Incoming]) {
        self.links = links
        self.incoming = incoming
    }
    #endif
}
