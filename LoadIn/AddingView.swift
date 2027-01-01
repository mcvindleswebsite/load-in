import SwiftUI

/// Songs going in: the cover sinks into the slot as its file is copied. Also for playlists on their
/// way to another iPhone, and the ones that came from one.
struct AddingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Look.blackout.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer()
                SlotView(part: cover, size: 220, line: isIn ? Look.spike : .white.opacity(0.85)) {
                    CoverView(song: app.adder.current, size: 220, symbol: playlist == nil ? "music.note" : "music.note.list")
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: cover)
                // Each song comes in from the top, instead of the last one coming back up.
                .id(app.adder.current?.id)
                .accessibilityHidden(true)
                VStack(spacing: 10) {
                    words
                }
                .multilineTextAlignment(.center)
                .padding(.top, 36)
                .padding(.horizontal, 28)
                .frame(maxWidth: 480)
                Spacer()
                VStack(spacing: 12) {
                    buttons
                }
                .controlSize(.large)
                .padding(.horizontal, 28)
                .padding(.bottom, 12)
            }
        }
        .environment(\.colorScheme, .dark)
        .interactiveDismissDisabled()
    }

    /// How far in the cover is.
    private var cover: Double {
        switch app.adder.phase {
        case .running: app.adder.currentPart
        case .restarting, .needsRestart, .sent, .upToDate: 1
        default: 0
        }
    }

    private var isIn: Bool {
        switch app.adder.phase {
        case .restarting, .needsRestart, .sent, .upToDate: true
        default: false
        }
    }

    /// The name of the playlist this is about, if it is about one.
    private var playlist: String? {
        switch app.adder.job {
        case .songs, .restore: nil
        case .send(let link): link.name
        case .update(let playlist): playlist.name
        }
    }

    /// The one that's being sent, as it is now.
    private var link: PlaylistLink? {
        guard case .send(let link) = app.adder.job else { return nil }
        return app.sharing[link.id] ?? link
    }

    @ViewBuilder
    private var words: some View {
        switch app.adder.phase {
        case .idle:
            EmptyView()
        case .running:
            title(app.adder.title)
            if !app.adder.detail.isEmpty {
                Text(app.adder.detail).foregroundStyle(.secondary)
            }
            ProgressView(value: app.adder.part)
                .tint(.white)
                .frame(maxWidth: 220)
                .padding(.top, 8)
        case .restarting:
            title("Restarting your iPhone")
            Group {
                switch app.adder.job {
                case .songs: Text("When it’s back, your songs are in Music under Recently Added.")
                case .restore: Text("When it’s back, Music has the earlier library.")
                case .send, .update: Text("When it’s back, “\(playlist ?? "")” is up to date in Music.")
                }
            }
            .foregroundStyle(.secondary)
        case .needsRestart:
            title("Restart your iPhone now")
            Text("Everything is in place, but Music only sees it after a restart. Hold the side button and a volume button, slide to power off, then turn it on again.")
                .foregroundStyle(.secondary)
        case .nothingNew:
            title("Already in Music")
            Text("Every one of these songs is in your library, so nothing was changed.")
                .foregroundStyle(.secondary)
        case .packed(let parcel):
            let isNews = link.map(parcel.isNews) ?? true
            title(!isNews ? "Nothing new to send" : parcel.fits ? "Ready to send" : "Too big for a text")
            Group {
                if !isNews {
                    Text("“\(parcel.name)” is the same as when you last sent it.")
                } else if parcel.packed.isEmpty {
                    Text("“\(parcel.name)” as it is now. No new files have to go along.")
                } else if parcel.fits {
                    Text("“\(parcel.name)” with \(new(parcel)) in original quality, \(size(parcel)).")
                } else {
                    Text("\(new(parcel, startsSentence: true)) in original quality come to \(size(parcel)), and a text carries about 100 MB. AirDrop it if you’re together, or save it to iCloud Drive and share it from there. After this one only new files go along.")
                }
                if !parcel.leftOut.isEmpty {
                    Text("Can’t go along, because it’s neither on Apple Music nor a file on this iPhone: \(parcel.leftOut.formatted()).")
                }
            }
            .foregroundStyle(.secondary)
        case .sent:
            title("Sent")
            Text("Once \(receiver) opens the file in Load In, the playlist there is the same as yours.")
                .foregroundStyle(.secondary)
        case .short(let shortage):
            title("\(songs(shortage.files + shortage.store)) missing")
            Group {
                if shortage.store > 0 {
                    if shortage.isAllowed {
                        Text("Music didn’t add \(songs(shortage.store)) from Apple Music. To get them all at once, ask for the playlist’s link from Music, open it and tap Add. Then update again.")
                    } else {
                        Text("Load In isn’t allowed to add songs from Apple Music. Open Settings, then Apps, then Load In, and turn on Media & Apple Music. Then update again.")
                    }
                }
                if shortage.files > 0 {
                    Text("\(songs(shortage.files)) didn’t come along. If you were sent more than one file, open them all first. Otherwise ask for the playlist again, with every song.")
                }
            }
            .foregroundStyle(.secondary)
        case .upToDate(let missing):
            title("Up to date")
            Group {
                if missing == 0 {
                    Text("“\(playlist ?? "")” was the same as on the other iPhone already, so nothing was changed.")
                } else {
                    Text("“\(playlist ?? "")” has everything it can have for now. \(songs(missing)) still missing.")
                }
            }
            .foregroundStyle(.secondary)
        case .failed(let error):
            let advice = Advice(error, for: app.adder.job)
            title(advice.title)
            Text(advice.text)
                .foregroundStyle(.secondary)
        }
    }

    private func new(_ parcel: Parcel, startsSentence: Bool = false) -> String {
        let count = parcel.packed.count
        return count == 1 ? "\(startsSentence ? "One" : "one") new song" : "\(count) new songs"
    }

    private func size(_ parcel: Parcel) -> String {
        parcel.size.formatted(.byteCount(style: .file))
    }

    /// Who it goes to.
    private var receiver: String {
        guard let person = link?.person, !person.isEmpty else { return "the other iPhone’s owner" }
        return person
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(Look.stencil(.largeTitle))
            .foregroundStyle(.white)
            .lineLimit(3)
            .minimumScaleFactor(0.7)
    }

    @ViewBuilder
    private var buttons: some View {
        switch app.adder.phase {
        case .running:
            Button {
                app.adder.cancel()
            } label: {
                Text("Cancel").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .disabled(!app.adder.canCancel)
        case .needsRestart:
            main("Try restarting again") { app.adder.restart(device: app.device) }
            other("Close") { app.adder.dismiss() }
        case .nothingNew, .sent, .upToDate:
            main("Done") { app.adder.dismiss() }
        case .packed(let parcel):
            if let link {
                if !parcel.isNews(to: link) {
                    main("Done") { app.adder.dismiss() }
                    other("Send it anyway") { app.text(parcel, for: link) }
                } else {
                    if parcel.fits, Courier.canText {
                        main(link.person.isEmpty ? "Open a text" : "Text \(link.person)") { app.text(parcel, for: link) }
                        other("AirDrop or another app") { app.share(parcel, for: link) }
                    } else {
                        main("AirDrop or another app") { app.share(parcel, for: link) }
                    }
                    other("Close") { app.adder.dismiss() }
                }
            }
        case .short:
            if case .update(let playlist) = app.adder.job {
                main("Try again") { app.start(.update(playlist.id)) }
                other("Update without them") { app.start(.update(playlist.id, anyway: true)) }
            }
            other("Close") { app.adder.dismiss() }
        case .failed(let error):
            switch error.kind {
            case "pairing":
                main("Pair again") { app.pairAgain() }
            case "restart":
                main("Try restarting it from here") { app.adder.restart(device: app.device) }
            default:
                main("Try again") { app.tryAgain() }
            }
            if error.kind == "closed" {
                other("Pair again") { app.pairAgain() }
            }
            ShareLink("Share the log", item: Files.log)
                .buttonStyle(.plain)
                .padding(.vertical, 6)
            other("Close") { app.adder.dismiss() }
        case .idle, .restarting:
            EmptyView()
        }
    }

    private func main(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
    }

    private func other(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
    }
}

/// What to do about each kind of trouble.
struct Advice {
    var title: String
    var text: String

    init(_ error: CoreError, for job: Adder.Job?) {
        switch error.kind {
        case "vpn":
            title = "LocalDevVPN isn’t connected"
            text = "Load In reaches your iPhone through it. If another VPN is on, turn that off first, then try again."
        case "wifi":
            title = "Join a Wi-Fi network"
            text = "iOS closes this door while your iPhone is only on mobile data. Any Wi-Fi will do. So does Airplane Mode, until this is done."
        case "closed":
            title = "Your iPhone didn’t answer"
            text = "Check that you’re on Wi-Fi and that Developer Mode is on. If they are, pair again, which usually wakes it up. A restart also helps."
        case "pairing":
            title = "Pair again"
            text = error.message
        case "restart":
            title = "Restart your iPhone now"
            text = if case .update(let playlist) = job {
                "The connection dropped at the very last step. After the restart “\(playlist.name)” is either up to date, or as it was and you can update it again."
            } else {
                "The connection dropped at the very last step. After the restart either all of the songs are in Music, or none are and you can add them again."
            }
        case "space":
            title = "Not enough storage"
            text = error.message
        default:
            title = "That didn’t work"
            text = error.message
        }
    }
}
