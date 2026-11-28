import AppKit
import SwiftUI

/// Dark palette for the Spotify tab (system fonts, no Spotify artwork).
enum SpotifyStyle {
    static let base = Color.black
    static let panel = Color(red: 0.071, green: 0.071, blue: 0.071)
    static let elevated = Color(red: 0.12, green: 0.12, blue: 0.12)
    static let card = Color(red: 0.165, green: 0.165, blue: 0.165)
    static let cardHover = Color(red: 0.22, green: 0.22, blue: 0.22)
    static let subtext = Color(red: 0.70, green: 0.70, blue: 0.70)
    static let green = Color(red: 0.118, green: 0.843, blue: 0.376)
    static let likedGradient = LinearGradient(
        colors: [Color(red: 0.27, green: 0.18, blue: 0.85), Color(red: 0.55, green: 0.75, blue: 0.82)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static func time(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

enum SpotifyRoute: Hashable {
    case home
    case search
    case liked
    case queue
    case playlist(SpotifyWebAPI.Playlist)
}

/// The Spotify tab. Small: a spinning record, the song and Next. Medium: a
/// player with a Search / Queue / Library switcher. Large: a full player
/// with a library rail, home, search and playlists, a now-playing panel and
/// a player bar.
struct SpotifyPlayerView: View {
    @ObservedObject private var spotify = SpotifyModel.shared
    @ObservedObject private var api = SpotifyWebAPI.shared
    @State private var route: SpotifyRoute = .home
    @State private var query = ""
    @State private var listTracks: [SpotifyWebAPI.Track] = []
    @State private var showsVisualizer = false
    @State private var listLoaded = false
    @State private var hoveringCompact = false
    @State private var showsNowPlaying = true
    @FocusState private var searchFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Group {
                if api.clientId.isEmpty || !api.isSignedIn {
                    SpotifyConnectView()
                } else if size.width >= size.height * 1.8 && size.height < 430 {
                    // Wide but short: the bars on their own.
                    SpotifyVisualizerView(close: nil)
                } else if size.width < 260 || size.height < 200 {
                    if showsVisualizer {
                        SpotifyVisualizerRing { showsVisualizer = false }
                    } else {
                        compact(size)
                    }
                } else if showsVisualizer {
                    SpotifyVisualizerView { showsVisualizer = false }
                } else if size.width < 760 || size.height < 430 {
                    medium(size)
                } else {
                    full(size)
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .background(SpotifyStyle.base)
        .foregroundStyle(.white)
        .onAppear {
            spotify.viewerAppeared()
            Task { await api.loadLibrary() }
        }
        .onDisappear { spotify.viewerDisappeared() }
        .task(id: route) { await loadRoute() }
        .task(id: spotify.trackId) { await api.refreshQueue() }
    }

    private func loadRoute() async {
        switch route {
        case .liked:
            listLoaded = false
            listTracks = []
            listTracks = await api.likedTracks()
            listLoaded = true
        case .playlist(let playlist):
            listLoaded = false
            listTracks = []
            listTracks = await api.playlistTracks(playlist)
            listLoaded = true
        case .queue: await api.refreshQueue()
        case .home, .search: break
        }
    }

    // MARK: Small

    private func compact(_ size: CGSize) -> some View {
        let disc = max(40, min(size.width, size.height) * 0.58)
        return VStack(spacing: 6) {
            VinylDisc(artworkURL: spotify.artworkURL, spinning: spotify.status == .playing)
                .frame(width: disc, height: disc)
            Text(spotify.track.isEmpty ? "—" : spotify.track).font(.caption.bold()).lineLimit(1)
            HStack(spacing: 14) {
                Button(action: spotify.playPause) { Image(systemName: spotify.status == .playing ? "pause.fill" : "play.fill") }
                Button(action: spotify.next) { Image(systemName: "forward.end.fill") }
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if hoveringCompact { visualizerButton.padding(6) }
        }
        .onHover { hoveringCompact = $0 }
    }

    private var visualizerButton: some View {
        Button { showsVisualizer = true } label: {
            Image(systemName: "waveform").foregroundStyle(SpotifyStyle.subtext)
        }
        .buttonStyle(.plain)
        .help(String(localized: "spotify.visualizer.open", defaultValue: "Visualizer"))
    }

    // MARK: Medium

    private enum MediumTab: Hashable { case search, queue, library }
    @State private var mediumTab: MediumTab = .queue

    private func medium(_ size: CGSize) -> some View {
        let art = min(size.width * 0.32, size.height * 0.36, 160)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SpotifyArtwork(url: spotify.artworkURL, corner: 6).frame(width: art, height: art)
                VStack(alignment: .leading, spacing: 4) {
                    Text(spotify.track.isEmpty ? String(localized: "spotify.nothingPlaying", defaultValue: "Nothing playing") : spotify.track)
                        .font(.system(size: 16, weight: .bold)).lineLimit(2)
                    Text(spotify.artist).font(.system(size: 12)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
                    HStack(spacing: 14) {
                        likeButton
                        visualizerButton
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            SpotifyTransport(spotify: spotify, compactControls: true)
            if size.height >= 360 {
                Picker("", selection: $mediumTab) {
                    Text(String(localized: "spotify.tab.search", defaultValue: "Search")).tag(MediumTab.search)
                    Text(String(localized: "spotify.tab.queue", defaultValue: "Queue")).tag(MediumTab.queue)
                    Text(String(localized: "spotify.tab.library", defaultValue: "Library")).tag(MediumTab.library)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                switch mediumTab {
                case .search:
                    searchField
                    if query.isEmpty || api.searchResults.isEmpty {
                        ScrollView { recentSearchList }
                    } else {
                        trackList(api.searchResults, numbered: false) { index in spotify.play(uris: api.searchResults.map(\.uri), startingAt: index) }
                    }
                case .queue:
                    trackList(api.queue, numbered: false) { index in spotify.play(uri: api.queue[index].uri) }
                case .library:
                    if api.needsLibraryConsent { reconnectBanner }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(api.playlists) { playlist in
                                SpotifyPlaylistRow(playlist: playlist) { spotify.play(context: playlist.uri) }
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
    }

    // MARK: Large

    private func full(_ size: CGSize) -> some View {
        VStack(spacing: 8) {
            topBar
            HStack(spacing: 8) {
                libraryRail.frame(width: 72)
                mainPanel
                if size.width >= 940 && showsNowPlaying {
                    nowPlayingPanel.frame(width: 290)
                }
            }
            playerBar(width: size.width).frame(height: 76)
        }
        .padding(8)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Spacer()
            Button { route = .home } label: {
                Image(systemName: route == .home ? "house.fill" : "house")
                    .font(.system(size: 16))
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(SpotifyStyle.elevated))
            }
            .buttonStyle(.plain)
            .help(String(localized: "spotify.home", defaultValue: "Home"))
            searchField.frame(maxWidth: 440)
            Spacer()
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(SpotifyStyle.subtext)
            TextField(String(localized: "spotify.searchPrompt", defaultValue: "What do you want to play?"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($searchFocused)
                .onSubmit { runSearch(query) }
                .onChange(of: searchFocused) { _, focused in
                    if focused {
                        route = .search
                        mediumTab = .search
                    }
                }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(Capsule().fill(SpotifyStyle.elevated))
    }

    private var libraryRail: some View {
        ScrollView {
            VStack(spacing: 10) {
                Button { route = .liked } label: {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(SpotifyStyle.likedGradient)
                        .frame(width: 48, height: 48)
                        .overlay(Image(systemName: "heart.fill").foregroundStyle(.white))
                        .overlay(selectionRing(route == .liked))
                }
                .buttonStyle(.plain)
                .help(String(localized: "spotify.liked", defaultValue: "Liked Songs"))
                ForEach(api.playlists) { playlist in
                    Button { route = .playlist(playlist) } label: {
                        SpotifyArtwork(url: playlist.imageURL, corner: 4)
                            .frame(width: 48, height: 48)
                            .overlay(selectionRing(route == .playlist(playlist)))
                    }
                    .buttonStyle(.plain)
                    .help(playlist.name)
                }
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(SpotifyStyle.panel))
    }

    private func selectionRing(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 4).strokeBorder(selected ? Color.white.opacity(0.8) : .clear, lineWidth: 2)
    }

    private var mainPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if api.needsLibraryConsent { reconnectBanner }
                switch route {
                case .home: home
                case .search: searchResults
                case .liked:
                    listHeader(title: String(localized: "spotify.liked", defaultValue: "Liked Songs"),
                               subtitle: String(format: String(localized: "spotify.songCount", defaultValue: "%d songs"), listTracks.count),
                               art: AnyView(RoundedRectangle(cornerRadius: 6).fill(SpotifyStyle.likedGradient)
                                   .overlay(Image(systemName: "heart.fill").font(.system(size: 40)))),
                               play: { spotify.play(uris: listTracks.map(\.uri), startingAt: 0) })
                    trackRows(listTracks) { index in spotify.play(uris: listTracks.map(\.uri), startingAt: index) }
                case .playlist(let playlist):
                    listHeader(title: playlist.name,
                               subtitle: [playlist.owner, String(format: String(localized: "spotify.songCount", defaultValue: "%d songs"), playlist.trackCount)]
                                   .filter { !$0.isEmpty }.joined(separator: " • "),
                               art: AnyView(SpotifyArtwork(url: playlist.imageURL, corner: 6)),
                               play: { spotify.play(context: playlist.uri) })
                    trackRows(listTracks) { index in spotify.play(context: playlist.uri, from: listTracks[index].uri) }
                    if listLoaded && listTracks.isEmpty {
                        Text(String(localized: "spotify.playlist.hiddenTracks", defaultValue: "Spotify only lists the songs in playlists you own or collaborate on. Press play to listen to this one."))
                            .font(.system(size: 13))
                            .foregroundStyle(SpotifyStyle.subtext)
                    }
                case .queue: queueContent
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(SpotifyStyle.panel))
    }

    private var reconnectBanner: some View {
        HStack {
            Text(String(localized: "spotify.reconnect", defaultValue: "Reconnect Spotify once to see your playlists, liked songs and recent plays."))
                .font(.system(size: 12))
            Spacer()
            Button(String(localized: "spotify.reconnect.button", defaultValue: "Reconnect"), action: api.signIn)
                .buttonStyle(SpotifyPillButtonStyle())
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(SpotifyStyle.card))
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !api.recent.isEmpty {
                Text(String(localized: "spotify.jumpBackIn", defaultValue: "Jump back in")).font(.system(size: 22, weight: .bold))
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(Array(api.recent.prefix(8).enumerated()), id: \.element.id) { index, track in
                        SpotifyShortcutTile(title: track.name, imageURL: track.imageURL) {
                            spotify.play(uris: api.recent.map(\.uri), startingAt: index)
                        }
                    }
                }
            }
            if !api.playlists.isEmpty {
                Text(String(localized: "spotify.yourPlaylists", defaultValue: "Your playlists")).font(.system(size: 22, weight: .bold))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(api.playlists) { playlist in
                            SpotifyPlaylistCard(playlist: playlist, open: { route = .playlist(playlist) }, play: { spotify.play(context: playlist.uri) })
                        }
                    }
                }
            }
            if api.recent.isEmpty && api.playlists.isEmpty && !api.needsLibraryConsent {
                Text(String(localized: "spotify.homeEmpty", defaultValue: "Search for something to play."))
                    .foregroundStyle(SpotifyStyle.subtext)
            }
        }
    }

    private var searchResults: some View {
        VStack(alignment: .leading, spacing: 12) {
            if query.isEmpty || api.searchResults.isEmpty {
                recentSearchList
            } else {
                Text(String(format: String(localized: "spotify.resultsFor", defaultValue: "Results for “%@”"), query))
                    .font(.system(size: 22, weight: .bold))
                trackRows(api.searchResults, showsQueueButton: true) { index in
                    spotify.play(uris: api.searchResults.map(\.uri), startingAt: index)
                }
            }
        }
    }

    private func runSearch(_ text: String) {
        query = text
        route = .search
        mediumTab = .search
        Task { await api.search(text) }
    }

    private var recentSearchList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "spotify.recentSearches", defaultValue: "Recent searches"))
                .font(.system(size: 18, weight: .bold))
                .padding(.bottom, 4)
            if api.recentSearches.isEmpty {
                Text(String(localized: "spotify.recentSearches.empty", defaultValue: "Your searches will show up here."))
                    .font(.system(size: 13))
                    .foregroundStyle(SpotifyStyle.subtext)
            }
            ForEach(api.recentSearches, id: \.self) { text in
                SpotifyRecentSearchRow(text: text, run: { runSearch(text) }, remove: { api.forgetSearch(text) })
            }
        }
    }

    private var queueContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "spotify.queue", defaultValue: "Queue")).font(.system(size: 22, weight: .bold))
            if !spotify.track.isEmpty {
                Text(String(localized: "spotify.nowPlaying", defaultValue: "Now playing")).font(.system(size: 14, weight: .bold)).foregroundStyle(SpotifyStyle.subtext)
                HStack(spacing: 12) {
                    SpotifyArtwork(url: spotify.artworkURL, corner: 4).frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(spotify.track).foregroundStyle(SpotifyStyle.green).lineLimit(1)
                        Text(spotify.artist).font(.system(size: 12)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
                    }
                }
            }
            Text(String(localized: "spotify.nextUp", defaultValue: "Next up")).font(.system(size: 14, weight: .bold)).foregroundStyle(SpotifyStyle.subtext)
            trackRows(api.queue) { index in spotify.play(uri: api.queue[index].uri) }
        }
    }

    private func listHeader(title: String, subtitle: String, art: AnyView, play: @escaping () -> Void) -> some View {
        HStack(alignment: .bottom, spacing: 18) {
            art.frame(width: 132, height: 132).shadow(radius: 12)
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "spotify.playlist", defaultValue: "Playlist")).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 30, weight: .black)).lineLimit(2)
                Text(subtitle).font(.system(size: 12)).foregroundStyle(SpotifyStyle.subtext)
                Button(action: play) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.black)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(SpotifyStyle.green))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
    }

    private func trackRows(_ tracks: [SpotifyWebAPI.Track], showsQueueButton: Bool = false, play: @escaping (Int) -> Void) -> some View {
        LazyVStack(spacing: 2) {
            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                SpotifyTrackRow(
                    index: index + 1,
                    track: track,
                    isCurrent: track.id == spotify.trackId,
                    showsAlbum: true,
                    showsQueueButton: showsQueueButton,
                    play: { play(index) },
                    queue: { Task { await api.addToQueue(track) } }
                )
            }
        }
    }

    private func trackList(_ tracks: [SpotifyWebAPI.Track], numbered: Bool, play: @escaping (Int) -> Void) -> some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    SpotifyTrackRow(
                        index: numbered ? index + 1 : nil,
                        track: track,
                        isCurrent: track.id == spotify.trackId,
                        showsAlbum: false,
                        showsQueueButton: true,
                        play: { play(index) },
                        queue: { Task { await api.addToQueue(track) } }
                    )
                }
            }
        }
    }

    private var nowPlayingPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(spotify.track.isEmpty ? String(localized: "spotify.nowPlaying", defaultValue: "Now playing") : spotify.track)
                    .font(.system(size: 15, weight: .bold)).lineLimit(1)
                SpotifyArtwork(url: spotify.artworkURL, corner: 8).aspectRatio(1, contentMode: .fit)
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(spotify.track).font(.system(size: 22, weight: .bold)).lineLimit(2)
                        Text(spotify.artist).font(.system(size: 14)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
                    }
                    Spacer()
                    likeButton
                }
                if !api.queue.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(String(localized: "spotify.nextInQueue", defaultValue: "Next in queue")).font(.system(size: 14, weight: .bold))
                            Spacer()
                            Button(String(localized: "spotify.openQueue", defaultValue: "Open queue")) { route = .queue }
                                .buttonStyle(.plain)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(SpotifyStyle.subtext)
                        }
                        ForEach(Array(api.queue.prefix(4).enumerated()), id: \.offset) { _, track in
                            HStack(spacing: 10) {
                                SpotifyArtwork(url: track.imageURL, corner: 4).frame(width: 40, height: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.name).font(.system(size: 13)).lineLimit(1)
                                    Text(track.artists).font(.system(size: 11)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8).fill(SpotifyStyle.elevated))
                }
            }
            .padding(14)
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(SpotifyStyle.panel))
    }

    private var likeButton: some View {
        Button(action: spotify.toggleLike) {
            Image(systemName: spotify.isLiked ? "checkmark.circle.fill" : "plus.circle")
                .font(.system(size: 18))
                .foregroundStyle(spotify.isLiked ? SpotifyStyle.green : SpotifyStyle.subtext)
        }
        .buttonStyle(.plain)
        .help(spotify.isLiked
              ? String(localized: "spotify.unlike", defaultValue: "Remove from Liked Songs")
              : String(localized: "spotify.like", defaultValue: "Save to Liked Songs"))
        .disabled(spotify.trackId == nil)
    }

    /// Side columns shrink with the window; volume hides below 900pt so the
    /// transport keeps room for its buttons.
    private func playerBar(width: CGFloat) -> some View {
        let showsVolume = width >= 900
        return HStack(spacing: 12) {
            HStack(spacing: 12) {
                SpotifyArtwork(url: spotify.artworkURL, corner: 4).frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(spotify.track).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(spotify.artist).font(.system(size: 12)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
                }
                likeButton
            }
            .frame(width: min(280, width * 0.28), alignment: .leading)
            SpotifyTransport(spotify: spotify, compactControls: false).frame(maxWidth: 620)
            HStack(spacing: 14) {
                visualizerButton
                Button { route = route == .queue ? .home : .queue } label: {
                    Image(systemName: "list.bullet").foregroundStyle(route == .queue ? SpotifyStyle.green : SpotifyStyle.subtext)
                }
                .help(String(localized: "spotify.queue", defaultValue: "Queue"))
                Button { showsNowPlaying.toggle() } label: {
                    Image(systemName: "rectangle.righthalf.inset.filled")
                        .foregroundStyle(showsNowPlaying ? SpotifyStyle.green : SpotifyStyle.subtext)
                }
                .help(String(localized: "spotify.nowPlayingView", defaultValue: "Now playing view"))
                if showsVolume {
                    Image(systemName: "speaker.wave.2.fill").foregroundStyle(SpotifyStyle.subtext)
                    SpotifyScrubber(value: spotify.volume / 100) { spotify.setVolume($0 * 100) }
                        .frame(width: 96)
                }
            }
            .buttonStyle(.plain)
            .frame(width: showsVolume ? 250 : 96, alignment: .trailing)
        }
        .padding(.horizontal, 8)
    }
}

