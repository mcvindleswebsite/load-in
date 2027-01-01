import Foundation
import Observation
import UIKit

/// Runs what takes its time with the library, and tells how it's going.
@MainActor
@Observable
final class Adder {
    enum Phase: Equatable {
        case idle
        case running
        /// The songs are in, and the iPhone is on its way down.
        case restarting
        /// The songs are in, but the iPhone didn't restart by itself.
        case needsRestart
        /// Every song was there already.
        case nothingNew
        /// An update for another iPhone is ready.
        case packed(Parcel)
        case sent
        /// A playlist can't be complete yet. Nothing has been changed.
        case short(Shortage)
        /// The playlist is as it should be already, except for this many songs.
        case upToDate(missing: Int)
        case failed(CoreError)
    }

    /// Songs that a playlist from another iPhone needs and can't get.
    struct Shortage: Equatable {
        /// The ones that should have come along.
        var files: Int
        /// The ones Music should have added from Apple Music.
        var store: Int
        /// Whether this app may ask it to.
        var isAllowed: Bool
    }

    enum Job: Equatable {
        case songs
        case restore
        case send(PlaylistLink)
        case update(Incoming)
    }

    private(set) var job = Job.songs
    private(set) var phase = Phase.idle
    private(set) var title = ""
    private(set) var detail = ""
    /// How far along it is, 0 to 1.
    private(set) var part = 0.0
    private(set) var canCancel = true
    /// The song being copied, and how much of it is there.
    private(set) var current: QueuedSong?
    private(set) var currentPart = 0.0

    private let keepAlive = KeepAlive()
    private var songs: [QueuedSong] = []
    private var queue: SongQueue?
    private var areSongsIn = false
    private var isCancelled = false
    /// What Music added for a playlist: Apple Music's number, and the song's in the library.
    private var known: [Int64: Int64] = [:]

    private struct Step: Decodable {
        var step: String
        var index: Int?
        var count: Int?
        var done: Double?
        var song: Double?
    }

    func add(_ songs: [QueuedSong], from queue: SongQueue, device: Device) {
        guard phase != .running, !songs.isEmpty else { return }
        self.queue = queue
        var request = device.reach
        request["do"] = "add"
        request["songs"] = songs.map { song -> [String: Any] in
            [
                "song": Self.json(song.song),
                "audio": song.audioFile.filePath,
                "cover": song.hasCover ? song.coverFile.filePath as Any : NSNull(),
            ]
        }
        run(.songs, songs) {
            let outcome: Core.Outcome = try await self.ask(request)
            if outcome.added == 0 {
                queue.markInMusic(Set(songs.map(\.id)))
                self.phase = .nothingNew
            } else {
                self.finish(outcome)
            }
        }
    }

    /// Goes back to a library from before songs were added.
    func restore(_ backup: URL, device: Device) {
        guard phase != .running else { return }
        queue = nil
        var request = device.reach
        request["do"] = "restore"
        request["backup"] = backup.filePath
        run(.restore) { self.finish(try await self.ask(request)) }
    }

    /// Packs a playlist for another iPhone.
    func send(_ link: PlaylistLink, device: Device, ready: @escaping @MainActor (Parcel) -> Void) {
        guard phase != .running else { return }
        queue = nil
        var request = device.reach
        request["do"] = "collect"
        request["playlist"] = link.playlist
        request["id"] = link.copies.map { $0 as Any } ?? NSNull()
        request["sent"] = Array(link.sent)
        request["out"] = Files.outgoing.filePath
        request["limit"] = Parcel.limit
        // Nobody wants to open more texts than that.
        request["most"] = 3
        run(.send(link)) {
            let parcel: Parcel = try await self.ask(request)
            self.phase = .packed(parcel)
            ready(parcel)
        }
    }

    func markSent() {
        guard case .packed = phase else { return }
        phase = .sent
    }

    /// Puts a playlist from another iPhone into the library, or brings it up to date. If songs are
    /// missing it says so first, unless that's fine.
    func update(_ playlist: Incoming, anyway: Bool, sharing: Sharing, device: Device) {
        guard phase != .running else { return }
        queue = nil
        run(.update(playlist)) {
            if !anyway, let shortage = try await self.gather(playlist, device: device) {
                self.phase = .short(shortage)
                return
            }
            try self.goOn()
            let outcome: Core.Outcome = try await self.ask(self.request("update", for: playlist, device: device))
            await sharing.refresh()
            if outcome.changed {
                self.finish(outcome)
            } else {
                self.phase = .upToDate(missing: outcome.leftOut)
            }
        }
    }

