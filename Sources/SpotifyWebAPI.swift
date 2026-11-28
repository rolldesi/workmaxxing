import AppKit
import CryptoKit
import Foundation
import Security
import SwiftUI

/// Spotify Web API for search and the queue (adding to the queue needs Premium).
/// Sign-in is OAuth with PKCE against the user's own developer app, so no
/// client secret exists; the refresh token lives in the Keychain.
@MainActor
final class SpotifyWebAPI: NSObject, ObservableObject {
    static let shared = SpotifyWebAPI()
    static let callbackScheme = "cmux-spotify"
    static let redirectURI = "cmux-spotify://callback"
    private static let clientIdKey = "cmuxFork.spotify.clientId"
    /// Sign-in trace: one line per step in ~/Library/Application Support/Workmaxxing/spotify-trace.log.
    // ponytail: unbounded append; a sign-in writes a handful of lines.
    static func trace(_ line: String) {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Workmaxxing", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("spotify-trace.log")
        let data = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }
    /// Library scopes added for the full player; older sign-ins lack them.
    static let libraryScopes: Set<String> = [
        "playlist-read-private", "playlist-read-collaborative",
        "user-library-read", "user-library-modify", "user-read-recently-played",
    ]
    private static let scopes = (["user-read-playback-state", "user-modify-playback-state", "user-read-currently-playing"]
        + libraryScopes.sorted()).joined(separator: " ")
    private static let grantedScopesKey = "cmuxFork.spotify.grantedScopes"
    private static let recentSearchesKey = "cmuxFork.spotify.recentSearches"

    struct Track: Identifiable, Hashable {
        let id: String
        let uri: String
        let name: String
        let artists: String
        let album: String
        let imageURL: URL?
        let largeImageURL: URL?
        let durationMs: Int
    }

    struct Playlist: Identifiable, Hashable {
        let id: String
        let uri: String
        let name: String
        let owner: String
        let imageURL: URL?
        let trackCount: Int
    }

    @Published var clientId: String {
        didSet { UserDefaults.standard.set(clientId, forKey: Self.clientIdKey) }
    }
    @Published private(set) var isSignedIn: Bool
    @Published private(set) var searchResults: [Track] = []
    /// Searches made here, newest first. Spotify's API doesn't expose the app's own history.
    @Published private(set) var recentSearches: [String] = []
    @Published private(set) var queue: [Track] = []
    @Published private(set) var playlists: [Playlist] = []
    @Published private(set) var recent: [Track] = []
    @Published private(set) var grantedScopes: Set<String>
    @Published private(set) var lastError: String?

    /// True when this sign-in predates the library scopes; Connect again to add them.
    var needsLibraryConsent: Bool { !Self.libraryScopes.isSubset(of: grantedScopes) }

    private var accessToken: String?
    private var accessTokenExpiry = Date.distantPast
    /// The PKCE verifier and state of the sign-in waiting for its browser callback.
    private var pendingSignIn: (verifier: String, state: String)?

    override init() {
        clientId = UserDefaults.standard.string(forKey: Self.clientIdKey) ?? ""
        isSignedIn = SpotifyKeychain.readRefreshToken() != nil
        grantedScopes = Set(UserDefaults.standard.stringArray(forKey: Self.grantedScopesKey) ?? [])
        recentSearches = UserDefaults.standard.stringArray(forKey: Self.recentSearchesKey) ?? []
        super.init()
    }

    // MARK: Sign-in