/// Shuffle, previous, play/pause, next, repeat, then a seekable progress bar.
private struct SpotifyTransport: View {
    @ObservedObject var spotify: SpotifyModel
    let compactControls: Bool

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: compactControls ? 18 : 22) {
                Button(action: spotify.toggleShuffle) {
                    Image(systemName: "shuffle").foregroundStyle(spotify.shuffling ? SpotifyStyle.green : SpotifyStyle.subtext)
                }
                Button(action: spotify.previous) { Image(systemName: "backward.end.fill").foregroundStyle(SpotifyStyle.subtext) }
                Button(action: spotify.playPause) {
                    Image(systemName: spotify.status == .playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.black)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(.white))
                }
                Button(action: spotify.next) { Image(systemName: "forward.end.fill").foregroundStyle(SpotifyStyle.subtext) }
                Button(action: spotify.toggleRepeat) {
                    Image(systemName: "repeat").foregroundStyle(spotify.repeating ? SpotifyStyle.green : SpotifyStyle.subtext)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 15))
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = spotify.status == .playing ? context.date.timeIntervalSince(spotify.positionReadAt) : 0
                let current = min(spotify.position + elapsed, spotify.duration)
                HStack(spacing: 8) {
                    Text(SpotifyStyle.time(current)).frame(width: 36, alignment: .trailing)
                    SpotifyScrubber(value: spotify.duration > 0 ? current / spotify.duration : 0) { fraction in
                        spotify.seek(to: fraction * spotify.duration)
                    }
                    Text(SpotifyStyle.time(spotify.duration)).frame(width: 36, alignment: .leading)
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(SpotifyStyle.subtext)
            }
        }
    }
}

