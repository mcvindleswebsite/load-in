import Observation
import SwiftUI

@main
struct LoadInApp: App {
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MainView()
                .tint(Look.accent)
                .environment(app)
                .onOpenURL { app.open($0) }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { app.cameBack() }
                }
        }
    }
}

@MainActor
@Observable
final class AppModel {
    enum Sheet: Identifiable, Equatable {
        case setup
        case settings
        case edit(UUID)
        case editAll
        case playlists
        case incoming(Int64)

        var id: String {
            switch self {
            case .setup: "setup"
            case .settings: "settings"
            case .edit(let id): id.uuidString
            case .editAll: "all"
            case .playlists: "playlists"
            case .incoming(let id): "incoming \(id)"
            }
        }
    }

    /// Something that needs the way to this iPhone open.
    enum Wish: Equatable {
        case add
        case choosePlaylist
        case send(PlaylistLink.ID)
        /// `anyway`: even if some of its songs are missing.
        case update(Int64, anyway: Bool = false)
    }

    let queue = SongQueue()
    let device = Device()
    let pairing = Pairing()
    let adder = Adder()
    let sharing = Sharing()
    var sheet: Sheet?
    /// How many songs the last restart brought.
    var justAdded: Int?
    /// The playlist it brought up to date.
    var justUpdated: Int64?
    var isChoosingPlaylist = false
    /// Why a file from another iPhone couldn't be used.
    var badFile: String?

    /// The latest one, for trying again.
    private var wish = Wish.add
    /// Waiting for LocalDevVPN to come on, to carry on by itself.
    private var isWaiting = false

    init() {
        Look.setUp()
        Task {
            try? await Core.perform(["do": "log", "path": Files.log.filePath])
            let system = ProcessInfo.processInfo.operatingSystemVersion
            Core.note("Load In \(Self.version) on iOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
            await sharing.refresh()
            #if DEBUG
            Demo.setUp(self)
            #endif
        }
        if let last = LastAdded.take() {
            if !last.restarted {
                adder.remindToRestart()
            } else if let playlist = last.playlist {
                justUpdated = playlist
            } else if last.count > 0 {
                justAdded = last.count
            }
        }
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// A file shared to this app, or LocalDevVPN handing back.
    func open(_ url: URL) {
        if !url.isFileURL {
            cameBack()
        } else if url.pathExtension.lowercased() == "loadin" {
            receive(url)
        } else {
            queue.add([url])
        }
    }

    func cameBack() {
        device.refresh()
        guard isWaiting else { return }
        Task {
            // The VPN can take a moment to come up.
            for _ in 0..<20 where !device.vpnIsOn {
                try? await Task.sleep(for: .milliseconds(200))
                device.refresh()
            }
            guard isWaiting else { return }
            isWaiting = false
            if device.vpnIsOn { start(wish) }
        }
    }

    /// Adds the songs that are ready.
    func add() { start(.add) }

    func tryAgain() { start(wish) }

    /// Does it, after sorting out what's in the way.
    func start(_ wish: Wish) {
        self.wish = wish
        device.refresh()
        guard device.isPaired, device.developerMode != false else {
            show(.setup)
            return
        }
        guard !device.isOnMobileDataOnly else {
            cover { self.adder.fail(CoreError(kind: "wifi", message: "")) }
            return
        }
        guard device.vpnIsOn else {
            if device.hasLocalDevVPN {
                adder.dismiss()
                isWaiting = true
                device.turnOnVPN()
            } else {
                show(.setup)
            }
            return
        }
        switch wish {
        case .add:
            adder.add(queue.ready, from: queue, device: device)
        case .choosePlaylist:
            isChoosingPlaylist = true
            if sheet != .playlists { show(.playlists) }
        case .send(let id):
            cover { self.pack(id) }
        case .update(let id, let anyway):
            cover {
                guard let playlist = self.sharing.incoming.first(where: { $0.id == id }) else { return }
                self.adder.update(playlist, anyway: anyway, sharing: self.sharing, device: self.device)
            }
        }
    }

    func pairAgain() {
        device.forgetPairing()
        show(.setup)
    }

    func restore(_ backup: URL) {
        cover { self.adder.restore(backup, device: self.device) }
    }

    // MARK: Playlists

    /// Packs an update, and opens a text with it if it fits in one.
    private func pack(_ id: PlaylistLink.ID) {
        guard let link = sharing[id] else { return }
        adder.send(link, device: device) { parcel in
            if parcel.isNews(to: link), parcel.fits, Courier.canText { self.text(parcel, for: link) }
        }
    }

    func text(_ parcel: Parcel, for link: PlaylistLink) {
        Task {
            var result = await Courier.text(parcel, to: link.number)
            if result == .unable { result = await Courier.share(parcel) }
            if result == .sent { markSent(parcel, for: link) }
        }
    }

    func share(_ parcel: Parcel, for link: PlaylistLink) {
        Task {
            if await Courier.share(parcel) == .sent { markSent(parcel, for: link) }
        }
    }

    private func markSent(_ parcel: Parcel, for link: PlaylistLink) {
        sharing.markSent(parcel, for: link.id)
        adder.markSent()
    }

    func choosePerson(for id: PlaylistLink.ID) {
        Task {
            guard let person = await Courier.chooseContact() else { return }
            sharing.setPerson(person.name, number: person.number, for: id)
        }
    }

    /// Takes in an update from another iPhone.
    private func receive(_ file: URL) {
        Task {
            do {
                let playlist = try await sharing.receive(file)
                // While something is running it has to wait. It's on the main screen afterwards.
                if adder.phase != .running { show(.incoming(playlist.id)) }
            } catch {
                clear { self.badFile = error.localizedDescription }
            }
        }
    }

    // MARK: One thing at a time

    /// Brings up a sheet once whatever covers the screen is out of the way.
    private func show(_ next: Sheet) {
        clear { self.sheet = next }
    }

    /// Starts something that takes up the whole screen, once no sheet is in the way.
    private func cover(with next: @escaping @MainActor () -> Void) {
        if sheet == nil { next() } else { clear(then: next) }
    }

    /// iOS only shows one thing at a time over a screen, and leaves out what comes too soon.
    private func clear(then next: @escaping @MainActor () -> Void) {
        let isCovered = adder.phase != .idle || sheet != nil
        adder.dismiss()
        sheet = nil
        Task {
            if isCovered { try? await Task.sleep(for: .milliseconds(700)) }
            next()
        }
    }
}