    func signIn() {
        let trimmedClientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientId.isEmpty else { return }
        let verifier = Self.randomURLSafeString(byteCount: 64)
        let state = Self.randomURLSafeString(byteCount: 16)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var components = URLComponents(string: "https://accounts.spotify.com/authorize")
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: trimmedClientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "state", value: state),
        ]
        guard let url = components?.url else { return }
        // Sign in in the default browser; Spotify redirects to cmux-spotify://callback,
        // which macOS hands back to this app (AppDelegate.application(_:open:)).
        pendingSignIn = (verifier, state)
        Self.trace("signIn: opening browser for authorize (redirect \(Self.redirectURI))")
        if !NSWorkspace.shared.open(url) {
            Self.trace("signIn: NSWorkspace.open failed")
            pendingSignIn = nil
            lastError = String(localized: "spotify.api.browserFailed", defaultValue: "Couldn't open the browser for Spotify sign-in.")
        }
    }

    /// Finishes a browser sign-in from its cmux-spotify://callback URL.
    func handleCallback(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        Self.trace("callback: received, keys=\(items.map(\.name).joined(separator: ",")) pending=\(self.pendingSignIn != nil)")
        guard let pending = pendingSignIn,
              items.first(where: { $0.name == "state" })?.value == pending.state else {
            lastError = String(localized: "spotify.api.staleCallback", defaultValue: "That Spotify sign-in link is stale. Click Connect again.")
            return
        }
        pendingSignIn = nil
        guard let code = items.first(where: { $0.name == "code" })?.value else {
            lastError = items.first(where: { $0.name == "error" })?.value
                ?? String(localized: "spotify.api.signInCancelled", defaultValue: "Spotify sign-in was cancelled.")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        Task { await exchange(code: code, verifier: pending.verifier) }
    }

    func signOut() {
        SpotifyKeychain.deleteRefreshToken()
        accessToken = nil
        isSignedIn = false
        searchResults = []
        queue = []
    }

    private func exchange(code: String, verifier: String) async {
        await requestToken([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientId.trimmingCharacters(in: .whitespacesAndNewlines),
            "code_verifier": verifier,
        ])
    }

    private func requestToken(_ form: [String: String]) async {
        guard let url = URL(string: "https://accounts.spotify.com/api/token") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = Data((body.percentEncodedQuery ?? "").utf8)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            Self.trace("token: \(form["grant_type"] ?? "?") -> HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = json["access_token"] as? String else {
                lastError = Self.errorMessage(data) ?? String(localized: "spotify.api.tokenFailed", defaultValue: "Spotify sign-in failed.")
                Self.trace("token: failed: \(self.lastError ?? "")")
                if form["grant_type"] == "refresh_token" { signOut() }
                return
            }
            accessToken = token
            accessTokenExpiry = Date().addingTimeInterval((json["expires_in"] as? Double) ?? 3600)
            if let refresh = json["refresh_token"] as? String { SpotifyKeychain.writeRefreshToken(refresh) }
            if let scope = json["scope"] as? String {
                grantedScopes = Set(scope.split(separator: " ").map(String.init))
                UserDefaults.standard.set(Array(grantedScopes), forKey: Self.grantedScopesKey)
            }
            let wasSignedIn = isSignedIn
            isSignedIn = true
            lastError = nil
            if !wasSignedIn {
                SpotifyModel.shared.refresh()
                Task { await loadLibrary() }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func validAccessToken() async -> String? {
        if let accessToken, accessTokenExpiry > Date().addingTimeInterval(60) { return accessToken }
        guard let refresh = SpotifyKeychain.readRefreshToken() else {
            isSignedIn = false
            return nil
        }
        await requestToken([
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": clientId.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        return accessToken
    }

    // MARK: Search and queue

    func search(_ text: String) async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { searchResults = []; return }
        rememberSearch(query)
        guard let data = await call("GET", "/search", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "type", value: "track"),
            URLQueryItem(name: "limit", value: "10"),
        ]) else { return }
        let page = try? JSONDecoder().decode(SearchJSON.self, from: data)
        searchResults = page?.tracks.items.compactMap(\.track) ?? []
    }

    func forgetSearch(_ text: String) {
        recentSearches.removeAll { $0 == text }
        UserDefaults.standard.set(recentSearches, forKey: Self.recentSearchesKey)
    }

    private func rememberSearch(_ query: String) {
        recentSearches.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        recentSearches = Array(([query] + recentSearches).prefix(10))
        UserDefaults.standard.set(recentSearches, forKey: Self.recentSearchesKey)
    }

    func refreshQueue() async {
        guard let data = await call("GET", "/me/player/queue") else { return }
        let page = try? JSONDecoder().decode(QueueJSON.self, from: data)
        queue = page?.queue.compactMap(\.track) ?? []
    }

    /// Appends to the playing queue (Spotify allows this for Premium only).
    func addToQueue(_ track: Track) async {
        _ = await call("POST", "/me/player/queue", query: [URLQueryItem(name: "uri", value: track.uri)])
        await refreshQueue()
    }

    // MARK: Library

    /// The user's playlists and recently played tracks, for the full player.
    func loadLibrary() async {
        guard isSignedIn, !needsLibraryConsent else { return }
        if let data = await call("GET", "/me/playlists", query: [URLQueryItem(name: "limit", value: "50")]),
           let page = try? JSONDecoder().decode(PlaylistsJSON.self, from: data) {
            playlists = page.items.compactMap { $0?.playlist }
        }
        if let data = await call("GET", "/me/player/recently-played", query: [URLQueryItem(name: "limit", value: "40")]),
           let page = try? JSONDecoder().decode(ItemsJSON.self, from: data) {
            var seen = Set<String>()
            recent = page.items.compactMap { $0.track?.track }.filter { seen.insert($0.id).inserted }
        }
    }

    func playlistTracks(_ playlist: Playlist) async -> [Track] {
        guard let data = await call("GET", "/playlists/\(playlist.id)/items", query: [URLQueryItem(name: "limit", value: "100")]),
              let page = try? JSONDecoder().decode(ItemsJSON.self, from: data) else { return [] }
        return page.items.compactMap { $0.entry?.track }
    }

    func likedTracks() async -> [Track] {
        guard let data = await call("GET", "/me/tracks", query: [URLQueryItem(name: "limit", value: "50")]),
              let page = try? JSONDecoder().decode(ItemsJSON.self, from: data) else { return [] }
        return page.items.compactMap { $0.entry?.track }
    }

    func isLiked(trackId: String) async -> Bool {
        guard let data = await call("GET", "/me/library/contains", query: [URLQueryItem(name: "uris", value: "spotify:track:\(trackId)")]),
              let flags = try? JSONDecoder().decode([Bool].self, from: data) else { return false }
        return flags.first ?? false
    }

    func setLiked(trackId: String, _ liked: Bool) async {
        _ = await call(liked ? "PUT" : "DELETE", "/me/library", query: [URLQueryItem(name: "uris", value: "spotify:track:\(trackId)")])
    }

    // MARK: Playback

    struct PlaybackState {
        struct Item {
            let id: String?
            let uri: String
            let name: String
            let artists: String
            let imageURL: URL?
            let durationMs: Int
        }
        let isPlaying: Bool
        let progressMs: Int
        let shuffle: Bool
        let repeatMode: String
        let volume: Int?
        let item: Item?
    }

    /// What is playing on the user's account; `.some(nil)` when no device is
    /// active, nil when the request failed.
    func playbackState() async -> PlaybackState?? {
        guard let data = await call("GET", "/me/player") else { return nil }
        guard !data.isEmpty, let player = try? JSONDecoder().decode(PlayerJSON.self, from: data) else { return .some(nil) }
        let item = player.item.map { json in
            PlaybackState.Item(
                id: json.id,
                uri: json.uri,
                name: json.name,
                artists: (json.artists ?? []).map(\.name).joined(separator: ", "),
                imageURL: (json.album?.images?.first?.url ?? json.images?.first?.url).flatMap(URL.init(string:)),
                durationMs: json.duration_ms ?? 0
            )
        }
        return .some(PlaybackState(
            isPlaying: player.is_playing,
            progressMs: player.progress_ms ?? 0,
            shuffle: player.shuffle_state ?? false,
            repeatMode: player.repeat_state ?? "off",
            volume: player.device?.volume_percent,
            item: item
        ))
    }

    /// A `/me/player` command (play, pause, next, shuffle…); true when accepted.
    @discardableResult
    func player(_ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil) async -> Bool {
        await call(
            method,
            "/me/player" + path,
            query: query.map { URLQueryItem(name: $0.key, value: $0.value) },
            body: body
        ) != nil
    }

    /// The active Connect device, else a computer (this Mac's Spotify), else any.
    func playbackDevice() async -> String? {
        guard let data = await call("GET", "/me/player/devices"),
              let page = try? JSONDecoder().decode(DevicesJSON.self, from: data) else { return nil }
        let devices = page.devices.filter { $0.id != nil && $0.is_restricted != true }
        return (devices.first { $0.is_active } ?? devices.first { $0.type == "Computer" } ?? devices.first)?.id
    }

    private func call(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) async -> Data? {
        guard let token = await validAccessToken() else { return nil }
        var components = URLComponents(string: "https://api.spotify.com/v1" + path)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if method != "GET" {
            // Spotify rejects bodiless PUT/POST without a length.
            request.httpBody = Data()
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                Self.trace("api: \(method) \(path) -> HTTP \(status) \(Self.errorMessage(data) ?? "")")
                lastError = Self.errorMessage(data)
                    ?? String(format: String(localized: "spotify.api.httpError", defaultValue: "Spotify returned error %d."), status)
                return nil
            }
            lastError = nil
            return data
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: Helpers

    private static func errorMessage(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = json["error"] as? [String: Any] { return error["message"] as? String }
        return json["error_description"] as? String ?? json["error"] as? String
    }

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private struct TrackJSON: Decodable {
        struct Named: Decodable { let name: String }
        struct Image: Decodable { let url: String }
        struct Album: Decodable {
            let name: String?
            let images: [Image]?
        }
        let id: String?
        let uri: String
        let name: String
        let duration_ms: Int?
        let artists: [Named]?
        let album: Album?
        let images: [Image]?

        var track: Track? {
            guard let id else { return nil }
            let small = album?.images?.last?.url ?? images?.last?.url
            let large = album?.images?.first?.url ?? images?.first?.url
            return Track(
                id: id,
                uri: uri,
                name: name,
                artists: (artists ?? []).map(\.name).joined(separator: ", "),
                album: album?.name ?? "",
                imageURL: small.flatMap(URL.init(string:)),
                largeImageURL: large.flatMap(URL.init(string:)),
                durationMs: duration_ms ?? 0
            )
        }
    }

    private struct SearchJSON: Decodable {
        struct Page: Decodable { let items: [TrackJSON] }
        let tracks: Page
    }

    private struct QueueJSON: Decodable {
        let queue: [TrackJSON]
    }

    /// Pages whose items wrap a track (playlist items, liked songs, recently played).
    private struct ItemsJSON: Decodable {
        struct Item: Decodable {
            let track: TrackJSON?
            /// Playlist items moved their track from "track" to "item" in Feb 2026.
            let item: TrackJSON?
            var entry: TrackJSON? { item ?? track }
        }
        let items: [Item]
    }

    private struct PlaylistsJSON: Decodable {
        struct Owner: Decodable { let display_name: String? }
        struct Tracks: Decodable { let total: Int? }
        struct Image: Decodable { let url: String }
        struct Item: Decodable {
            let id: String
            let uri: String
            let name: String
            let owner: Owner?
            let images: [Image]?
            let tracks: Tracks?
            let items: Tracks?

            var playlist: Playlist {
                Playlist(
                    id: id,
                    uri: uri,
                    name: name,
                    owner: owner?.display_name ?? "",
                    imageURL: images?.first.flatMap { URL(string: $0.url) },
                    trackCount: (items ?? tracks)?.total ?? 0
                )
            }
        }
        let items: [Item?]
    }

    private struct PlayerJSON: Decodable {
        struct Device: Decodable { let volume_percent: Int? }
        let is_playing: Bool
        let progress_ms: Int?
        let shuffle_state: Bool?
        let repeat_state: String?
        let device: Device?
        let item: TrackJSON?
    }

    private struct DevicesJSON: Decodable {
        struct Device: Decodable {
            let id: String?
            let is_active: Bool
            let is_restricted: Bool?
            let type: String
        }
        let devices: [Device]
    }
}

/// The Spotify refresh token in the login Keychain.
private enum SpotifyKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "cmuxFork.spotify",
        kSecAttrAccount as String: "refreshToken",
    ]

    static func readRefreshToken() -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func writeRefreshToken(_ token: String) {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    static func deleteRefreshToken() {
        SecItemDelete(query as CFDictionary)
    }
}