/// A thin bar that brightens on hover and reports the fraction where a drag ends.
private struct SpotifyScrubber: View {
    let value: Double
    let commit: (Double) -> Void
    @State private var hovering = false
    @State private var dragValue: Double?

    var body: some View {
        GeometryReader { geometry in
            let shown = min(max(dragValue ?? value, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.3)).frame(height: 4)
                Capsule().fill(hovering || dragValue != nil ? SpotifyStyle.green : .white)
                    .frame(width: geometry.size.width * shown, height: 4)
                if hovering || dragValue != nil {
                    Circle().fill(.white).frame(width: 12, height: 12)
                        .offset(x: geometry.size.width * shown - 6)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { dragValue = min(max($0.location.x / max(geometry.size.width, 1), 0), 1) }
                .onEnded { _ in
                    if let dragValue { commit(dragValue) }
                    dragValue = nil
                })
        }
        .frame(height: 12)
        .onHover { hovering = $0 }
    }
}

/// Square cover art with a quiet placeholder.
struct SpotifyArtwork: View {
    let url: URL?
    let corner: CGFloat

    var body: some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            SpotifyStyle.card.overlay(Image(systemName: "music.note").foregroundStyle(SpotifyStyle.subtext))
        }
        .clipShape(RoundedRectangle(cornerRadius: corner))
    }
}