    /// Has Music add the songs from Apple Music, and returns what's still missing then.
    private func gather(_ playlist: Incoming, device: Device) async throws -> Shortage? {
        var needs: Core.Comparison = try await ask(request("compare", for: playlist, device: device))
        var isAllowed = true
        if !needs.store.isEmpty {
            show("Adding from Apple Music", part: 0.1)
            isAllowed = await AppleMusic.isAllowed()
            if isAllowed {
                let look = { try await Core.ask(self.request("compare", for: playlist, device: device)) as Core.Comparison }
                let asked = try await addFromAppleMusic(needs.store, look: look)
                // What Music adds takes a moment to show up in the library.
                for _ in 0..<8 where !asked.isDisjoint(with: needs.store) {
                    try await Task.sleep(for: .seconds(2))
                    try goOn()
                    needs = try await look()
                }
                Core.note("Music was asked for \(asked.count) songs, \(needs.store.count) are missing")
            }
        }
        if needs.files.isEmpty && needs.store.isEmpty { return nil }
        return Shortage(files: needs.files.count, store: needs.store.count, isAllowed: isAllowed)
    }

    /// Asks Music for one song after the other, and returns the ones that should turn up.
    private func addFromAppleMusic(_ numbers: [Int64], look: () async throws -> Core.Comparison) async throws -> Set<Int64> {
        var asked: Set<Int64> = []
        var refusals = 0
        var patience: TimeInterval = 15
        for (index, number) in numbers.enumerated() {
            try goOn()
            show(
                "Adding from Apple Music",
                detail: numbers.count > 1 ? "\(index + 1) of \(numbers.count)" : "",
                part: 0.1 + 0.2 * Double(index) / Double(numbers.count)
            )
            var answer = await AppleMusic.add(number, patience: patience)
            if answer == .silent, patience > 1 {
                if try await look().store.contains(number) {
                    answer = .refused
                } else {
                    // It does add them, it just doesn't say so. No need to wait for it any more.
                    Core.note("Music adds songs without a word")
                    patience = 1
                }
            }
            switch answer {
            case .refused:
                refusals += 1
                // No subscription, most likely. The rest wouldn't work either.
                if refusals == 3 { return asked }
            case .added(let song):
                if let song { known[number] = song }
                asked.insert(number)
                refusals = 0
            case .silent:
                asked.insert(number)
                refusals = 0
            }
        }
        return asked
    }

    private func request(_ what: String, for playlist: Incoming, device: Device) -> [String: Any] {
        var request = device.reach
        request["do"] = what
        request["folder"] = playlist.folder
        request["known"] = known.map { [$0.key, $0.value] }
        return request
    }

    func restart(device: Device) {
        var request = device.reach
        request["do"] = "restart"
        waitForRestart()
        Task {
            do {
                try await Core.perform(request)
            } catch {
                phase = .needsRestart
            }
        }
    }

    private func finish(_ outcome: Core.Outcome) {
        songsAreIn()
        if outcome.restarting { waitForRestart() } else { phase = .needsRestart }
    }

    /// Takes the songs off the list, and remembers to say so after the restart.
    private func songsAreIn() {
        guard !areSongsIn else { return }
        areSongsIn = true
        if case .update(let playlist) = job {
            LastAdded.save(0, playlist: playlist.id)
        } else {
            LastAdded.save(songs.count)
        }
        queue?.remove(Set(songs.map(\.id)))
    }

    /// The iPhone said it would, so it should be off within seconds. If this app is still here a
    /// while later, it isn't happening.
    private func waitForRestart() {
        phase = .restarting
        Task {
            try? await Task.sleep(for: .seconds(45))
            if phase == .restarting { phase = .needsRestart }
        }
    }

    func cancel() {
        guard canCancel else { return }
        canCancel = false
        isCancelled = true
        title = "Cancelling"
        detail = isSending ? "" : "Taking back what was copied"
        Core.cancel()
    }

    private func goOn() throws {
        if isCancelled { throw CoreError(kind: "cancelled", message: "") }
    }

    var isSending: Bool {
        if case .send = job { true } else { false }
    }

    /// The library was changed before this app closed, and the iPhone hasn't restarted since.
    func remindToRestart() {
        phase = .needsRestart
    }

    func fail(_ error: CoreError) {
        phase = .failed(error)
    }

    func dismiss() {
        guard phase != .running else { return }
        phase = .idle
    }

    // MARK: Running

