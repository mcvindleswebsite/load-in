import SwiftUI

/// The playlists that are on more than one iPhone.
struct PlaylistsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var app = app
        NavigationStack {
            content
                .navigationTitle("Playlists")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                .navigationDestination(isPresented: $app.isChoosingPlaylist) { PlaylistPicker() }
        }
        .onDisappear { app.isChoosingPlaylist = false }
    }

    @ViewBuilder
    private var content: some View {
        if app.sharing.links.isEmpty && app.sharing.incoming.isEmpty {
            ScrollView {
                NoPlaylists()
                    .padding(.top, 40)
                    .frame(maxWidth: .infinity)
            }
        } else {
            Form {
                ForEach(app.sharing.links) { LinkSection(link: $0) }
                if !app.sharing.incoming.isEmpty {
                    Section("From another iPhone") {
                        ForEach(app.sharing.incoming) { IncomingRow(playlist: $0) }
                    }
                }
                Section {
                    Button(app.sharing.links.isEmpty ? "Share a playlist of your own" : "Share another playlist") {
                        app.start(.choosePlaylist)
                    }
                }
            }
            .listSectionSpacing(16)
        }
    }
}

/// The same thing in two slots, and how to get there.
private struct NoPlaylists: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 28) {
            HStack(spacing: 22) {
                slot
                slot
            }
            .accessibilityHidden(true)
            VStack(spacing: 10) {
                Text("One playlist, two iPhones")
                    .font(Look.stencil(.title))
                Text("Choose a playlist. Whenever you’ve changed it, send it from here, and the copy on the other iPhone becomes the same: songs from Apple Music, your own files and their order.")
                    .foregroundStyle(.secondary)
                Text("The other iPhone needs Load In too, set up like this one.")
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            Button {
                app.start(.choosePlaylist)
            } label: {
                Text("Choose a playlist")
                    .fontWeight(.semibold)
                    .padding(.horizontal, 12)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        }
        .padding(.horizontal, 32)
    }

    private var slot: some View {
        SlotView(part: 0.3, size: 96, line: Look.accent) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.tint)
                .overlay(alignment: .top) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.top, 18)
                }
        }
    }
}