/// Home's two-column shortcut: cover on the left, bold title, lighter on hover.
private struct SpotifyShortcutTile: View {
    let title: String
    let imageURL: URL?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SpotifyArtwork(url: imageURL, corner: 4).frame(width: 52, height: 52)
                Text(title).font(.system(size: 14, weight: .bold)).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if hovering {
                    Image(systemName: "play.fill")
                        .foregroundStyle(.black)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(SpotifyStyle.green))
                        .padding(.trailing, 8)
                }
            }
            .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? SpotifyStyle.cardHover : SpotifyStyle.card))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A playlist card: cover, name and owner; a green play button on hover.
private struct SpotifyPlaylistCard: View {
    let playlist: SpotifyWebAPI.Playlist
    let open: () -> Void
    let play: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SpotifyArtwork(url: playlist.imageURL, corner: 6)
                .frame(width: 150, height: 150)
                .overlay(alignment: .bottomTrailing) {
                    if hovering {
                        Button(action: play) {
                            Image(systemName: "play.fill")
                                .foregroundStyle(.black)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(SpotifyStyle.green))
                                .shadow(radius: 6)
                        }
                        .buttonStyle(.plain)
                        .padding(8)
                    }
                }
            Text(playlist.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(playlist.owner).font(.system(size: 12)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
        }
        .frame(width: 166, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(hovering ? SpotifyStyle.elevated : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovering = $0 }
    }
}