    private func run(_ job: Job, _ songs: [QueuedSong] = [], _ work: @escaping @MainActor () async throws -> Void) {
        self.job = job
        self.songs = songs
        phase = .running
        title = "Connecting to your iPhone"
        detail = ""
        part = 0
        canCancel = true
        isCancelled = false
        current = songs.first
        currentPart = 0
        areSongsIn = false
        keepAlive.start()
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                try await work()
            } catch let error as CoreError where error.kind == "cancelled" {
                phase = .idle
            } catch {
                phase = .failed((error as? CoreError) ?? CoreError(kind: "other", message: error.localizedDescription))
            }
            keepAlive.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// Asks the core, and shows how it's going meanwhile.
    private func ask<Value: Decodable>(_ request: [String: Any]) async throws -> Value {
        try await Core.ask(request) { step in
            Task { @MainActor in self.handle(step) }
        }
    }

    private func handle(_ data: Data) {
        guard phase == .running, let step = try? JSONDecoder().decode(Step.self, from: data) else { return }
        switch step.step {
        case "connecting":
            show("Connecting to your iPhone", part: 0.02)
        case "reading":
            show(isSending ? "Reading your playlist" : "Reading your library", part: 0.06)
        case "copying":
            let index = step.index ?? 0
            let count = step.count ?? songs.count
            if songs.indices.contains(index), current?.id != songs[index].id { current = songs[index] }
            currentPart = step.song ?? 0
            let done = step.done ?? 0
            let what = if let current { "“\(current.displayTitle)”" } else { count == 1 ? "the new song" : "the new songs" }
            let part = switch job {
            case .songs, .restore: 0.1 + 0.6 * done
            case .send: 0.1 + 0.9 * done
            // Adding from Apple Music came before.
            case .update: 0.3 + 0.4 * done
            }
            show("Copying \(what)", detail: count > 1 ? "\(index + 1) of \(count)" : "", part: part)
        case "adding":
            currentPart = 1
            show("Adding to your library", part: 0.74)
        case "saving":
            show("Checking the new library", part: 0.84)
        case "waiting":
            show("Waiting for Music", detail: "It’s still busy with your library", part: part)
        case "swapping":
            show("Putting it in place", part: 0.96)
            canCancel = false
        case "restarting":
            // From here on the iPhone can go down any moment, so this can't wait for the end.
            show("Restarting your iPhone", part: 1)
            canCancel = false
            songsAreIn()
        default:
            break
        }
    }

    private func show(_ title: String, detail: String = "", part: Double) {
        // "Cancelling" stays up until it's done.
        guard canCancel || part > 0.9 else { return }
        self.title = title
        self.detail = detail
        self.part = max(self.part, part)
    }

    #if DEBUG
    /// For screenshots.
    func pretend(_ phase: Phase, _ job: Job) {
        self.job = job
        self.phase = phase
    }

    func pretend(_ name: String, songs: [QueuedSong]) {
        self.songs = songs
        current = songs.first
        switch name {
        case "copying":
            phase = .running
            handle(Data(#"{"step":"copying","index":1,"count":3,"song":0.45,"done":0.5}"#.utf8))
        case "restarting":
            phase = .restarting
        case "again":
            phase = .failed(CoreError(kind: "closed", message: ""))
        default:
            phase = .failed(CoreError(kind: "vpn", message: ""))
        }
    }
    #endif

    private static func json(_ song: Song) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(song),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

/// What was added last, for a word about it after the restart.
struct LastAdded {
    var count: Int
    /// The playlist that was brought up to date, if it was one.
    var playlist: Int64?
    /// Whether the iPhone has restarted since.
    var restarted: Bool

    static func save(_ count: Int, playlist: Int64? = nil) {
        UserDefaults.standard.set(count, forKey: "addedCount")
        UserDefaults.standard.set(playlist.map(String.init), forKey: "addedPlaylist")
        UserDefaults.standard.set(Date.now, forKey: "addedAt")
    }

    /// Tells it once.
    static func take() -> LastAdded? {
        guard let date = UserDefaults.standard.object(forKey: "addedAt") as? Date else { return nil }
        let last = LastAdded(
            count: UserDefaults.standard.integer(forKey: "addedCount"),
            playlist: UserDefaults.standard.string(forKey: "addedPlaylist").flatMap { Int64($0) },
            restarted: startedAt.map { $0 > date } ?? true
        )
        if last.restarted {
            UserDefaults.standard.removeObject(forKey: "addedAt")
        }
        return last
    }

    /// When the iPhone started up.
    private static var startedAt: Date? {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec))
    }
}