/// A playlist of this iPhone's, and the button that sends it.
private struct LinkSection: View {
    @Environment(AppModel.self) private var app
    var link: PlaylistLink

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(link.name)
                        .font(Look.stencil(.title))
                        .lineLimit(2)
                    Text(sent)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Menu("More", systemImage: "ellipsis") {
                    if !link.sent.isEmpty {
                        Button("Send every song again", systemImage: "arrow.clockwise") {
                            app.sharing.startOver(link.id)
                            app.start(.send(link.id))
                        }
                    }
                    Button("Stop sharing", systemImage: "xmark", role: .destructive) { app.sharing.stop(link.id) }
                }
                .labelStyle(.iconOnly)
                .padding(8)
            }
            Button {
                app.choosePerson(for: link.id)
            } label: {
                LabeledContent("Goes to") {
                    Text(link.person.isEmpty ? "Choose" : link.person)
                        .foregroundStyle(link.person.isEmpty ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        Section {
            Button {
                app.start(.send(link.id))
            } label: {
                Text(link.person.isEmpty ? "Send update" : "Send update to \(link.person)")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } footer: {
            Text("Change the playlist in Music, then send it. New files go along in original quality.")
        }
    }

    private var sent: String {
        guard let date = link.lastSent else { return "Not sent yet" }
        return "Last sent \(date.formatted(date: .abbreviated, time: .shortened))"
    }
}

private struct IncomingRow: View {
    @Environment(AppModel.self) private var app
    var playlist: Incoming

    var body: some View {
        Button {
            app.sheet = .incoming(playlist.id)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                    Text(status)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button("Forget", role: .destructive) { app.sharing.forget(playlist) }
        }
    }

    private var status: String {
        if !playlist.done { return "An update is waiting" }
        return playlist.leftOut.isEmpty ? "Up to date" : "\(songs(playlist.leftOut.count)) missing"
    }
}

/// Which playlist to share. They're in Music's library, so it takes a moment to get them.
private struct PlaylistPicker: View {
    @Environment(AppModel.self) private var app
    @State private var playlists: [ListedPlaylist]?
    @State private var problem: CoreError?
    @State private var attempt = 0

    var body: some View {
        content
            .navigationTitle("Choose a playlist")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: attempt) { await load() }
            .onChange(of: app.device.vpnIsOn) { _, isOn in
                if isOn, problem != nil { attempt += 1 }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let playlists {
            List(playlists) { playlist in
                Button {
                    app.sharing.share(playlist)
                    app.isChoosingPlaylist = false
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                        Text(playlist.files > 0 ? "\(songs(playlist.songs)), \(playlist.files) from files" : songs(playlist.songs))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .overlay {
                if playlists.isEmpty {
                    ContentUnavailableView("No playlists", systemImage: "music.note.list", description: Text("Make one in Music, then come back."))
                }
            }
        } else if let problem {
            let advice = Advice(problem, for: nil)
            ContentUnavailableView {
                Text(advice.title)
            } description: {
                Text(advice.text)
            } actions: {
                Button("Try again") {
                    attempt += 1
                    app.start(.choosePlaylist)
                }
                .buttonStyle(.bordered)
            }
        } else {
            ProgressView("Reading your playlists")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func load() async {
        #if DEBUG
        if Demo.name != nil {
            playlists = Demo.playlists
            return
        }
        #endif
        problem = nil
        var request = app.device.reach
        request["do"] = "playlists"
        // Away from everything else, in case something is started before this is through.
        request["work"] = Files.support.appending(path: "Reading").filePath
        do {
            playlists = try await Core.ask(request)
        } catch {
            problem = (error as? CoreError) ?? CoreError(kind: "other", message: error.localizedDescription)
        }
    }
}

/// A playlist from another iPhone, and the one button that puts it into Music.
struct IncomingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    var playlist: Incoming

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(playlist.name)
                            .font(Look.stencil(size: 52))
                            .lineLimit(3)
                            .minimumScaleFactor(0.6)
                        Text(contents)
                            .foregroundStyle(.secondary)
                    }
                    words
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .navigationTitle("From another iPhone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: act) {
                    Text(action)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
            }
        }
    }

    private var contents: String {
        playlist.files > 0 ? "\(songs(playlist.songs)), \(playlist.files) new from files" : songs(playlist.songs)
    }

    private var isUpToDate: Bool { playlist.done && playlist.leftOut.isEmpty }

    @ViewBuilder
    private var words: some View {
        if isUpToDate {
            Text("This is up to date. When the next update comes, tap its file in Messages.")
        } else if playlist.done {
            MissingSongs(playlist: playlist)
        } else {
            Text("Load In makes this playlist in Music the same as on the other iPhone. Yours restarts at the end, which takes a minute or two.")
            if !app.device.isPaired {
                Text("First, set up this iPhone. That’s once, and takes about two minutes.")
                    .fontWeight(.semibold)
            }
        }
    }

    private var action: String {
        if isUpToDate { return "Done" }
        if !app.device.isPaired { return "Set up your iPhone" }
        return playlist.done ? "Update again" : "Update and restart"
    }

    private func act() {
        if isUpToDate { dismiss() } else { app.start(.update(playlist.id)) }
    }
}

/// What isn't there yet, and how to get it.
private struct MissingSongs: View {
    @Environment(\.openURL) private var openURL
    var playlist: Incoming

    var body: some View {
        let files = playlist.leftOut.filter { $0.store == 0 }
        let store = playlist.leftOut.filter { $0.store > 0 }
        VStack(alignment: .leading, spacing: 24) {
            if !store.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(songs(store.count)) from Apple Music missing")
                        .font(.headline)
                    Text("Tap one to open it in Music, and add it to your library there. For many at once, ask for the playlist’s link from Music and add that. Then update again.")
                    ForEach(store, id: \.self) { song in
                        Button {
                            if let page = song.page { openURL(page) }
                        } label: {
                            HStack {
                                MissingSong(song: song)
                                Spacer()
                                Image(systemName: "arrow.up.forward")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !files.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(songs(files.count)) didn’t come along")
                        .font(.headline)
                    Text("Ask for the playlist again, with every song.")
                    ForEach(files, id: \.self) { MissingSong(song: $0) }
                }
            }
        }
    }
}

private struct MissingSong: View {
    var song: Incoming.Missing

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(song.title)
            Text(song.artist)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

/// "1 song", "12 songs"
func songs(_ count: Int) -> String {
    count == 1 ? "1 song" : "\(count) songs"
}
