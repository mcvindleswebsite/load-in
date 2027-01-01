#if DEBUG
import SwiftUI

/// Puts the app in a certain state, for screenshots: `-demo songs`.
enum Demo {
    static var name: String? { UserDefaults.standard.string(forKey: "demo") }

    /// The steps after the VPN need it on.
    static var hasVPN: Bool { name == "pair" || name == "code" }

    @MainActor
    static func setUp(_ app: AppModel) {
        guard let name else { return }
        let songs: [(String, String, String, Int, UIColor)] = [
            ("Late Night Demo", "Vindle", "Tapes", 185_000, .systemIndigo),
            ("Parking Lot, 2 AM", "Vindle", "Tapes", 214_000, .systemTeal),
            ("Encore (Board Mix)", "Vindle & The Load-Outs", "Live at the Arena", 341_000, .systemOrange),
        ]
        app.queue.remove(Set(app.queue.songs.map(\.id)))
        if !["empty", "waiting", "updated"].contains(name) {
            for (index, (title, artist, album, length, colour)) in songs.enumerated() {
                var song = QueuedSong(name: "\(title).mp3", audio: "original.mp3")
                song.song = Song(title: title, artist: artist, album: album, genre: "Hip-Hop/Rap", year: 2026, track: index + 1, explicit: index == 1, durationMs: length)
                song.label = "MP3, 320 kbps"
                song.state = .ready
                song.hasCover = true
                try? FileManager.default.createDirectory(at: song.folder, withIntermediateDirectories: true)
                try? Data("x".utf8).write(to: song.audioFile)
                let cover = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600)).image { context in
                    colour.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
                    UIColor.white.withAlphaComponent(0.85).setFill()
                    context.cgContext.fillEllipse(in: CGRect(x: 150, y: 150, width: 300, height: 300))
                }
                try? cover.jpegData(compressionQuality: 0.9)?.write(to: song.coverFile)
                app.queue.append(song)
            }
            var broken = QueuedSong(name: "voice memo.xyz", audio: "original.xyz")
            broken.state = .problem(Converter.Unreadable().localizedDescription)
            if name == "songs" { app.queue.append(broken) }
        }
        setUpPlaylists(app, name)
        switch name {
        case "added": app.justAdded = 3
        case "setup", "pair": app.sheet = .setup
        case "code":
            app.pairing.pretend("408153")
            app.sheet = .setup
        case "settings": app.sheet = .settings
        case "edit": app.sheet = .edit(app.queue.songs[0].id)
        case "all": app.sheet = .editAll
        case "copying", "restarting", "offline", "again": app.adder.pretend(name, songs: app.queue.songs)
        default: break
        }
    }

    static let playlists = [
        ListedPlaylist(id: 1, name: "Tapes", songs: 32, files: 5),
        ListedPlaylist(id: 2, name: "Late Nights", songs: 118, files: 0),
        ListedPlaylist(id: 3, name: "Load-In Mix", songs: 1, files: 1),
    ]

    @MainActor
    private static func setUpPlaylists(_ app: AppModel, _ name: String) {
        let link = PlaylistLink(playlist: 1, name: "Tapes", person: "Mom", sent: [1], lastSent: Date(timeIntervalSince1970: 1_798_650_000))
        let new = Incoming(folder: "", id: 7, name: "Tapes", songs: 32, files: 5, done: false, leftOut: [])
        var current = new
        current.done = true
        current.files = 0
        var incomplete = current
        incomplete.leftOut = [
            Incoming.Missing(title: "Parking Lot, 2 AM", artist: "Vindle", store: 1),
            Incoming.Missing(title: "Encore (Board Mix)", artist: "Vindle & The Load-Outs", store: 2),
            Incoming.Missing(title: "Late Night Demo", artist: "Vindle", store: 0),
        ]
        func parcel(size: Int64, fits: Bool, leftOut: [String] = []) -> Parcel {
            Parcel(id: 7, name: "Tapes", files: [], size: size, fits: fits, songs: 32, packed: [1, 2, 3], leftOut: leftOut, state: "new")
        }
        switch name {
        case "noplaylists":
            app.sharing.pretend(links: [], incoming: [])
            app.sheet = .playlists
        case "playlists":
            app.sharing.pretend(links: [link], incoming: [current])
            app.sheet = .playlists
        case "choose":
            app.sharing.pretend(links: [], incoming: [])
            app.sheet = .playlists
            app.isChoosingPlaylist = true
        case "packed": app.adder.pretend(.packed(parcel(size: 24_300_000, fits: true, leftOut: ["Halo"])), .send(link))
        case "big": app.adder.pretend(.packed(parcel(size: 612_000_000, fits: false)), .send(link))
        case "sent": app.adder.pretend(.sent, .send(link))
        case "text":
            var real = parcel(size: 1, fits: true)
            real.files = ["/tmp/Tapes.loadin"]
            app.adder.pretend(.packed(real), .send(link))
            app.text(real, for: PlaylistLink(playlist: 1, name: "Tapes", person: "Kate", number: "(555) 564-8583"))
        case "waiting": app.sharing.pretend(links: [], incoming: [new])
        case "incoming":
            app.sharing.pretend(links: [], incoming: [new])
            app.sheet = .incoming(7)
        case "missing":
            app.sharing.pretend(links: [], incoming: [incomplete])
            app.sheet = .incoming(7)
        case "short": app.adder.pretend(.short(Adder.Shortage(files: 1, store: 27, isAllowed: true)), .update(new))
        case "updating": app.adder.pretend(.restarting, .update(new))
        case "updated":
            app.sharing.pretend(links: [], incoming: [current])
            app.justUpdated = 7
        default: break
        }
    }
}
#endif