/// A past search: click to run it again, x (on hover) to forget it.
private struct SpotifyRecentSearchRow: View {
    let text: String
    let run: () -> Void
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(SpotifyStyle.subtext)
            Text(text).font(.system(size: 14)).lineLimit(1)
            Spacer()
            if hovering {
                Button(action: remove) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(SpotifyStyle.subtext)
                    .help(String(localized: "spotify.recentSearches.remove", defaultValue: "Remove from recent searches"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? Color.white.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: run)
        .onHover { hovering = $0 }
    }
}

/// A playlist line for the medium layout's Library tab.
private struct SpotifyPlaylistRow: View {
    let playlist: SpotifyWebAPI.Playlist
    let play: () -> Void

    var body: some View {
        Button(action: play) {
            HStack(spacing: 10) {
                SpotifyArtwork(url: playlist.imageURL, corner: 4).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name).font(.system(size: 13)).lineLimit(1)
                    Text(playlist.owner).font(.system(size: 11)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A track line: number (play icon on hover), cover, title and artist, album,
/// add-to-queue on hover, duration. Click plays it.
private struct SpotifyTrackRow: View {
    let index: Int?
    let track: SpotifyWebAPI.Track
    let isCurrent: Bool
    let showsAlbum: Bool
    let showsQueueButton: Bool
    let play: () -> Void
    let queue: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            if let index {
                Group {
                    if hovering { Image(systemName: "play.fill").font(.system(size: 11)) } else { Text("\(index)") }
                }
                .frame(width: 22)
                .foregroundStyle(isCurrent ? SpotifyStyle.green : SpotifyStyle.subtext)
            }
            SpotifyArtwork(url: track.imageURL, corner: 4).frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name).font(.system(size: 14)).foregroundStyle(isCurrent ? SpotifyStyle.green : .white).lineLimit(1)
                Text(track.artists).font(.system(size: 12)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
            }
            Spacer(minLength: 8)
            if showsAlbum {
                Text(track.album).font(.system(size: 12)).foregroundStyle(SpotifyStyle.subtext).lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)
            }
            if showsQueueButton && hovering {
                Button(action: queue) { Image(systemName: "text.badge.plus") }
                    .buttonStyle(.plain)
                    .foregroundStyle(SpotifyStyle.subtext)
                    .help(String(localized: "spotify.addToQueue", defaultValue: "Add to queue"))
            }
            Text(SpotifyStyle.time(Double(track.durationMs) / 1000))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(SpotifyStyle.subtext)
                .frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? Color.white.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: play)
        .onHover { hovering = $0 }
    }
}

/// A white pill button.
private struct SpotifyPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(Capsule().fill(.white))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

/// Client ID entry and Connect, shown until the account is signed in.
private struct SpotifyConnectView: View {
    @ObservedObject private var api = SpotifyWebAPI.shared
    @State private var draftClientId = ""

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.list").font(.system(size: 34)).foregroundStyle(SpotifyStyle.green)
            Text(String(localized: "spotify.connect.title", defaultValue: "Connect Spotify")).font(.system(size: 20, weight: .bold))
            if api.clientId.isEmpty {
                Text(String(localized: "spotify.connect.setup", defaultValue: "Paste your Spotify app's Client ID. Its redirect URI must be cmux-spotify://callback."))
                    .font(.system(size: 12))
                    .foregroundStyle(SpotifyStyle.subtext)
                    .multilineTextAlignment(.center)
                HStack {
                    TextField(String(localized: "spotify.connect.clientId", defaultValue: "Client ID"), text: $draftClientId)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 280)
                    Button(String(localized: "spotify.connect.save", defaultValue: "Save & Connect")) {
                        api.clientId = draftClientId.trimmingCharacters(in: .whitespacesAndNewlines)
                        api.signIn()
                    }
                    .buttonStyle(SpotifyPillButtonStyle())
                    .disabled(draftClientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Text(String(localized: "spotify.connect.body", defaultValue: "Sign in once in your browser. Workmaxxing keeps you signed in."))
                    .font(.system(size: 12))
                    .foregroundStyle(SpotifyStyle.subtext)
                Button(String(localized: "spotify.connect.button", defaultValue: "Connect Spotify Account"), action: api.signIn)
                    .buttonStyle(SpotifyPillButtonStyle())
            }
            if let error = api.lastError {
                Text(error).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center).lineLimit(3)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
